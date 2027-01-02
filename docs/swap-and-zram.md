# SWAP、ZRAM、ZSWAP 原理与选型

内存耗尽时，Linux 的 OOM Killer 会强杀占用最大的进程，常见现象是数据库、Docker 容器或编译任务突然消失，严重时整台机器卡死无响应。这一篇理清三种交换方案的原理和取舍。

## 先看对 `free -h` 里的指标

Linux 会把暂时空闲的内存拿来缓存磁盘文件（Page Cache），真有程序需要时可以立刻回收。判断内存是不是紧张，看的是 **`available`**（可用内存），不是 `free`：

- `free` 很小但 `available` 很大：内存在正常工作，没有爆内存风险。
- `available` 接近耗尽：程序再申请内存就会触发 OOM。

---

## 三种方案对比

### 1. 传统磁盘 SWAP

在硬盘（SSD / NVMe）上划一个 `/swapfile` 文件或独立分区，物理内存紧张时把不活跃的内存页写入硬盘。

创建和启用传统 SWAP 只需要 7 条系统命令：先用 `install -m 600 /dev/null /swapfile` 建 600 权限空文件 → `fallocate`（失败回退 `dd`）分配空间 → `chmod 600 /swapfile` 兜底确认权限 → `mkswap` 格式化 → `swapon` 启用 → 写入 `/etc/fstab` 开机挂载 → 调低 `vm.swappiness`。

需要注意两件事：

- 硬盘延迟远高于内存，一旦活跃数据反复往硬盘上倒腾，`iowait` 会飙升、SSH 输入发卡。因此传统磁盘 SWAP 通常把 `vm.swappiness` 调低到 `10`（默认 `60`），非到内存真紧张不用硬盘。
- 根分区使用 Btrfs 文件系统时，推荐直接用 `btrfs filesystem mkswapfile --size 2g /swapfile`；如果手动创建，必须先用 `install -m 600 /dev/null /swapfile` 创建 600 权限空文件并执行 `chattr +C /swapfile` 关闭写时复制（CoW），写入数据后再执行 `chmod 600 /swapfile`。

### 2. ZRAM

ZRAM 不读写硬盘。它在物理内存里划出一块虚拟块设备（`/dev/zram0`），用压缩算法把冷内存页实时压小（通常有 2:1 到 3:1 压缩率）后继续放在内存中。2026 年首选 `zstd` 算法，在压缩率与 CPU 占用之间比较均衡。

使用纯 ZRAM 时，内核参数和磁盘 SWAP **方向相反**：

- `vm.swappiness = 100`：压缩解压都在内存里完成，速度很快，调高后系统会积极把冷的匿名页压进 ZRAM，给活跃程序和文件缓存腾空间。
- `vm.page-cluster = 0`：每次只换入 1 个内存页，避免对内存设备做多余预读。

ZRAM 的限制在于没有自动落盘机制。如果放进去的是大量本来就压不动的数据（视频缓存、已加密或已压缩二进制），ZRAM 池填满后仍可能触发 OOM 或在快满时出现卡顿。

### 3. ZSWAP

ZSWAP 不是独立的交换分区，而是夹在**物理内存**与**传统磁盘 SWAP** 之间的一层内存压缩缓存池。内存页准备换出时先压缩放进 ZSWAP 内存池，能拦下大部分原本落盘的写入；等 ZSWAP 池也满了，它会自动把**最久没用过（LRU）的冷页**驱逐到硬盘 SWAP 上。

---

## 为什么不建议把 ZRAM 直接叠在大磁盘 SWAP 上

常见做法是先开高优先级 ZRAM（如 `100`），再挂低优先级 `/swapfile`（如 `-2`），希望兼得速度和兜底。但 Linux 内存开发讨论里明确指出过这种组合的 **LRU 反转**问题：

- 高优先级的 ZRAM 一旦填满，后面新换出、相对还比较“热”的页面，没办法挤走 ZRAM 里最早存进去的“冷”页面，只能直接掉到慢速硬盘上。
- 结果最老的数据占着高速内存，较新的数据反而落到了硬盘里。

既想用内存压缩又想留硬盘兜底时，更合理的是 **ZSWAP + 适度磁盘 SWAP**，而不是 ZRAM 叠大 SWAP。

---

## 选型表

| 机器情况 | 推荐方案 | `vm.swappiness` 建议 |
| --- | --- | --- |
| 512MB – 1GB 极小内存 / 磁盘 I/O 很差 | ZRAM（`zstd`，`ram / 2`） | `100`（并设 `vm.page-cluster = 0`） |
| 1GB – 4GB 常规 SSD / NVMe VPS | 传统 SWAP（1GB – 2GB），进阶可配 ZSWAP | 传统 SWAP 设 `10`；ZSWAP 保持默认 `60` |
| 4GB+ 内存充裕、负载较轻 | 可不开，或留 1GB 传统 SWAP 兜底 | `10` |
| OpenVZ / LXC 容器机 | 通常无权限配置，需依赖宿主分配的内存 | — |

---

## 只读检查命令

```bash
free -h                                         # 看 available
swapon --show                                   # 看当前启用的 swap 和优先级 PRIO
zramctl 2>/dev/null || echo "无 zram 设备"      # 看压缩前后大小（DATA / COMPR）
grep -R . /sys/module/zswap/parameters/ 2>/dev/null || echo "未暴露 zswap 参数"
sysctl vm.swappiness vm.page-cluster
```

---

[← 返回主教程](../README.md) · [常见一键脚本与 2026 验机工具 →](scripts-and-tools.md)

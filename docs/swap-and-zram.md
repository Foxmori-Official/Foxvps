# SWAP、ZRAM、ZSWAP 原理与选型

内存耗尽时，Linux 的 OOM Killer 会强杀占用最大的进程，常见现象是数据库、Docker 容器或编译任务突然消失，严重时整台机器卡死。本文说明三种交换方案的原理和取舍；具体创建命令见 [手动配置手册第五步](manual-guide.md#五内存优化zram-或传统-swap二选一)。

## 先看对 `free -h` 里的指标

Linux 会拿空闲内存缓存磁盘文件（Page Cache），程序需要时会立刻腾出来。判断内存够不够看的是 **`available`**，不是 `free`：`free` 很小但 `available` 很大属于正常；只有 `available` 见底才接近 OOM。

---

## 三种方案的区别

- **传统磁盘 SWAP**：在 SSD / NVMe 上划出 `/swapfile` 或分区存放冷页。硬盘比内存慢得多，一旦活跃数据反复读写硬盘，`iowait` 会飙升、SSH 发卡，所以 `vm.swappiness` 通常调低到 `10`（默认 `60`），非到紧张不落盘。根分区是 Btrfs 时，优先用 `btrfs filesystem mkswapfile --size 2g /swapfile`；手工用 `dd` 建文件前，必须先建 600 权限空文件并执行 `chattr +C /swapfile` 关闭写时复制（CoW）。
- **ZRAM**：不写硬盘，在物理内存里划出压缩块设备（`/dev/zram0`），推荐 `zstd` 算法（通常 2:1 到 3:1 压缩率）。纯 ZRAM 的参数和磁盘 SWAP **方向相反**：`vm.swappiness = 100`（积极把冷匿名页压进 ZRAM 给活跃程序腾空间）、`vm.page-cluster = 0`（每次只换入 1 页，不做多余预读）。缺点是没有落盘兜底，塞满不可压缩数据时仍会 OOM。
- **ZSWAP**：夹在物理内存与传统磁盘 SWAP 之间的内存压缩缓存池。页面换出前先压进 ZSWAP；池满后再把最久没用过（LRU）的冷页驱逐到硬盘 SWAP。

---

## 为什么不建议把 ZRAM 直接叠在大磁盘 SWAP 上

同时开高优先级 ZRAM（如 `100`）和低优先级 `/swapfile`（如 `-2`）会触发 **LRU 反转**：ZRAM 填满后，后面新换出、相对还比较“热”的页面挤不走 ZRAM 里最早存进去的“冷”页面，只能直接掉到慢速硬盘上。既想压缩内存又想硬盘兜底，应选 **ZSWAP + 适度磁盘 SWAP**，而不是 ZRAM 叠大 SWAP。

---

## 选型表

| 机器情况 | 推荐方案 | `vm.swappiness` 建议 |
| --- | --- | --- |
| 512MB – 1GB 极小内存 / 磁盘 I/O 很差 | ZRAM（`zstd`，`ram / 2`） | `100`（并设 `vm.page-cluster = 0`） |
| 1GB – 4GB 常规 SSD / NVMe VPS | 传统 SWAP（1GB – 2GB），进阶可配 ZSWAP | 传统 SWAP 设 `10`；ZSWAP 保持默认 `60` |
| 4GB+ 内存充裕、负载较轻 | 可不开，或留 1GB 传统 SWAP 兜底 | `10` |
| OpenVZ / LXC 容器机 | 通常无权限配置，依赖宿主分配的内存 | — |

---

## 只读检查命令

```bash
free -h                                         # 看 available
swapon --show                                   # 看当前启用的 swap 和优先级
zramctl 2>/dev/null || echo "无 zram 设备"      # 看压缩前后大小（DATA / COMPR）
grep -R . /sys/module/zswap/parameters/ 2>/dev/null || echo "未暴露 zswap 参数"
sysctl vm.swappiness vm.page-cluster
```

---

[← 返回手动手册](manual-guide.md) · [常见一键脚本与验机工具 →](scripts-and-tools.md)

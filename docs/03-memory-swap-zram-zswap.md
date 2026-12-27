# 第三章：内存救星大揭秘——SWAP、ZRAM、ZSWAP 到底有什么区别

> 买了一台 512MB 或 1GB 内存的小鸡，跑着跑着服务突然凭空消失、SSH 卡死连不上——这多半是触发了 Linux 的 OOM（Out Of Memory）杀手。市面上既有“一键 SWAP”，又有“一键 ZRAM”，还有内核开发者更推崇的 **ZSWAP**。这一章一次讲透三者的原理、坑点和选型。

---

## 1. 先破一个误区：看内存别只看 `free`！

新手敲完 `free -h`，看到 `free` 只剩 80MB 就慌了，觉得“内存要爆了”。其实 Linux 会把暂时闲置的内存用来做 **Page Cache（磁盘文件缓存）** 加速读取；真有程序需要内存时，系统会瞬间把这些缓存腾出来。

真正应该盯着的指标是 **`available`（可用内存）**：
- `free` 很小 + `available` 很大 → **很健康**，说明内存在高效干活，没有浪费。
- `available` 也快见底（且没有备用交换空间）→ 这时候内存申请失败，内核的 **OOM Killer** 就会出动，挑一个“占用大且倒霉”的进程直接 `SIGKILL` 杀掉（常见受害者：MySQL、Docker 容器、编译进程）。

---

## 2. 传统磁盘 SWAP：硬盘上的“应急仓库”

### 原理
在硬盘（SSD / NVMe）上划出一个文件（`/swapfile`）或独立分区。当物理内存不够时，内核把暂时不活跃的内存页搬到硬盘上存着，等程序真要用时再读回内存。

### 揭秘：一键 SWAP 脚本（如已失效的 `yuju520/Script`）到底干了什么？
以前大家喜欢跑的 `yuju520` 脚本，剥开菜单外衣其实就干了这 **6 步 Linux 标准操作**：
1. 检查虚拟化类型（OpenVZ / LXC 通常没权限挂载 Swap）。
2. 创建指定大小的空文件：优先用 `fallocate -l 2G /swapfile`；失败则回退 `dd if=/dev/zero of=/swapfile bs=1M count=2048`。
3. 锁死权限：`chmod 600 /swapfile`（防止普通用户偷看换出的内存数据，比如密码私钥）。
4. 格式化成交换区：`mkswap /swapfile`。
5. 立刻启用：`swapon /swapfile`。
6. 写进 `/etc/fstab` 实现开机自动挂载（`/swapfile none swap sw 0 0`），并调低 `vm.swappiness`。

> **纯本机 6 步操作，完全不依赖任何外部服务器！** 这也是为什么当年 `yuju520` 删库后没必要再去满网找替代外链。

### 传统 SWAP 的 3 个经典坑点
1. **硬盘慢 = 卡成幻灯片**：哪怕是 NVMe SSD，延迟也比物理内存慢成百上千倍。一旦系统反复把活跃内存往硬盘上倒腾（俗称 **Swap Thrashing / 颠簸**），CPU 的 `iowait` 会飙升，SSH 敲一个字卡三秒。
2. **Btrfs 文件系统的隐形雷**：如果你的根分区是 Btrfs，直接 `fallocate` 建 swapfile 会挂载失败，必须先对空文件执行 `chattr +C` 关闭写时复制（CoW）。
3. **老教程教的 `vm.swappiness` 只适用于磁盘 SWAP**：把 `vm.swappiness` 调低到 `10`（默认通常是 `60`），意思是“非到万不得已别碰慢速硬盘”。**注意：如果你用的是纯 ZRAM，这个值要反着来！（见下一节）**

---

## 3. ZRAM：内存里的“真空压缩袋”

### 原理
ZRAM 不往硬盘写一个字节。它在**物理内存里**划出一块虚拟块设备（`/dev/zram0`），然后用压缩算法把冷内存页压扁（通常有 **2:1 ~ 3:1** 的压缩率）后**继续放在内存里**。

举个例子：一台 1GB 内存的小鸡，原本装 1GB 数据就爆了；开启 ZRAM 后，系统把不太活跃的 600MB 数据压成约 200MB 存进 ZRAM，瞬间凭空多出约 400MB 可用空间——**代价只是消耗极少量 CPU 做实时压缩/解压，优点是速度极快且零硬盘磨损。**

### 揭秘：一键 ZRAM 脚本（或系统自带 `systemd-zram-generator`）干了什么？
无论是社区脚本 `spiritLHLS/addzram`，还是 Debian/Ubuntu 官方仓库直接能装的 `systemd-zram-generator`，本质都是 4 步：
1. 加载 `zram` 内核模块；
2. 设置压缩算法（**2026 首选 `zstd`**：比 `lz4`/`lzo-rle` 压缩率明显更高，CPU 开销在现代机器上微乎其微）；
3. 设置逻辑容量（例如 `ram / 2` 或极小内存机 `ram`），格式化并设置**高优先级**（`swapon -p 100 /dev/zram0`）；
4. 通过 systemd 单元或 generator 实现开机自启。

以官方 `systemd-zram-generator` 为例，整份配置 `/etc/systemd/zram-generator.conf` 其实就短短 5 行：

```ini
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
fs-type = swap
```

### 反直觉但超重要：纯 ZRAM 为什么建议把 `vm.swappiness` 调高？
- 用**磁盘 SWAP** 时，调低到 `10` 是为了**躲开慢速硬盘**。
- 用**纯 ZRAM** 时，目标恰恰相反：压缩/解压发生在内存里，速度极快。把参数调成：
  ```ini
  # 写入 /etc/sysctl.d/99-memory.conf（不要写 Debian 13 已废弃的 /etc/sysctl.conf）
  vm.swappiness = 100
  vm.page-cluster = 0
  ```
  - `vm.swappiness = 100`：让内核更积极地把冷的匿名内存页压进 ZRAM，从而腾出宝贵的未压缩内存给活跃程序和文件缓存；
  - `vm.page-cluster = 0`：每次只读 1 个内存页而不是预读一大串（对硬盘有用，对内存里的 ZRAM 纯属白算 CPU）。

### ZRAM 的天花板（致命局限）
**ZRAM 没有“自动把最冷数据吐到硬盘”的能力！** 如果你塞进去的数据本来就压不动（比如大量加密数据、视频缓存、已经压缩过的二进制文件），ZRAM 池本身也会占满物理内存，最终还是可能触发 OOM，甚至在快满时导致系统卡死（因此纯 ZRAM 最好配合 `earlyoom` 或 `systemd-oomd` 使用，并控制好容量比例）。

---

## 4. ZSWAP：2026 年内核开发者更推崇的“智能两级缓存”

很多中文 VPS 教程只讲了 SWAP 和 ZRAM，却漏掉了 **ZSWAP**。

### 原理
ZSWAP 不是一个独立的 Swap 设备，而是**坐在“物理内存”和“传统磁盘 Swap”中间的压缩缓存池**：

```text
物理内存（活跃热数据）
    │  内存紧张时准备换出
    ▼
ZSWAP（内存中的压缩缓存池 —— 快速拦截 60%~80% 的换出）
    │  只有 ZSWAP 池也满了，才自动把「最冷（LRU）」的页驱逐下去
    ▼
传统磁盘 Swap（/swapfile —— 最终安全兜底）
```

### 硬核避坑：为什么不要「直接把 ZRAM 叠在传统磁盘 Swap 上」？
不少教程会说“我全都要！先开高优先级 ZRAM，再挂低优先级 `/swapfile`”。Linux 核心内存开发者其实反复指出过这种叠法有个结构性缺陷——**LRU 反转（LRU Inversion）**：
- ZRAM（优先级 100）一旦塞满，系统后来换出的**“相对较热”的新页**没办法挤走 ZRAM 里最早塞进去的**“死冷”老页**，只能直接掉到慢速硬盘 Swap 里！
- 结果成了**“最老的垃圾占着高速内存，比较常用的数据反而躺在慢硬盘上”**。

而 **ZSWAP + 适度磁盘 Swap** 天生没有这个问题：ZSWAP 池满了会自动挑**最久没用过（LRU）的冷页**落盘，把热页留在内存压缩池里，兼顾速度、硬盘寿命与防 OOM 兜底。

---

## 5. 一张表看懂三者区别与 2026 选型建议

| 维度 | 传统磁盘 SWAP | ZRAM（独立） | ZSWAP（+ 磁盘 SWAP） |
| --- | --- | --- | --- |
| **存放位置** | 硬盘（SSD / NVMe） | 物理内存（压缩） | 内存压缩池 + 硬盘兜底 |
| **占硬盘空间吗** | 占 | **不占** | 占（仅作冷页兜底） |
| **满后行为** | 写满硬盘，极慢易颠簸 | 到达上限后触发 OOM 或假死 | **自动把最冷页驱逐到磁盘** |
| **CPU 开销** | 无 | 低-中（`zstd` 很省） | 低-中 |
| **LRU 反转问题** | 无 | 与磁盘 Swap 叠用时**存在** | **无**（内核原生分级） |
| **`vm.swappiness` 方向** | 调低（如 `10`） | 调高（`100` 起，`page-cluster=0`） | 保持默认（`60`）或微调 |
| **最适合什么 VPS** | 老系统/不支持压缩模块的特殊内核 | 512M–1G 极小内存、硬盘 I/O 极差或严限写入的小鸡 | **1G–8G 常规 SSD/NVMe 生产与建站主力 VPS** |

> 特别提醒：**OpenVZ / LXC 容器机**通常共用宿主内核，**既不能 `swapon` 挂磁盘 Swap，也不能加载 `zram` 模块**。买极小内存的 OpenVZ/LXC 机器时，最好先看清内存是否够用，别指望后期靠脚本“变出”内存。

---

## 6. 只读自查命令（看看你的机器现在用了哪一种）

```bash
# 1. 内存与可用空间（重点看 available）
free -h

# 2. 当前激活了哪些 swap、优先级（PRIO）是多少
swapon --show

# 3. 是否启用了 ZRAM，以及真实压缩比（DATA / COMPR）
zramctl 2>/dev/null || echo "当前无 zram 设备"

# 4. 内核 ZSWAP 是否已开启及默认参数
grep -R . /sys/module/zswap/parameters/ 2>/dev/null || echo "内核未暴露 zswap 参数"

# 5. 当前内存换页倾向参数
sysctl vm.swappiness vm.page-cluster
```

---

[← 上一章：系统基础、时区、软件包与日志瘦身](02-system-and-logs.md) · [返回首页](../README.md) · [下一章：网络加速终极扫盲——BBR、BBRv3 与 TCP 调优 →](04-bbr-bbrv3-tcp-tuning.md)

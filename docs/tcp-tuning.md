# TCP 调优详解：从 BBR、BBRv3 到 BDP 缓冲与限速器整形

跨国连接慢、单线程跑不满带宽、晚高峰速度剧烈抖动，未必是“没开 BBR”，也可能是队列规则没生效、缓冲区太小，或者撞上了商家的硬限速器。这篇文章按数据包离开发送端时经过的顺序，逐关拆解每一项参数的作用、适用边界和验证方法。

## 数据包发出去之前经过哪几关

```text
应用程序（Nginx / 下载服务 / 代理 / SSH）
   │
   ▼
[1] Socket 读写缓冲区      tcp_rmem / tcp_wmem / rmem_max / wmem_max / tcp_mem
   │
   ▼
[2] TCP 拥塞控制算法       CUBIC / BBRv1 / BBRv3（决定发包速率和降速时机）
   │
   ▼
[3] 初始窗口与路径探测     initcwnd / tcp_slow_start_after_idle / tcp_mtu_probing
   │
   ▼
[4] 网卡队列规则 qdisc     fq / fq_codel / cake / HTB 出向整形
   │
   ▼
[5] 云厂商交换机限速器     Policer（超速即丢包，本机改不了，只能提前规避）
   │
   ▼
跨国公网链路
```

BBR 和 BBRv3 都只位于第 `[2]` 关；完整的 TCP 调优是让 `[1]` 到 `[4]` 关配合这台机器的真实内存、带宽、延迟和上游限速条件一起工作。

---

## 第一关：拥塞控制算法（CUBIC、BBRv1、BBRv2、BBRv3）

### CUBIC 和 BBR 的差别

Linux 默认的 **CUBIC** 靠“有没有丢包”判断链路是否拥堵。机房到国内隔着 150–250ms 往返延迟（RTT），中间链路常有 0.5%–2% 的轻度随机丢包。CUBIC 只要收到丢包信号，就把发送窗口砍去一大块再慢慢爬升，带宽利用率会跌得很低。

**BBR**（Google 开源）改用实测模型：持续估算当前路径的最大瓶颈带宽 `Bw` 和最小往返时间 `RTT_min`，按算出的管道容量控制发包节奏（pacing）。只要管道还没塞满，偶尔丢一两个包不会立刻大幅降速，因此跨国高延迟单线程通常提升明显。

### BBRv1、BBRv2、BBRv3 对比

| 项目 | BBRv1 | BBRv2 | BBRv3 |
| --- | --- | --- | --- |
| 参考信号 | 带宽 + 最小 RTT | 带宽 + RTT + 丢包 + ECN | 调优后的带宽 + RTT + 丢包 + ECN |
| 轻度随机丢包表现 | 几乎不理会，易高重传 | 过于保守，吞吐容易骤降 | 容忍一定基底丢包，速率更稳 |
| 与 CUBIC 共存公平性 | 偏强势，易抢占 CUBIC | 较公平 | 明显改善且更稳定 |
| 浅缓冲/限速器重传率 | 偏高 | 较低 | 较低 |
| 2026 Linux 主线内核状态 | 已内置（4.9+） | 未合入主线 | 未合入主线 |

BBRv1 并不是没有短板：它在浅缓冲路由器或云商限速器下会持续撞墙造成高重传，共享链路上也容易压制 CUBIC 流量；每隔约 10 秒进入 `PROBE_RTT` 压低窗口测最小延迟时，吞吐也会短暂回落。

BBRv2 加入了丢包和 ECN（显式拥塞通知）上限控制，但对随机丢包太敏感，高延迟丢包环境下有效吞吐掉得厉害，因此没进主线。BBRv3 修正了 v2 的参数边界与状态机，在 Google 公网和 YouTube 等生产流量上替代了 v1。

### 2026 年内核现状与“一键装 BBRv3”的代价

截至 2026 年底，BBRv3 补丁仍维护在 `google/bbr` 仓库的 `v3` 分支，尚未合入 Linux 官方主线内核。Debian 13（6.12 LTS）和 Ubuntu 24.04 / 26.04 LTS（6.8 / 7.0）中配置 `tcp_congestion_control = bbr` 启用的仍是 BBRv1。

市面上所谓“一键安装 BBRv3 脚本”需要替换整个 Linux 内核（通常拉取第三方预编译内核或 XanMod 内核包并改写 GRUB 启动项），重启后才能生效。伴随的具体风险包括：

- 新内核与云商虚拟化驱动不兼容，重启后失联。
- 脱离发行版官方安全补丁维护周期，升级依赖手动跟进。
- OpenVZ / LXC 容器共享宿主机内核，无法更换内核。

对绝大多数 VPS 来说，保留发行版内核并使用 BBRv1 + `fq` 更稳妥。只有在实测中确认 BBRv1 重传偏高、机器支持快照且备好 VNC 控制台时，再考虑在测试环境评估 BBRv3 内核。

---

## 第二关：网卡队列规则（`qdisc`）

队列规则决定数据包在离开网卡之前怎么排队、按什么节奏发出。

| 队列规则 | 作用 | 适用场景 |
| --- | --- | --- |
| `fq`（Fair Queueing） | 按连接分流排队，并提供精准的逐包 pacing | 服务器跑 BBR 的标准搭档 |
| `fq_codel` | 发行版常见默认，主动测量排队时间防延迟膨胀（Bufferbloat） | 通用未跑 BBR 的服务器、路由器 |
| `cake` | 集成队列管理与整形 | 常见于家庭宽带软路由出口 |

BBR 依赖 `fq` 来均匀控制发包间隔。如果没有 `fq`，内核虽然也能做软件层 fallback pacing，但突发包更容易在浅缓冲设备上引起重传。

### 容易漏掉的生效盲区

执行 `sysctl --system` 写入 `net.core.default_qdisc = fq` 后，新配置只对**之后新建的网络接口**生效。已经启动的物理/虚拟网卡往往还停留在出厂默认的 `fq_codel`（或 `mq`）上。

查看当前实际挂着的队列：

```bash
tc qdisc show
```

确认公网主网卡（如 `eth0` 或 `ens3`）的 root 队列不是 `fq` 时，可以当场替换（无需重启）：

```bash
# 单队列网卡（如 fq_codel / pfifo_fast）
tc qdisc replace dev 你的网卡名 root fq

# 多队列网卡（root 为 mq 时保留 mq，不要覆盖成单队列 fq；先设好 default_qdisc=fq 后执行）
tc qdisc replace dev 你的网卡名 root mq
```

如果系统重启后又变回 `fq_codel`，检查 `/etc/sysctl.d/` 里是否有其他文件覆盖了 `net.core.default_qdisc`，或改用启动后检查脚本。

---

## 第三关：BDP 与 Socket 读写缓冲区

一条高延迟网络管道同时能容纳的“在途数据”上限叫 **BDP（带宽时延积）**：

```text
BDP (字节) = 带宽 (bps) ÷ 8 × RTT (秒)
按常用单位换算：
BDP (MB) = 带宽 (Mbps) ÷ 8 × 往返延迟 RTT (秒)
```

几个常见跨海场景的计算结果：

- `100 Mbps`、RTT `180 ms`（0.18 s）：`100 ÷ 8 × 0.18 = 2.25 MB`
- `500 Mbps`、RTT `180 ms`（0.18 s）：`500 ÷ 8 × 0.18 = 11.25 MB`
- `1000 Mbps`、RTT `200 ms`（0.20 s）：`1000 ÷ 8 × 0.20 = 25 MB`

单条 TCP 连接如果想在跨国链路上跑满标称带宽，最大读写缓冲区通常需要留到 **约 2 倍 BDP**（同时给重传与窗口波动留余量），并且不能超过机器物理内存的安全上限。

### 关键参数各自管什么

- `net.ipv4.tcp_rmem = min default max`：接收缓冲三元组（单位：字节）。中间的 `default` 影响每条新建连接起步占用，**一般保持默认值（如 `87380` 或 `131072`）不要改太大**；主要按 BDP 调整的是第三个值 `max`。
- `net.ipv4.tcp_wmem = min default max`：发送缓冲三元组（单位：字节）。同样保持中间值克制（如 `65536`），主要按 BDP 调整第三个值 `max`。
- `net.core.rmem_max` / `net.core.wmem_max`：全局 Socket 缓冲硬上限，不能小于上面 `tcp_rmem` 和 `tcp_wmem` 的第三个值。
- `net.ipv4.tcp_moderate_rcvbuf = 1`：允许内核根据内存压力和实际带宽自动缩放接收窗口，保持开启。
- `net.ipv4.tcp_window_scaling = 1`：允许 TCP 窗口超过传统 64KB 限制，高延迟链路必需。
- `net.ipv4.tcp_mem = low pressure high`：整个系统所有 TCP 连接共用内存的三级水位（单位是 **4KB 内存页**，不是字节）。防止高并发时所有连接加起来把物理内存耗尽。

### 为什么不能全网抄同一套固定大参数

网上很多脚本不管机器配置，统一写 `rmem_max = 134217728`（128MB）。在 512MB 内存的小鸡上，十几条并发高延迟连接就可能吃掉大半内存触发 OOM；反过来，一台 4G 内存 + 1Gbps 跨海机器留着出厂的 4MB 左右上限，又会卡死单线程速度。

下面是一组按常见规格推导的起始参考值（以典型跨国 RTT `180–200 ms` 估算）：

| 机器内存 | 典型端口带宽 | 建议单连接上限 `max` | 对应字节数 | `tcp_mem` 参考（页数 / 4KB） |
| --- | --- | --- | --- | --- |
| 512MB – 1GB | 100 – 300 Mbps | 8 MB | `8388608` | 保持内核默认（512MB 切勿硬设 256–512MB 上限以免 OOM） |
| 1GB – 2GB | 300 – 500 Mbps | 16 MB – 32 MB | `16777216` / `33554432` | 保持内核默认或按实际内存留余量 |
| 2GB – 4GB | 500 – 1000 Mbps | 32 MB – 64 MB | `33554432` / `67108864` | 保持内核默认即可 |
| 8GB+ | 1 Gbps+ | 64 MB – 128 MB | `67108864` / `134217728` | 保持内核默认或按并发业务压测 |

如果只是跑 200Mbps 的亚洲短距离线路（RTT `40 ms`），BDP 只有 `200 ÷ 8 × 0.04 = 1 MB`，内核默认缓冲已经足够，不用硬把上限拉到 64MB。

---

## 第四关：起步窗口、路径探测与连接参数

这部分参数经常被脚本打包塞进去，但实际价值差异很大，拆开看更清楚：

### 跨国连接直接有用的

- **`net.ipv4.tcp_slow_start_after_idle = 0`**：连接闲置一小段时间后重新发数据，不再退回最初的小窗口重新慢启动。对网页访问、长连接交互和代理体感帮助比较直接。
- **`net.ipv4.tcp_mtu_probing = 1`**：遇到跨国链路或 PPPoE 拨号中丢弃 ICMP 的“MTU 黑洞”时，自动试探合适的数据包大小，避免出现“能 ping 通但网页或大文件卡死”。
- **`initcwnd`（初始拥塞窗口）**：决定 TCP 刚建好连接第一轮能发多少个数据包。默认通常为 `10`；在跨国高延迟短连接场景下，适度提高（例如 `20`–`32`）能减少爬坡轮数。注意 `initcwnd` 写在**路由表**里，网卡重连、`systemd-networkd` 重载或重启后会丢失，必须通过持久化钩子补回（例如 `systemd-networkd` drop-in、`networkd-dispatcher` 或开机 unit）。

先查看当前默认路由有没有设置过 `initcwnd`：

```bash
ip route show default
```

### 只在高并发业务机上有用的

下面这组参数主要服务于高并发 Web 站、反代入口或大流量中转机；个人几十条连接的小鸡调不调差异很小：

- `net.core.somaxconn`、`net.core.netdev_max_backlog`、`net.ipv4.tcp_max_syn_backlog`：排队等待处理的连接和网卡包队列长度。
- `net.ipv4.tcp_tw_reuse = 1`：允许在安全条件下复用处于 `TIME_WAIT` 状态的**出向**连接端口。
- `net.ipv4.tcp_fin_timeout`：缩短 `FIN-WAIT-2` 状态超时（如从 `60` 改到 `15`–`30`），加快关闭连接回收。
- `net.ipv4.ip_local_port_range`：扩大主动发起外连时可用的临时端口范围（如 `10240 65535`）。
- `net.ipv4.tcp_syncookies = 1`：防范 SYN Flood 攻击，现代发行版通常默认开启。

### 不建议再抄的旧参数

- **`net.ipv4.tcp_tw_recycle`**：Linux 4.12 起已经彻底删除。旧内核里开启它会导致同一 NAT 出口后的多个用户相互丢包。
- **`net.ipv4.tcp_fastopen = 3`**：部分跨国中间设备会拦截或重置带 Fast Open 数据的握手包，兼容性参差，遇到连接异常时不建议开。

---

## 第五关：云厂商限速器（Policer）与出向整形（HTB + `fq`）

有些 VPS 标称 `500 Mbps` 或 `1 Gbps`，跑 `iperf3` 单线程时会出现明显现象：速度刚冲过标称值，吞吐就陡降并上下震荡，同时 `Retr`（重传次数）暴涨。

背后常见原因是商家交换机上的**硬限速器（Policer）**：

- **Policer（硬丢包）**：突发速率超过端口上限时，上游直接把多出来的包丢掉。TCP 一收到丢包就开始重传和回退，有效吞吐可能比限速值低一大截。
- **Shaper（出向整形，如 HTB + `fq`）**：在自己 VPS 出口建一层限速队列，把最大发包率主动压在略低于限速器拐点的位置（例如拐点 `520 Mbps` 就整形在 `500 Mbps` 左右）。多出来的包先在本地队列里短暂平滑排队，匀速发出，不撞上游刀口。

### 实测推导型工具的思路：以 `Kylin010/tcpfit` 为例

[Kylin010/tcpfit](https://github.com/Kylin010/tcpfit) 是 2026 年较受关注的纯 Bash TCP 调优工具，它和传统死参数脚本的区别在于流程可测、可回滚：

1. 先运行只读 `detect` 采集内存、核心数、虚拟化类型、网卡与队列规则。
2. 结合实测或填写的带宽计算 BDP 和缓冲参数，不套用固定大值。
3. 需要整形时，用近处 `iperf3` 对端先不限速试跑：丢包低说明没有明显硬限速，不加整形；丢包高才往上扫出限速器拐点。
4. 仅在确认存在限速器时才挂 HTB + `fq` 整形，并按机器的 init/networkd 环境选择 `initcwnd` 持久化方式。
5. 首次改动前自动把 33 项原始值存成 `0000 出厂状态` 快照，支持随时 `tcpfit rollback` 回滚。

### 出向整形的明确边界

- 如果慢是因为**国际出口晚高峰全链路拥塞**，而不是本机端口被硬限速，本机挂整形救不了物理拥塞。
- OpenVZ / LXC 容器上，`tc` 队列和路由 `initcwnd` 常受宿主限制，未必能生效。
- 扫描限速器拐点需要一台近处的 `iperf3` 测速对端，且会产生一定流量（超过阈值时 `tcpfit` 会先询问确认）。

---

## 第六关：调优前留基线、三档操作与回滚

改任何 TCP 参数之前，先在相同目标、相同时间段留一份基准数据，改完用同一命令复测。光靠体感判断“好像变快了”很容易被晚高峰波动误导。

### 1. 留基线（只读）

```bash
# 记录当前参数与队列
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc \
  net.core.rmem_max net.core.wmem_max \
  net.ipv4.tcp_rmem net.ipv4.tcp_wmem \
  net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_mtu_probing
tc qdisc show
ip route show default

# 对目标 iperf3 服务端测单线程吞吐和 Retr 重传数（按需安装 iperf3）
iperf3 -c 你的测速对端IP -t 15

# 连接传输过程中看内核视角的拥塞算法、RTT、cwnd 与重传
ss -tin state established | head -n 40
```

重点盯住 `iperf3` 输出里的两个数：**单流平均吞吐（Mbits/sec）** 和 **发送端重传（Retr）**。如果吞吐接近端口标称值且 Retr 很低，当前机器不需要继续折腾参数。

### 2. 三档执行方案（按需选一档）

**档位一：基础稳妥档（大多数人停在这里就够）**

只写 `/etc/sysctl.d/99-zz-foxvps-bbr.conf` 开启原生 BBR + `fq`（命令见 [README 第五步](../README.md#五网络与-tcp-调优)）。

**档位二：按机手调档（已确认跨海单流受窗口限制）**

下面是一个以 **2GB 内存 + 500Mbps 端口 + 跨海 RTT 约 180ms** 为例的独立模板。按上文 BDP 表改成符合你自己机器的数值后再写入：

```bash
cat > /etc/sysctl.d/99-zz-foxvps-tcp.conf << 'EOF'
# 拥塞控制与队列
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 按 2GB 内存 / 500Mbps / 180ms (BDP 约 11.25MB) 取 32MB 上限；中间 default 保持保守
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_moderate_rcvbuf = 1

# 起步与路径 MTU 探测
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
EOF

# Debian 12 / Ubuntu 24.04 上 sysctl --system 会最后再读 /etc/sysctl.conf，补一次 sysctl -p 确保即时生效
sysctl --system
sysctl -p /etc/sysctl.d/99-zz-foxvps-tcp.conf
# 单队列网卡执行 root fq；多队列 mq 网卡改执行 root mq 以保留多队列
tc qdisc replace dev 你的网卡名 root fq
```

*(若与 `99-zz-foxvps-bbr.conf` 并存，两处数值保持一致即可；想只保留一份也可以删掉 `99-zz-foxvps-bbr.conf`。)*

**档位三：实测自动档（怀疑存在商家硬限速器、已打快照且有控制台）**

先下载并运行 `Kylin010/tcpfit` 的只读画像，确认确实存在问题再进入交互调优菜单：

```bash
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/Kylin010/tcpfit/main/tcpfit.sh -o ~/tcpfit.sh
less ~/tcpfit.sh   # 执行前先快速审查脚本内容
bash ~/tcpfit.sh detect
# 仅在做好快照并保留 VNC 控制台后，运行：
# bash ~/tcpfit.sh
```

### 3. 复测对比与回滚

改完立刻用同一个 `iperf3` 对端再跑一遍，记录吞吐和 `Retr` 的变化，并在白天和晚高峰（20:00–23:00）各看一次。

如果变慢、重传增加或者想恢复原状：

- **档位二回滚**：删除 `/etc/sysctl.d/99-zz-foxvps-tcp.conf` 后，单跑 `sysctl --system` 不会把已改动的运行中内核参数复位到默认值；需按第一步记录的基线值用 `sysctl -w` 逐项写回，或直接重启机器生效。需要恢复队列规则时，单队列执行 `tc qdisc replace dev 你的网卡名 root fq_codel`，多队列 `mq` 网卡执行 `tc qdisc del dev 你的网卡名 root`（或重启网络/机器）。该文件属于手动配置，`foxvps rollback` 不会自动删除它，需要按上述步骤手动回滚。
- **档位三（`tcpfit`）回滚**：直接运行 `tcpfit rollback` 按首次快照还原；完全不用了再运行 `tcpfit uninstall`。

---

[← 返回主教程](../README.md) · [SWAP / ZRAM / ZSWAP 原理与选型 →](swap-and-zram.md)

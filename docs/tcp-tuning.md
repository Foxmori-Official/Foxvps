# TCP 调优详解：从 BBR、BBRv3 到 BDP 缓冲与限速器整形

跨国连接慢、单线程跑不满带宽、晚高峰速度剧烈抖动，未必是“没开 BBR”，也可能是队列规则没生效、缓冲区太小，或者撞上了商家的硬限速器。本文按数据包离开发送端的顺序拆解每一关的作用、边界和验证方法。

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

BBR 和 BBRv3 都只管第 `[2]` 关；完整调优要让 `[1]` 到 `[4]` 关配合这台机器的内存、带宽、延迟和上游限速一起工作。

---

## 第一关：拥塞控制（CUBIC、BBRv1 与 BBRv3）

Linux 默认的 **CUBIC** 靠丢包判断拥堵。跨国链路常见 150–250ms 延迟与 0.5%–2% 轻度随机丢包，CUBIC 一遇丢包就大幅缩窗，单线程利用率掉得很低。**BBR** 改用实测的最大瓶颈带宽 `Bw` 和最小往返延迟 `RTT_min` 控制发包节奏（pacing），对轻度随机丢包不敏感。

| 项目 | BBRv1 | BBRv3 |
| --- | --- | --- |
| 参考信号 | 带宽 + 最小 RTT | 调优后的带宽 + RTT + 丢包 + ECN |
| 浅缓冲 / 限速器重传率 | 偏高（会撞墙重传，约每 10 秒探 RTT 短暂回落） | 较低，与 CUBIC 共存更公平 |
| Linux 主线内核状态 | 已内置（4.9+） | 截至 2026 年底仍未合入主线（维护在 `google/bbr` `v3` 分支） |

Debian 13（6.12 LTS）和 Ubuntu 24.04 / 26.04 LTS（6.8 / 7.0）中配置的 `bbr` 仍是 BBRv1。市面上“一键装 BBRv3”需要替换整个内核并改写 GRUB，伴随虚拟化驱动不兼容重启失联、脱离发行版安全更新维护周期等风险（OpenVZ / LXC 容器也不能换核）。绝大多数机器保留发行版内核跑 BBRv1 + `fq` 更稳妥；仅在实测重传明显偏高、有快照且备好 VNC 控制台时再评估第三方内核。

---

## 第二关：网卡队列规则（`qdisc`）

| 队列规则 | 作用 | 适用场景 |
| --- | --- | --- |
| `fq` | 按连接分流排队并提供精准逐包 pacing | 跑 BBR 的标准搭档 |
| `fq_codel` | 主动测排队时间防延迟膨胀 | 发行版常见默认（未跑 BBR） |
| `cake` | 集成队列管理与整形 | 常见于家庭宽带软路由出口 |

**容易漏掉的盲区**：写入 `net.core.default_qdisc = fq` 并 `sysctl -p` 后，只对之后新建的接口生效，已启动的网卡常仍停在 `fq_codel`。用 `tc qdisc show` 检查，不是 `fq` 时按 [手动配置手册第六步](manual-guide.md#六网络加速原生-bbr--fq) 用 `tc qdisc replace` 当场切换（多队列 `mq` 网卡保留 `root mq` 不要覆盖成单队列 `fq`）。

---

## 第三关：BDP 与 Socket 读写缓冲区

高延迟管道里同时在途的数据上限叫 **BDP（带宽时延积）**：`BDP (MB) = 带宽 (Mbps) ÷ 8 × RTT (秒)`。例如：
- `100 Mbps`、RTT `180 ms`：BDP 约 `2.25 MB`
- `500 Mbps`、RTT `180 ms`：BDP 约 `11.25 MB`
- `1000 Mbps`、RTT `200 ms`：BDP 约 `25 MB`

单条连接要跑满带宽，最大读写缓冲区通常取 **约 2 倍 BDP**，且不能超出物理内存安全上限。

- `net.ipv4.tcp_rmem` / `tcp_wmem`（`min default max`，字节）：中间的 `default` 影响每条新建连接起步占用，保持保守值（`87380` / `65536`）不要拉大；只按 BDP 调第三个 `max`。
- `net.core.rmem_max` / `wmem_max`：全局 Socket 硬上限，不能小于上面第三个值。
- `tcp_moderate_rcvbuf = 1` 与 `tcp_window_scaling = 1`：保持开启，分别负责自动缩窗和突破 64KB 窗口上限。
- `net.ipv4.tcp_mem`（单位为 4KB 页）：全机 TCP 总内存水位，通常保持内核默认即可。

不要全网抄同一套固定 `128MB` 大参数——512MB 小鸡十几条并发就可能 OOM，而短距离亚洲线路（200Mbps / 40ms，BDP 仅 1MB）默认缓冲已经够用。跨海 RTT 约 `180–200 ms` 的起始参考如下：

| 机器内存 | 典型端口带宽 | 建议 `max` 上限 | 对应字节数 |
| --- | --- | --- | --- |
| 512MB – 1GB | 100 – 300 Mbps | 8 MB | `8388608` |
| 1GB – 2GB | 300 – 500 Mbps | 16 MB – 32 MB | `16777216` / `33554432` |
| 2GB – 4GB | 500 – 1000 Mbps | 32 MB – 64 MB | `33554432` / `67108864` |
| 8GB+ | 1 Gbps+ | 64 MB – 128 MB | `67108864` / `134217728` |

---

## 第四关：起步窗口、连接参数与过时项

| 类别 | 参数 | 说明 |
| --- | --- | --- |
| 跨国直接有用 | `net.ipv4.tcp_slow_start_after_idle = 0` | 连接闲置后恢复发包不再退回慢启动，改善网页与长连接体感 |
| 跨国直接有用 | `net.ipv4.tcp_mtu_probing = 1` | 遇丢弃 ICMP 的“MTU 黑洞”时自动试探包大小 |
| 跨国直接有用 | 路由 `initcwnd`（如 `20`–`32`） | 写在路由表而非 sysctl，默认 `10`；网卡重载或重启会丢，需持久化钩子 |
| 仅高并发业务有用 | `somaxconn`、`netdev_max_backlog`、`tcp_max_syn_backlog`、`tcp_tw_reuse=1`、`tcp_fin_timeout`、`ip_local_port_range` | 高并发 Web / 反代机按需调整；个人几十条连接的小鸡差异很小 |
| 不建议再抄 | `tcp_tw_recycle`、`tcp_fastopen = 3` | 前者 Linux 4.12 已删除（旧内核还会误伤 NAT 后用户）；后者常被跨国中间设备拦截重置 |

---

## 第五关：云厂商限速器（Policer）与出向整形

如果 `iperf3` 单线程一冲过标称带宽就陡降震荡、同时 `Retr`（重传）暴涨，通常是上游交换机挂了**硬限速器（Policer）**——超速直接丢包。解决办法是在本机出口挂一层 **出向整形（HTB + `fq`）**，把发包率主动压在略低于限速拐点的位置，多出来的包在本地短暂排队平滑发出，不撞上游刀口。

注意边界：如果是国际出口晚高峰全链路拥塞而非本机端口硬限速，本机整形救不了；OpenVZ / LXC 容器也常受限于宿主 `tc` 权限。

---

## 第六关：留基线、进阶实操与回滚

改参数前先在同目标、同时段留基准，改完复测（白天和 20:00–23:00 晚高峰各看一次），盯住 `iperf3` 的单流吞吐和 `Retr` 重传数：

```bash
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc \
  net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem \
  net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_mtu_probing
tc qdisc show && ip route show default
iperf3 -c 你的测速对端IP -t 15
```

吞吐接近标称值且 `Retr` 很低时，停在原生 BBR + `fq` 就够了。确认受限于默认缓冲上限时，再按机器规格手动调大 BDP 缓冲：

### 进阶：按机手调 BDP 缓冲

以 **2GB 内存 + 500Mbps + 跨海 RTT 约 180ms（BDP 约 11.25MB）** 为例，按上表改成自己机器的数值后写入：

```bash
cat > /etc/sysctl.d/99-zz-foxvps-tcp.conf << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 87380 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_moderate_rcvbuf = 1

net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
EOF
sysctl -p /etc/sysctl.d/99-zz-foxvps-tcp.conf
```

**回滚**：删除 `/etc/sysctl.d/99-zz-foxvps-tcp.conf` 后，单跑 `sysctl --system` 不会把运行中的内核参数复位，需要按基线值用 `sysctl -w` 逐项写回或直接重启。需要还原队列时，单队列跑 `tc qdisc replace dev 网卡名 root fq_codel`，多队列 `mq` 跑 `tc qdisc del dev 网卡名 root`。

---

[← 返回手动手册](manual-guide.md) · [SWAP / ZRAM / ZSWAP 原理与选型 →](swap-and-zram.md)

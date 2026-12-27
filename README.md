<div align="center">
  <h1>Foxvps</h1>
  <p><strong>2026 Linux VPS 配置扫盲手册：先搞懂原理与一键脚本到底干了什么，再动你的服务器</strong></p>
  <p>适用系统：<strong>Debian 12 / 13 (Trixie)</strong> · <strong>Ubuntu 24.04 / 26.04 LTS</strong></p>
  <p><a href="#全书章节导航">章节导航</a> · <a href="#市面上常见一键脚本黑盒对照表">一键脚本黑盒解剖</a> · <a href="#2026-新机操作前-4-条保命铁律">保命铁律</a> · <a href="#项目路线图">路线图</a></p>
</div>

---

## 为什么要先写扫盲教程，而不是直接给一键脚本？

拿到一台新的 VPS，网上的教程通常上来就甩给你一排 `bash <(curl -fsSL ...)`。照着敲确实省事，但在 **2026 年**，这种黑盒做法有两个非常现实的问题：

1. **老教程与老脚本大量失效或“静默翻车”**：例如社区经典帖常引用的 `yuju520/Script`（一键 SWAP）仓库已经 **404 失效**；很多 2022–2024 年流传的参数方案还在往 `/etc/sysctl.conf` 追加配置、或用 `sed` 改 `sshd_config` 后只重启 `sshd`，但在 **Debian 13**（已移除 `/etc/sysctl.conf`）和 **Ubuntu 24.04 / 26.04 LTS**（默认启用 `ssh.socket`）上，这些操作要么直接无效，要么重启后悄悄失效。
2. **你不知道脚本到底改了你的什么**：有的“优化脚本”只是改了 2 行系统参数，有的却会**替换整个 Linux 内核**、往开机项里写持久服务、修改路由窗口、动防火墙甚至关闭安全防护，而且一旦改乱连回滚路径都没有。

**Foxvps 第一阶段的目标很简单：不放任何黑盒脚本，先把每一项配置「为什么要改」「不改会怎样」「一键脚本在后台偷偷执行了什么」「2026 年最新系统该怎么验证」用大白话讲清楚。** 看懂这些之后，无论你选择手工配置、用自己的脚本，还是评估别人的一键工具，心里都有一把尺。

---

## 全书章节导航

| 章节 | 主题 | 解决的核心疑问 | 适合谁看 |
| --- | --- | --- | --- |
| [第一章](docs/01-one-click-scripts-demystified.md) | **一键脚本黑盒解剖与 2026 系统变化** | 盲跑 `curl \| bash` 风险在哪？Debian 13 与 Ubuntu 24.04/26.04 到底变了什么？ | 所有准备折腾新 VPS 的人 |
| [第二章](docs/02-system-and-logs.md) | **系统基础、时区、软件包与日志瘦身** | `update/upgrade` 干了啥？为什么小硬盘会莫名爆盘？`/tmp` 为什么吃光内存？ | 新手初始化、小硬盘机型用户 |
| [第三章](docs/03-memory-swap-zram-zswap.md) | **内存救星：SWAP、ZRAM、ZSWAP 区别** | 三者谁更好？为什么不能随便把 ZRAM 叠在磁盘 Swap 上？`swappiness` 该设 10 还是 100？ | 512MB–4GB 内存 VPS 用户 |
| [第四章](docs/04-bbr-bbrv3-tcp-tuning.md) | **网络加速终极扫盲：BBR、BBRv3 与 TCP 调优** | BBR、BBRv3、TCP 调优各自干什么、有什么区别？2026 年内核自带 BBRv3 了吗？换核值不值？ | 几乎所有 VPS 用户（必读核心章） |
| [第五章](docs/05-security-ssh-firewall-fail2ban.md) | **安全加固：SSH、UFW/nftables 与 Fail2ban** | 为什么改了 SSH 端口还不生效？密钥登录为啥比改端口重要？Fail2ban 新系统为啥启动报错？ | 公网暴露的任何 Linux 服务器 |
| [第六章](docs/06-docker-and-network-addons.md) | **Docker 与 WARP 避坑指南** | 为什么开了 UFW 防火墙 Docker 容器还是全网裸奔？WARP 到底是不是万能解锁药？ | 跑容器、反代或单栈小鸡的用户 |
| [第七章](docs/07-benchmark-and-verification.md) | **新机体检与工具透明指南** | 怎么按顺序验机？YABS/NextTrace/TcpQuality/tcpfit 分别做了啥？怎么避开过时脚本？ | 刚买完新机、想测速留档的用户 |

建议阅读顺序：**新手从第一章顺着读到第七章**；如果你最关心网络加速，也可以直接跳到[第四章：BBR、BBRv3 与 TCP 调优](docs/04-bbr-bbrv3-tcp-tuning.md)。

---

## 市面上常见一键脚本黑盒对照表

下表把社区里最常见的“一键脚本”剥开外壳，直接告诉你它们背后真实改了什么、有多大副作用：

| 常见脚本名称 | 背后真实做了什么（核心文件 / 命令） | 副作用与风险等级 | 详细扫盲 |
| --- | --- | --- | --- |
| **一键开 BBR（原生）** | 写入 `net.core.default_qdisc=fq` 和 `net.ipv4.tcp_congestion_control=bbr` 到 `/etc/sysctl.d/*.conf`（老脚本写已废弃的 `/etc/sysctl.conf`），然后重载 sysctl | 🟢 **低风险**（内核原生模块，随时可改回 `cubic`） | [第四章](docs/04-bbr-bbrv3-tcp-tuning.md) |
| **一键安装 BBRv3 / 换核** | **替换整个 Linux 内核**（拉取第三方预编译内核或 XanMod 内核包），修改 GRUB 引导项并要求重启 | 🔴 **高风险**（可能无法引导/失联、驱动缺失、容器机不可用） | [第四章](docs/04-bbr-bbrv3-tcp-tuning.md) |
| **传统“一键 TCP 调优”** | 往 sysctl 里塞入一整套固定大缓冲区、端口范围、连接回收参数；部分还会改 `initcwnd` 路由窗口 | 🟡 **中风险**（小内存抄大缓冲会 OOM；无快照难还原） | [第四章](docs/04-bbr-bbrv3-tcp-tuning.md) |
| **实测型 TCP 调优（如 `tcpfit`）** | 先测机器规格、BDP 与限速器拐点，按实测写 `/etc/sysctl.d/99-tcpfit.conf`、配置 HTB+fq 出向整形与 `initcwnd` 持久化，改前自动存快照 | 🟡 **中高风险**（改动多但透明可回滚，仍建议先快照） | [第四章](docs/04-bbr-bbrv3-tcp-tuning.md) · [第七章](docs/07-benchmark-and-verification.md) |
| **一键加 SWAP** | `fallocate`/`dd` 创建 `/swapfile` → `chmod 600` → `mkswap` → `swapon` → 写入 `/etc/fstab` → 调低 `vm.swappiness` | 🟡 **中低风险**（占硬盘、写错 `/etc/fstab` 影响启动；OpenVZ/LXC 通常不可用） | [第三章](docs/03-memory-swap-zram-zswap.md) |
| **一键开 ZRAM** | 加载 `zram` 内核模块、设定压缩算法（如 `zstd`）与内存容量、`mkswap`、`swapon -p 100`，写入 systemd 持久化服务 | 🟢 **低-中风险**（不写硬盘、略耗 CPU；容量过满需防 OOM） | [第三章](docs/03-memory-swap-zram-zswap.md) |
| **一键日志瘦身** | 执行 `journalctl --vacuum-size` 并修改 `systemd-journald` 上限配置（2026 推荐用 `journald.conf.d/` drop-in），重启日志服务 | 🟢 **低风险**（仅影响历史日志保留量） | [第二章](docs/02-system-and-logs.md) |
| **一键改 SSH 端口** | 改 SSH 端口配置（Ubuntu 24.04+ 必须联动 `ssh.socket`）、试图放行防火墙并重启 SSH | 🔴 **高风险**（极易因端口/防火墙未同步或 NAT 映射误改导致失联） | [第五章](docs/05-security-ssh-firewall-fail2ban.md) |
| **一键装 Fail2ban** | 安装 `fail2ban`，写 `/etc/fail2ban/jail.d/*.conf` 监控 SSH 登录失败并联动防火墙封禁 IP | 🟡 **中风险**（老配置写死 `auth.log`/`iptables`/22 端口会导致报错或失效；也可能误封自己） | [第五章](docs/05-security-ssh-firewall-fail2ban.md) |
| **一键装 Docker** | 配置 Docker 官方（或镜像）APT 源与 GPG 密钥，安装 `docker-ce`、`containerd`、`docker-compose-plugin` 并启动服务 | 🟡 **中风险**（Docker 默认绕过 UFW 暴露端口；默认日志无上限） | [第六章](docs/06-docker-and-network-addons.md) |
| **一键装 WARP** | 安装 WireGuard / WARP 组件，创建虚拟网卡并修改路由/DNS（全局模式）或开本地 SOCKS5 代理 | 🟡 **中风险**（全局模式可能改变出口 IP、影响延迟或误断 SSH） | [第六章](docs/06-docker-and-network-addons.md) |
| **YABS / 融合怪 / NextTrace 等** | 跑 `fio`/`iperf3`/Geekbench 或查路由、IP 库、流媒体风控接口；部分脚本默认会**上传在线报告** | 🟢 **只读为主**（高 CPU/磁盘/流量开销，注意隐私脱敏与关闭自动上传） | [第七章](docs/07-benchmark-and-verification.md) |

---

## 2026 新机操作前 4 条保命铁律

1. **先快照、留控制台**：在云厂商后台确认 VNC/Web Console 可用；生产机或准备改内核/SSH/防火墙前，先打系统快照。
2. **测试先于配置**：先跑基线体检确认硬件、回程与 IP 符合预期（发现问题还能趁退货窗口处理），再开始部署业务与调优。
3. **先只读摸底，再分步改动**：一次只改一个明确模块并当场验证，不要把“测速、改内核、改端口、关密码、装面板”打包在一次盲跑里完成。
4. **优先用 `.d/` Drop-in 配置，不直接 `sed` 改系统主文件**：现代 Debian/Ubuntu 均推荐通过 `/etc/sysctl.d/`、`/etc/systemd/journald.conf.d/`、`/etc/ssh/sshd_config.d/`、`/etc/fail2ban/jail.d/` 追加独立配置文件——升级不冲突、排查一目了然、回滚只需删一个文件。

---

## 项目路线图

- **第一阶段（当前）**：2026 Linux VPS 配置扫盲与原理教程（纯文档、零脚本、零黑盒外链）。
- **第二阶段（规划中）**：在教程定稿审校后，针对完全不依赖外部服务器的本机配置项（基础初始化、日志瘦身、ZRAM/SWAP、SSH+UFW+Fail2ban 安全联动、原生 BBR+fq、Docker 防坑），编写可审计、带快照与回滚能力的 **Foxvps 自托管脚本集**，彻底摆脱第三方短链/仓库失效问题。

---

## 致谢与参考口径

本教程在编写与校对过程中参考了以下公开社区实践与官方文档（信息核验时间：**2026-12**）：

- **NodeSeek 社区经验贴**：梳理了新手 VPS 初始化的常见流程与高频痛点，并对其中的 2026 年失效链接与旧系统参数进行了逐项修正。
- **[Kylin010/tcpfit](https://github.com/Kylin010/tcpfit)**（MIT）：参考其“按实测推导、不套固定参数、改前存快照、可一键回滚、明确区分所有权标记”的现代工程规范与 Policer/Shaping 思路。
- **[VPSKnow 工具页](https://vpsknow.com/vps-tools)**：参考其“新机五步验机流程”、“报告上传默认关闭/脱敏”、“区分只读体检与系统调优”及上游仓库活性标注的透明口径。
- **Linux Kernel / Debian 13 (Trixie) / Ubuntu 24.04 & 26.04 LTS / OpenSSH / systemd / Docker 官方文档与社区技术报告**。

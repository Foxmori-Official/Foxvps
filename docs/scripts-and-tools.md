# 常见一键脚本改动清单与 2026 验机工具

执行 `bash <(curl -fsSL ...)` 等同于把一段未审查的代码直接交给 `root` 运行。把常见脚本拆成“纯本机配置”和“必须依赖外部检测节点”两类，哪些该自己跑透明命令、哪些该用活跃官方工具就一目了然了。

## 常见一键脚本背后改了什么

| 脚本类型 | 实际改动的文件 / 命令 | 风险等级 | 建议做法 |
| --- | --- | --- | --- |
| 一键开原生 BBR | 写入 `default_qdisc=fq` 和 `tcp_congestion_control=bbr` 到 `/etc/sysctl.d/`（旧脚本写 Debian 13 已移除的 `/etc/sysctl.conf`） | 低 | 自己写 2 行配置，见 [README 第五步](../README.md#五网络与-tcp-调优) |
| 一键装 BBRv3 | 替换整个 Linux 内核，修改 GRUB 引导项并重启 | 高 | 普通机器不建议换核，见 [TCP 调优详解](tcp-tuning.md) |
| 传统死参数 TCP 调优 | 往 sysctl 塞入固定大缓冲、端口范围、连接回收参数 | 中 | 不盲抄固定值，按 BDP 和内存推导 |
| 实测型 TCP 调优（`tcpfit`） | 测规格、BDP 和限速器拐点，按需改参数与 HTB+`fq`，改前存快照 | 中高 | 确认单流跑不满再先跑只读 `detect` |
| 一键加 SWAP | `fallocate`/`dd` 建 `/swapfile`、`chmod 600`、`mkswap`、`swapon`、写 `/etc/fstab` | 中低 | 直接用系统自带命令即可 |
| 一键开 ZRAM | 加载 `zram` 模块或装 `systemd-zram-generator`，挂高优先级 `zram0` | 低-中 | 用发行版官方 `systemd-zram-generator` |
| 一键日志瘦身 | `journalctl --vacuum-size` 并限制 `journald` 上限 | 低 | 系统默认已有 10% / 4GB 上限，一般不用管；小盘需要时写 `journald.conf.d` |
| 一键改 SSH 端口 | 改端口配置、放行防火墙、重启服务（Ubuntu 24.04+ 需重启 `ssh.socket`） | 高 | 手动分步做并保留旧窗口测试 |
| 一键装 Fail2ban | 装包并写监牢配置（需 `backend = systemd` 并同步端口） | 中 | 保留密码登录时按 [README 第三步](../README.md#3-安装-fail2ban-防爆破推荐保留密码登录时建议装) 配置 |
| 一键装 Docker | 配置官方 APT 源与 GPG，安装引擎与 Compose 插件 | 中 | 海外用 `get.docker.com`，大陆用 `LinuxMirrors` 或 `--mirror Aliyun`；内部服务端口绑定 `127.0.0.1` |
| 一键装 WARP | 创建 WireGuard 虚拟网卡，改路由/DNS 或开本地 SOCKS5 | 中 | 全局模式会增延迟并有断 SSH 风险 |
| YABS / 融合怪 / NextTrace | 测磁盘、网速、路由，查询外部 IP 库与流媒体接口 | 只读为主 | 用活跃官方源，注意高负载和报告上传选项 |

---

## 新机五步验机顺序

参考 [VPSKnow 工具页](https://vpsknow.com/vps-tools) 整理的公开流程：

1. **性能基准**：先看 CPU、磁盘读写与端口吞吐有没有明显缩水。
2. **三网回程**：分别测试电信、联通、移动回程路径，看有没有绕路。
3. **IP 风险**：查看黑名单、欺诈分和机房/住宅属性，多源交叉看，不单凭一个分数下判断。
4. **流媒体与 AI 解锁**：仅作参考线索，最终以实际账号访问结果为准。
5. **白天 + 晚高峰复测**：20:00–23:00 用同一目标和参数再测一次，才能看出高峰期拥塞情况。

运行耗时长或重度写盘的测试前，先开一个 `tmux`（或 `screen`）会话，避开正在跑业务的时段。

---

## 2026 活跃官方工具清单（核验时间：2026-12）

这些工具依赖全球测速节点、回程观测点和外部数据库，直接使用维护中的官方上游更合适：

| 分类 | 工具与官方地址 | 作用 | 副作用 / 隐私提醒 |
| --- | --- | --- | --- |
| 性能基准 | [YABS](https://github.com/masonr/yet-another-bench-script) | `fio` 磁盘 IO、`iperf3` 多节点吞吐、可选 Geekbench 6 | 10–30 分钟、重度读写盘和消耗流量 |
| 快速预览 | [Bench.sh](https://github.com/teddysun/across) | 1–3 分钟看基础配置、IO 和多地测速 | 只适合初步摸底，不能替代多时段压测 |
| 综合质量 | [NodeQuality](https://run.NodeQuality.com) / [VPS 融合怪](https://gitlab.com/spiritysdx/za) | 串联硬件、IP、回程与解锁生成分项报告 | 会向外部服务发送 IP，分享前遮挡敏感信息 |
| 回程路由 | [NextTrace](https://github.com/nxtrace/NTrace-core) | 展示逐跳路径、ASN 与地理信息 | 单跳只是线索，需结合完整路径和丢包 |
| TCP 质量 | [TcpQuality](https://github.com/ibsgss/TcpQuality) | 测三网回程、大包、IPv6、教育网与单线程速度 | 不加 `--no-rank-upload` 会默认上传在线报告 |
| IP 质量 | XY IP 质量体检（`IP.Check.Place`） | 聚合多家风控评分、黑名单与可用性线索 | 各数据库口径差异较大，需交叉核对 |
| 流媒体解锁 | 解锁检测（如 `unlock.icmp.ing`） | 检测 Netflix / Disney+ / ChatGPT 等区域判定 | 会向外部平台暴露 IP，结果随风控变化 |
| 进阶调优 | [Kylin010/tcpfit](https://github.com/Kylin010/tcpfit) | 会修改系统参数的实测 TCP 调优工具 | 非只读检测；先跑 `detect`，做好快照再进菜单 |

### NextTrace 常见骨干网 ASN 线索

中间某一跳只能作为线索，判断线路质量要同时看完整 ASN 序列、去回程方向和晚高峰丢包：

- `AS4809`（`59.43`）：常见电信 CN2；`AS4134`（`202.97`）：常见电信 163 普通骨干。
- `AS9929` / `AS10099`：常见联通精品骨干；`AS4837`（`219.158`）：常见联通 4837 普通骨干。
- `AS58807`：常见移动 CMIN2；`AS9808`（`221.183`）：常见移动国内普通骨干。

---

## 日常避坑习惯

- **查仓库维护状态**：先看仓库最后更新时间和 Issues，长期停更的工具箱（如自 2023-12 起未再更新的 `BlueSkyXN/SKY-BOX`）不要再往新机上运行。
- **不熟的脚本先下载再看**：把脚本保存到当前目录用 `less` 扫一遍，确认有没有改动 SSH、防火墙、内核或静默上传数据，再决定是否执行。小内存 Debian 13 不要把大文件下到 `/tmp`（默认是 `tmpfs`）。`foxvps docker` / `foxvps tools` 调用对应上游或社区开源脚本（如 `get.docker.com`、`linuxmirrors.cn`、`Bench.sh`、`NextTrace`、`NodeQuality`）时均走 HTTPS（`--proto '=https' --proto-redir '=https' --tlsv1.2`）并在执行前默认提示确认（回车默认取消，除非显式传入 `--yes`）；这些滚动更新的上游地址不提供固定版本校验哈希，如需严格审计，请先用 `curl -o` 下载并用 `less` 查看后再运行。
- **分享结果前脱敏**：聚合测试脚本常生成第三方在线报告链接，公开发帖前遮掉公网 IP、主机名和商家备注。

---

[← 返回主教程](../README.md) · [TCP 调优详解 →](tcp-tuning.md)

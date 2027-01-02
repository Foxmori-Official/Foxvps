# 常见一键脚本改动清单与验机工具

执行 `bash <(curl -fsSL ...)` 等同于把一段未审查的代码直接交给 `root` 运行。把常见脚本拆成“纯本机配置”和“依赖外部测速节点”两类，哪些该走透明命令、哪些该用活跃上游工具就清楚了。

## 常见一键脚本背后改了什么

| 脚本类型 | 实际改动的文件 / 命令 | 风险 | 建议做法 |
| --- | --- | --- | --- |
| 一键开原生 BBR | 写 `default_qdisc=fq`、`tcp_congestion_control=bbr` 到 `/etc/sysctl.d/`（老脚本写 Debian 13 已移除的 `/etc/sysctl.conf`） | 低 | 自己写 2 行配置，见 [手动手册第六步](manual-guide.md#六网络加速原生-bbr--fq) |
| 一键装 BBRv3 | 替换整个 Linux 内核，改写 GRUB 并重启 | 高 | 普通机器不建议换核，见 [TCP 调优详解](tcp-tuning.md) |
| 传统死参数 TCP 调优 | 往 sysctl 塞入固定大缓冲、端口范围、连接回收参数 | 中 | 不盲抄固定值，按 BDP 和内存推导 |
| 一键加 SWAP / ZRAM | 建 `/swapfile` 写 `/etc/fstab`，或装 `systemd-zram-generator` | 低-中 | 直接用系统自带命令即可 |
| 一键改 SSH 端口 | 改端口配置、放行防火墙、重启服务（Ubuntu 24.04+ 需重启 `ssh.socket`） | 高 | 用 `foxvps ssh-port`（带 120 秒回退）或保留旧窗口分步做 |
| 一键装 Fail2ban | 装包并写监牢配置（需 `backend = systemd` 并同步端口） | 中 | 保留密码登录时按 [手动手册第四步](manual-guide.md#3-安装-fail2ban-防爆破保留密码登录时建议装) 配置 |
| 一键装 Docker | 配置 APT 源与 GPG，安装引擎与 Compose 插件 | 中 | 海外用 `get.docker.com`，大陆用 `LinuxMirrors`；内部端口绑 `127.0.0.1` |
| 一键装 WARP | 建 WireGuard 虚拟网卡，改路由 / DNS 或开本地 SOCKS5 | 中 | 仅适合 IPv6-Only 访问 IPv4 或做 SOCKS5 分流；全局模式会增延迟并可能断 SSH，共享 IP 也非住宅 IP。上游仓库已迁至 [fscarmen/warp (GitLab)](https://gitlab.com/fscarmen/warp) |
| YABS / 融合怪 / NextTrace | 测磁盘、网速、路由，查外部 IP 库与流媒体接口 | 只读为主 | 用活跃官方源，注意高负载和报告上传选项 |

---

## 新机五步验机顺序

1. **性能基准**：先看 CPU、磁盘读写与端口吞吐有没有明显缩水。
2. **三网回程**：分别测电信、联通、移动回程路径，看有没有绕路。
3. **IP 风险**：看黑名单、风控分和机房/住宅属性，多源交叉看。
4. **流媒体与 AI 解锁**：仅作参考，以实际账号访问结果为准。
5. **白天 + 晚高峰复测**：20:00–23:00 用同一目标复测一次，确认晚高峰是否拥塞。

跑长耗时或重度写盘测试前先开 `tmux`，避开业务时段。

---

## 活跃官方工具清单

| 分类 | 工具与官方地址 | 作用 | 副作用 / 隐私提醒 |
| --- | --- | --- | --- |
| 性能基准 | [YABS](https://github.com/masonr/yet-another-bench-script) | `fio` 磁盘 IO、`iperf3` 多节点吞吐、可选 Geekbench 6 | 10–30 分钟、重度读写盘和耗流量 |
| 快速预览 | [Bench.sh](https://github.com/teddysun/across) | 1–3 分钟看基础配置、IO 和多地测速 | 只适合初步摸底 |
| 综合质量 | [NodeQuality](https://run.NodeQuality.com) / [VPS 融合怪](https://gitlab.com/spiritysdx/za) | 串联硬件、IP、回程与解锁生成分项报告 | 向外部服务发送 IP，分享前脱敏 |
| 回程路由 | [NextTrace](https://github.com/nxtrace/NTrace-core) | 展示逐跳路径、ASN 与地理信息 | 单跳只是线索，需看完整路径和丢包 |
| TCP 质量 | [TcpQuality](https://github.com/ibsgss/TcpQuality) | 测三网回程、大包、IPv6 与单线程速度 | 不加 `--no-rank-upload` 会默认上传报告 |
| IP 质量 | XY IP 质量体检（`IP.Check.Place`） | 聚合多家风控评分与黑名单线索 | 各库口径不一，需交叉核对 |
| 流媒体解锁 | 解锁检测（如 `unlock.icmp.ing`） | 检测 Netflix / Disney+ / ChatGPT 等区域判定 | 会暴露 IP，结果随风控变化 |

**NextTrace 常见骨干网 ASN**：电信 CN2 `AS4809`（`59.43`） / 163 `AS4134`（`202.97`）；联通精品 `AS9929` / `AS10099` / 4837 `AS4837`（`219.158`）；移动 CMIN2 `AS58807` / 普通骨干 `AS9808`（`221.183`）。

---

## 日常避坑习惯

- **查仓库维护状态**：先看最后更新时间和 Issues，长期停更的工具箱（如自 2023-12 停更的 `BlueSkyXN/SKY-BOX`）不要往新机上跑。
- **不熟的脚本先下再看**：先 `curl -o` 下载并用 `less` 扫一遍，确认有没有动 SSH、防火墙或上传数据（小内存 Debian 13 不要下到 `/tmp`）。`foxvps docker` / `foxvps tools` 调用的是上游滚动更新地址，不带固定校验哈希，执行前会强制走 HTTPS 并要求确认；需要严格审计时请手动下载审查后再执行。
- **分享结果前脱敏**：公开截图或报告链接前，遮掉公网 IP、主机名和商家备注。

---

[← 返回手动手册](manual-guide.md) · [TCP 调优详解 →](tcp-tuning.md)

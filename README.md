<div align="center">
  <img src="docs/assets/foxvps-icon.svg" alt="Foxvps 图标" width="80" height="80">
  <h1>Foxvps</h1>
  <p>面向 Debian / Ubuntu 的轻量 VPS 初始化脚本与配置手册：防火墙、SSH、内存、BBR 与双栈 IPv4 优先，全原生可回滚</p>
  <p>
    <a href="#快速开始">快速开始</a> ·
    <a href="#一键初始化做什么">初始化清单</a> ·
    <a href="#常用子命令">子命令</a> ·
    <a href="docs/manual-guide.md">手动配置手册</a> ·
    <a href="https://foxmori.com">狐森 Foxmori</a>
  </p>
</div>

适用系统：`Debian 12 / 13`、`Ubuntu 24.04 / 26.04 LTS`。默认以 `root` 运行（普通用户先执行 `sudo -i`）。

## 快速开始

直接启动交互菜单（下载到本地以 `root` 运行时，会自动安装全局命令 `foxvps`）：

```bash
bash <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh)
```

想先看代码再运行，可以先下载到本地审阅：

```bash
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh -o ~/foxvps.sh
less ~/foxvps.sh
bash ~/foxvps.sh
```

> [!TIP]
> 改动防火墙或 SSH 端口时，不要关闭当前终端窗口，另开一个新窗口确认能连上再退出旧连接。脚本首次改动前会自动保存基线快照，随时可运行 `foxvps rollback` 还原。

## 界面预览

启动后顶部显示像素狐标志与本机摘要卡片，下方保留 6 项主菜单（支持 `NO_COLOR=1` 与 `FOXVPS_ASCII=1` 降级）：

```text
  Foxvps v3.0.0  Debian / Ubuntu VPS 初始化与加固  · foxmori.com

╭─ 本机 ──────────────────────────────────────────────────────────
│ 系统  Debian 13 · 6.12 · kvm        内存  1.0Gi · 可用 612Mi
│ 网络  双栈 · IPv4 优先 · bbr+fq     硬盘  20G · 可用 14G
│ 安全  UFW 开 · SSH 22 · 密码登录 开 · Fail2ban 运行 · ZRAM 512M
╰─────────────────────────────────────────────────────────────────

  1  一键初始化  检测后按推荐方案跑完，只确认一次
  2  安全与 SSH  UFW · SSH 端口 · Fail2ban · 密钥
  3  内存与网络  ZRAM / SWAP · BBR · IPv4 优先
  4  Docker      按国内 / 海外自动选源
  5  测速与验机  Bench · NextTrace · NodeQuality
  6  状态与回滚  完整画像 · 换源 · 日志 · 回滚 · 卸载
  ────────────────────
  0  退出

  foxvps ›
```

## 一键初始化做什么

运行 `foxvps auto`（或菜单选 `1`）会先只读检测机器状态并列出本次计划，确认一次后按顺序执行，不适用的步骤自动跳过：

| 步骤 | 项目 | 触发条件 | 具体改动 |
| :-: | --- | --- | --- |
| 1 | **网络优先级** | 双栈公网且 IPv4 连通（含 IPv6 有路由但不通） | 在 `/etc/gai.conf` 标记段写入 5 条标准 glibc `precedence` 表（将 `::ffff:0:0/96` 提至 `100`，整段 8 行），排在 `apt update` 之前；纯 IPv4、纯 IPv6 / NAT64 或已有自定义 `precedence` 规则时跳过 |
| 2 | **基础环境** | 必做 | `apt update && apt upgrade`（可用 `--skip-upgrade` 跳过）、装常用工具（`sudo curl wget ca-certificates ufw nano htop tmux`）、设 `Asia/Shanghai` 时区、补齐 `/etc/hosts` 主机名 |
| 3 | **系统日志** | 根分区 ≤ 10G | 写 `/etc/systemd/journald.conf.d/99-foxvps.conf` 限总量 `200M`、单文件 `50M`；大硬盘保留系统默认 |
| 4 | **防火墙** | 必做（容器缺权限时告警跳过） | 先放行当前 SSH 端口（含当前连接与 `ssh.socket`），遇到针对 SSH 端口的拒绝或来源白名单规则则停手提示人工处理，否则启用 UFW |
| 5 | **Fail2ban** | 密码登录处于开启状态 | 装 `fail2ban` + `python3-systemd`，走 `backend = systemd` 并联动 UFW / nftables；仅密钥登录时跳过 |
| 6 | **内存优化** | 独立内核且尚无 Swap | 内存 ≤ 1200MB 开 ZRAM（`zstd`，`ram/2`；无 `zram` 模块且磁盘余量 ≥ 2.5G 改建 1G SWAP）；≤ 4500MB 且磁盘余量 ≥ 4G 建 2G SWAP（余量不足用 ZRAM）；更大内存或容器机跳过。内存 ≤ 1200MB 时会提前到 `apt upgrade` 之前执行防 OOM |
| 7 | **原生 BBR** | 独立内核且未开启 `bbr + fq` | 写 `/etc/sysctl.d/99-zz-foxvps-bbr.conf` 并即时切换默认网卡队列，不替换内核 |

改 SSH 端口、导入公钥关闭密码、安装 Docker 不会在 `auto` 中强制执行，需要时从主菜单或子命令单独操作。

### 双栈机 IPv4 优先如何验证与撤销

写完 `/etc/gai.conf` 后，脚本会用 `getent ahosts` 自检，若首条记录仍是 IPv6 会自动撤销。你也可以手动确认默认走 IPv4 且 IPv6 照常可用：

```bash
getent ahosts deb.debian.org | head -n 3
curl -sv -o /dev/null https://deb.debian.org 2>&1 | grep -m1 Trying
curl -6 -I --connect-timeout 5 https://deb.debian.org | head -n 1
```

需要恢复系统默认排序时，运行 `foxvps ipv4-first --off`。

## 常用子命令

安装全局命令后可直接调用：

```bash
foxvps              # 打开交互菜单
foxvps auto         # 自动检测并一键初始化（只确认一次）
foxvps status       # 只读机器画像与 Foxvps 托管文件清单（兼容别名 detect）
foxvps ipv4-first   # 双栈机开启 IPv4 优先（支持 status / --off）
foxvps mirror       # 切换或还原系统 APT 源（阿里云 / 清华 / 中科大 / 腾讯 / 官方）
foxvps rollback     # 按基线快照回滚 Foxvps 做过的改动
```

<details>
<summary>展开查看全部子命令与参数</summary>

```text
foxvps                                  打开菜单（本地以 root 运行时顺手安装全局命令）
foxvps auto [--skip-upgrade] [--yes]    检测后一键初始化，只确认一次
foxvps status                           机器画像与托管文件（detect 是它的别名）
foxvps ipv4-first [status|--off] [--yes]
                                        双栈机优先 IPv4 / 查看 / 撤销
foxvps init [--tz Asia/Shanghai] [--skip-upgrade]
foxvps journal [--off]                  系统日志限制为 200M / 取消
foxvps ufw [--ports 80,443] [--yes]
foxvps ssh-port <端口> [--yes]           改 SSH 端口（带 120 秒限时回退）
foxvps ssh-key [--user 用户] [--pubkey "公钥"] [--disable-password] [--yes]
foxvps fail2ban [--port auto|端口[,端口]]
foxvps zram [--off]
foxvps swap [--size 2G] | --off
foxvps bbr
foxvps mirror [official|aliyun|tuna|ustc|tencent|restore|status] [--yes]
foxvps docker [--region auto|global|cn] [--yes]
foxvps tools <bench|nexttrace|nodequality> [--yes]
foxvps rollback [--include-ssh] [--purge-swap] [--yes]
foxvps install [--yes] | uninstall [--yes]
foxvps help | --version
```

环境变量：`NO_COLOR=1` 关闭颜色；`FOXVPS_ASCII=1` 改用 ASCII 框线和符号。

</details>

## 安全边界与回滚说明

本机配置（初始化、IPv4 优先、防火墙、SSH、Fail2ban、ZRAM / SWAP、原生 BBR、APT 换源）全部只调用系统自带工具，不拉取第三方脚本；只有 `foxvps docker` 和 `foxvps tools` 会按需下载对应上游脚本，均强制 HTTPS TLS 1.2 并在执行前要求确认。

Foxvps 将托管标记与首次备份统一存放在 `/var/lib/foxvps/managed/`（旧版 v2 状态会在运行时自动迁移），你按手册自行创建的 `/swapfile`、`zram-generator.conf`、`99-zz-foxvps-*.conf` 或自定义 `/etc/gai.conf` 不会被误删。撤销或回滚 `/etc/gai.conf` 时只移除 Foxvps 标记段内的内容，你在标记段外自行添加的规则不受影响；仅当该文件原本不存在、由 Foxvps 新建且移除标记段后已无其他有效内容时才会删除文件。

`foxvps rollback` 默认恢复原有配置、时区与 `/etc/gai.conf`，并关闭由 Foxvps 开启的 UFW（原本已开启的 UFW 保持不动）；为防误操作断连或丢 Swap，默认保留 SSH 端口/认证配置与 `/swapfile`，需要一并还原时显式传入 `--include-ssh` 或 `--purge-swap`。交互模式下修改 SSH 端口与关闭密码登录默认附带 120 秒独立限时回退，新窗口测不通、Ctrl+C 或断线超时会自动还原（回退窗口内不要重启机器）。

`/etc/gai.conf` 仅对新启动的 glibc 进程即时生效（`apt`、`curl`、`wget`、`ssh`、`python3` 等），不会关闭 IPv6，入站 IPv6 连接与纯 IPv6 目标均不受影响；已在运行的常驻服务需重启生效，Docker 容器内环境与纯 Go 内置解析器不读取宿主机 `/etc/gai.conf`。

## 完整手册与专题文档

不想用脚本、想看清每一步具体命令，或需要做进阶调优，可以直接读对应文档：

| 文档 | 内容 |
| --- | --- |
| [手动配置手册](docs/manual-guide.md) | 从验机、双栈 IPv4 优先、UFW / SSH / Fail2ban、内存到原生 BBR 与 Docker 的完整手敲步骤（冷门排错折叠于各节末尾） |
| [TCP 调优详解](docs/tcp-tuning.md) | BBRv1 与 BBRv3 差别、网卡 `qdisc` 生效盲区、按内存与带宽算 BDP 缓冲、限速器整形与回滚 |
| [SWAP、ZRAM 与 ZSWAP 选型](docs/swap-and-zram.md) | 三种交换机制原理、为什么不建议把 ZRAM 直接叠在大磁盘 Swap 上、Btrfs 注意事项 |
| [常见脚本改动清单与验机工具](docs/scripts-and-tools.md) | 主流一键脚本实际改动对照、五步验机顺序、WARP 说明与活跃上游工具 |

## 常见问题

**NAT 机能用吗？**
可以跑一键初始化，但不要改 SSH 端口，外网入口依赖商家后台端口映射。

**OpenVZ / LXC 容器呢？**
能跑。内存优化与 BBR 会自动跳过，UFW 若缺少 `NET_ADMIN` 权限会告警并跳过，其余步骤照常完成。

**云服务器带网页安全组要注意什么？**
阿里云、腾讯云、AWS、甲骨文等后台另有一层云安全组，放行新端口时需在 UFW 和后台安全组两边同时放行。

**为什么不装 BBRv3？**
BBRv3 尚未进入 Linux 主线内核，安装需替换内核并改写引导，存在重启失联风险。绝大多数机器用发行版自带的 BBRv1 + `fq` 更稳。

---

使用问题与系统兼容反馈请提 [Issues](https://github.com/Foxmori-Official/Foxvps/issues)，更新记录见 [Releases](https://github.com/Foxmori-Official/Foxvps/releases)。本项目以 [AGPL-3.0-or-later](LICENSE) 许可证开源。

<sub>[狐森 Foxmori](https://foxmori.com) 开源工具系列：[`Foxvps`](https://github.com/Foxmori-Official/Foxvps) · [`Foxdown`](https://github.com/Foxmori-Official/Foxdown) · [`Foxmind`](https://github.com/Foxmori-Official/Foxmind) · [`Foxtranslate`](https://github.com/Foxmori-Official/Foxtranslate)</sub>

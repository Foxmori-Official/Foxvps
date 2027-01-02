<div align="center">
  <img src="docs/assets/foxvps-icon.svg" alt="Foxvps 图标" width="80" height="80">
  <h1>Foxvps</h1>
  <p>Debian / Ubuntu VPS 一键配置脚本与手册 — 自动检测机器规格，防火墙、内存、原生 BBR、IPv4 优先一次配好，全原生可回滚</p>
  <p>
    <a href="#快速开始">快速开始</a> ·
    <a href="#一键初始化做什么">初始化清单</a> ·
    <a href="#常用子命令">子命令</a> ·
    <a href="docs/manual-guide.md">手动配置手册</a> ·
    <a href="https://foxmori.com">狐森 Foxmori</a>
  </p>
</div>

<p align="center">适用系统：<code>Debian 12 / 13</code>、<code>Ubuntu 24.04 / 26.04 LTS</code>。默认以 <code>root</code> 运行（普通用户先执行 <code>sudo -i</code>）。</p>

<div align="center">
  <table>
    <tr>
      <td align="center" width="180">
        <img src="https://foxmori.com/assets/foxvps-icon.svg" alt="Foxvps" width="28" height="28"><br>
        <b>Foxvps</b> <sub>（当前）</sub><br>
        <sub>VPS 一键配置</sub>
      </td>
      <td align="center" width="180">
        <a href="https://github.com/Foxmori-Official/Foxdown">
          <img src="https://foxmori.com/assets/foxdown-icon.webp" alt="Foxdown" width="28" height="28"><br>
          <b>Foxdown</b>
        </a><br>
        <sub>桌面与扩展下载器</sub>
      </td>
      <td align="center" width="180">
        <a href="https://github.com/Foxmori-Official/Foxmind">
          <img src="https://foxmori.com/assets/foxmind-icon.svg" alt="Foxmind" width="28" height="28"><br>
          <b>Foxmind</b>
        </a><br>
        <sub>AI 网页摘要归档</sub>
      </td>
      <td align="center" width="180">
        <a href="https://github.com/Foxmori-Official/Foxtranslate">
          <img src="https://foxmori.com/assets/foxtranslate-icon.webp" alt="Foxtranslate" width="28" height="28"><br>
          <b>Foxtranslate</b>
        </a><br>
        <sub>沉浸式双语翻译</sub>
      </td>
    </tr>
  </table>
</div>

## 界面预览

启动后顶部显示像素狐标志与本机摘要卡片，下方保留 6 项主菜单（自动随 GitHub 深色 / 浅色主题切换预览；终端内支持 `NO_COLOR=1` 与 `FOXVPS_ASCII=1` 降级）：

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/preview-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/preview-light.png">
    <img alt="Foxvps v3.0.0 终端主界面预览" src="docs/assets/preview-dark.png" width="760">
  </picture>
</p>

## 狐森 AI 服务

<p align="center">
  <a href="https://foxmori.com/#models">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://foxmori.com/assets/promo/foxmori-ai-banner-zh-dark.webp">
      <source media="(prefers-color-scheme: light)" srcset="https://foxmori.com/assets/promo/foxmori-ai-banner-zh-light.webp">
      <img alt="狐森 Foxmori AI 服务：一份订阅，畅享 GPT 对话与 AI 绘图" src="https://foxmori.com/assets/promo/foxmori-ai-banner-zh-light.webp" width="840">
    </picture>
  </a>
</p>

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

## 一键初始化做什么

运行 `foxvps auto`（或菜单选 `1`）会先检测机器情况并列出计划，确认一次后按顺序执行，不适用的步骤自动跳过：

| 步骤 | 项目 | 什么时候执行 | 具体做什么 |
| :-: | --- | --- | --- |
| 1 | **网络优先级** | 同时有 IPv4 和 IPv6 | 设为 IPv4 优先使用（不关闭 IPv6，纯 IPv6 机自动跳过） |
| 2 | **基础环境** | 必做 | 更新系统软件包、安装常用工具、设为上海时区、修复主机名解析 |
| 3 | **系统日志** | 硬盘 ≤ 10G | 把系统日志限制在 200M 以内，防止小硬盘被日志占满 |
| 4 | **防火墙** | 必做 | 先放行当前 SSH 端口再开启 UFW 防火墙，防断连；已有复杂规则时停手提示 |
| 5 | **Fail2ban** | 开着密码登录 | 自动封禁反复猜 SSH 密码的 IP；只用密钥登录时跳过 |
| 6 | **内存优化** | 约 4G 以下且无 Swap | 1G 左右小内存开 ZRAM 内存压缩；2G–4G 机在硬盘剩余空间够用（≥ 4G）时建 2G 虚拟内存（SWAP），空间不足自动改用 ZRAM 或跳过，不会撑爆硬盘 |
| 7 | **网络加速** | 尚未开启 BBR | 开启系统自带的原生 BBR + fq 加速，不换内核（容器机自动跳过） |

改 SSH 端口、配密钥、装 Docker 不会强制执行，需要时从主菜单单独进入。每一步涉及的配置文件和手敲命令见 [手动配置手册](docs/manual-guide.md)。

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

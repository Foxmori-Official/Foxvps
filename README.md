# Foxvps：2027 Linux VPS 配置教程

适用系统：Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS。
默认用 `root` 执行以下命令；如果是普通用户，先运行 `sudo -i` 切换。
改动防火墙和 SSH 配置时，保持当前窗口不要关，另开一个新窗口确认能连上再退出旧连接。

## 一键脚本

本仓库提供自托管脚本 [foxvps.sh](foxvps.sh)，所有本机配置只调用系统自带工具，不依赖第三方脚本源。启动时会在菜单顶部显示系统、内存、硬盘、网络队列、UFW、SSH 端口、Fail2ban 和 Swap 概要（完整密码登录状态与镜像源信息可用 `foxvps detect` 或菜单 `6` 查看），把菜单精简为 6 项，选 `1. 一键初始化` 确认一次即可自动跑完。首次改动前会保存基线快照，支持 `rollback` 回滚。

```bash
# 直接打开 6 项交互菜单（下载到本地以 root 运行时自动安装全局命令 foxvps）
bash <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh)

# 或者先下载查看内容再运行
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh -o ~/foxvps.sh
less ~/foxvps.sh
bash ~/foxvps.sh
```

常用直达命令（安装后可直接敲 `foxvps`）：

```bash
foxvps auto       # 自动检测并一键初始化（只确认一次）
foxvps detect     # 只读机器画像与自动建议
foxvps mirror     # 可选：切换或还原系统 APT 软件源（阿里云/清华/中科大/腾讯/官方）
foxvps rollback   # 按快照回滚（还原配置与时区，并关闭由 Foxvps 开启的 UFW；默认保留 SSH 和 Swap）
```

手动按后文教程自行创建的配置文件（如 journald、SSH drop-in、Fail2ban、`zram-generator.conf`、`99-zz-foxvps-*.conf`）不含脚本托管标记，运行 `foxvps rollback` 时会自动保留，不会误删。

不想用脚本、想看清每一步具体改了什么，继续往下读手动教程。

## 配置顺序与取舍

按下面这个顺序操作，先摸清机器底细、装齐基础工具再配置防火墙和防爆破，能少走弯路：

| 阶段 | 要做的事 | 建议 | 说明 |
| --- | --- | --- | --- |
| [一、先摸底、先验机](#一先摸底先验机) | 查系统架构、测 IO、回程和 IP | 必做 | 容器机做不了 SWAP 和换核；机器不行趁退款期直接退 |
| [二、系统基础与对时](#二更新系统基础工具与时区) | 更新软件、装必要包、上海时区 | 必做 | 按需装工具，不必把 `nano`+`vim`、`tmux`+`screen` 全装一遍 |
| [三、安全底线](#三安全底线防火墙防爆破与-ssh-加固) | UFW、改 SSH 端口、Fail2ban；按需配密钥 | 必做 | 保留密码登录时建议配 UFW、强密码加 Fail2ban；密钥登录门槛稍高，按需选做 |
| [四、内存配置](#四按内存规格配置-zram-与-swap) | 按内存选 ZRAM / SWAP | 看情况 | 512M–1G 优先 ZRAM，1G–4G 常规盘机选 SWAP 或 ZSWAP，4G 以上可不动 |
| [五、网络与 TCP 调优](#五网络与-tcp-调优) | 原生 BBR + `fq`；进阶按实测调优 | 推荐 | 先开 2 行原生 BBR；单线程跑不满再看 [TCP 调优详解](docs/tcp-tuning.md) |
| [六、按需工具](#六按需业务工具docker-与-warp) | Docker 与 Cloudflare WARP | 按需 | 用不到就别装；装 Docker 注意内部端口绑 `127.0.0.1`，避免绕过 UFW |

---

## 一、先摸底、先验机

刚拿到一台 VPS，先确认底细再改配置。如果是 OpenVZ 或 LXC 容器机，内核由宿主共享，后续开不了 SWAP、用不了 ZRAM，也改不了部分网络队列。硬件缩水、回程绕路或 IP 进黑名单，最好在退款窗口内就测出来。

下面这组命令只读取信息，不改任何文件：

```bash
grep PRETTY_NAME /etc/os-release
uname -r
systemd-detect-virt
free -h
df -hT / /tmp
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
```

重点看两项：

- `systemd-detect-virt` 输出 `kvm`、`xen` 或 `vmware` 属于独立内核，后面步骤都能做；输出 `openvz` 或 `lxc` 说明受容器限制。
- `df -hT /tmp` 在 Debian 13 上默认显示 `tmpfs`，说明 `/tmp` 直接占内存。512MB–1GB 小内存机器往 `/tmp` 下大文件或编译代码，容易吃光内存。

想顺便测硬件和回程，先跑这两条常用入口就行（完整工具清单和注意事项见 [docs/scripts-and-tools.md](docs/scripts-and-tools.md)）：

```bash
# 快速看硬件、磁盘读写与多地测速（1-3 分钟）
bash <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/teddysun/across/master/bench.sh)

# 安装 NextTrace 后查三网回程（例：上海电信 / 北京联通 / 广州移动）
bash <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh)
nexttrace 101.227.255.45
nexttrace 202.106.0.20
nexttrace 211.136.192.6
```

公开截图或贴报告链接前，记得遮掉公网 IP、主机名和商家备注。

---

## 二、更新系统、基础工具与时区

### 1. 更新系统与基础包

新开的 VPS 镜像通常是几个月前构建的，先更新软件包补齐已知漏洞，再装后续常用的命令：

```bash
apt update && apt upgrade -y
apt install -y sudo curl wget ca-certificates ufw
```

部分云镜像默认自带的软件源偶尔同步滞后，如果 `apt update` 速度慢或提示 `Release file ... is expired`，可以运行 `foxvps mirror` 切换到阿里云、清华、中科大、腾讯或官方源（改前自动备份，随时可 `foxvps mirror restore` 还原）。

这两行里每一项的作用如下：

| 命令 / 包名 | 作用 | 不装/不跑会怎样 |
| --- | --- | --- |
| `apt update` | 刷新本地软件目录清单 | 只更新清单不改程序；不跑可能拉不到最新包信息 |
| `apt upgrade -y` | 把已装软件升级到新版并打安全补丁 | `-y` 自动确认，不需手动逐次按回车 |
| `sudo` | 让普通用户临时以管理员权限执行命令 | 部分 Debian 最小化镜像默认没带 |
| `curl` / `wget` | 命令行下载与请求网址 | 拉脚本、测试接口都要用 |
| `ca-certificates` | 系统的 HTTPS 根证书库 | 缺少它时请求 `https://` 会报证书验证失败 |
| `ufw` | 防火墙规则管理工具 | 下一步开启防火墙用到 |

不少帖子还会推荐一次性装十几个工具。其实没必要把 `nano` 和 `vim`、`tmux` 和 `screen` 成对装上，用不上的 `python3-pip` 也可以先留着需要再装。平时敲命令排障的话，补下面这几个就够顺手：

```bash
apt install -y nano htop tmux git lsof jq unzip
```

其中 `tmux` 用来在服务器后台挂会话，跑长测试前开一个，电脑断网也不会打断任务；`htop` 用来直观查看 CPU、内存和进程占用。

### 2. 设置上海时区与检查对时

海外机默认多用 UTC 时间，和北京时间差 8 小时。改时区只改变显示方式，更关键的是确认 NTP 自动对时处于开启状态——时间偏差过大，HTTPS 证书校验、2FA 动态验证码和部分加密协议会直接报错。

```bash
timedatectl set-timezone Asia/Shanghai
timedatectl
```

输出中能看到 `Time zone: Asia/Shanghai` 和 `System clock synchronized: yes`。

若以后运行 `sudo` 时出现 `sudo: unable to resolve host xxx: Name or service not known`，说明系统主机名没写进本地解析，不影响命令执行，补一行即可消除：

```bash
HN="$(hostname)"
if (LC_ALL=C; [[ "$HN" =~ ^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)*$ ]]) && [ "${#HN}" -le 253 ]; then
  HN="$HN" awk '{sub(/\r$/, ""); sub(/#.*$/, ""); for(i=2;i<=NF;i++) if($i==ENVIRON["HN"]){found=1}} END{exit !found}' /etc/hosts || {
    [ -s /etc/hosts ] && [ "$(tail -c 1 /etc/hosts | wc -l | tr -d ' ')" -eq 0 ] && printf '\n' >> /etc/hosts
    printf '127.0.0.1 %s\n' "$HN" >> /etc/hosts
  }
fi
```

### 3. 限制系统日志大小（可选，10GB 以内小硬盘再做）

`systemd-journald` 默认已有限制（分区容量的 10%、最多 4GB），20GB 以上硬盘正常使用不用管。只有 5GB–10GB 极小硬盘想多腾出几百 MB 空间时，再用独立的 drop-in 文件压到总计 `200M`、单文件 `50M`：

```bash
journalctl --vacuum-size=200M

mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-foxvps.conf << 'EOF'
[Journal]
SystemMaxUse=200M
SystemMaxFileSize=50M
EOF

systemctl restart systemd-journald
journalctl --disk-usage
```

执行清理时提示 `freed 0B`，说明当前日志还不到 `200M`，属于正常情况。

### 4. 自动安全更新（按需）

个人长期在线、平时很少登录巡检的服务器，可以装 `unattended-upgrades` 自动拉取官方安全补丁。需要自己控制重启和维护窗口的生产机可以不装：

```bash
apt install -y unattended-upgrades
dpkg-reconfigure -plow unattended-upgrades
```

---

## 三、安全底线：防火墙、防爆破与 SSH 加固

公网 IP 接上网几分钟就会收到 22 端口的扫描尝试。先配置防火墙、改端口或装上 Fail2ban，再根据自己多设备登录的习惯决定要不要换成密钥登录。

### 1. 开启 UFW 防火墙（必做）

开启防火墙前必须先放行当前 SSH 端口，否则执行 `ufw enable` 后连接会直接断开。

```bash
ufw default deny incoming
ufw default allow outgoing

ufw allow ssh       # 默认 22 端口；若原本使用其他端口，改成 你的端口/tcp
ufw allow 80/tcp    # 建站或申请 HTTPS 证书需要，不建站可先跳过
ufw allow 443/tcp   # HTTPS 或加密服务需要

ufw enable
ufw status
```

输入 `ufw enable` 后按提示输入 `y` 回车。阿里云、腾讯云、甲骨文、AWS 等商家的网页后台还有一层安全组或云防火墙，新开端口时两边都要放行。若机器通过内核参数（如 `ipv6.disable=1`）禁用了 IPv6，需先在 `/etc/default/ufw` 中将 `IPV6=yes` 改为 `IPV6=no`，否则 `ufw enable` 会因调用 `ip6tables` 失败。

### 2. 修改 SSH 端口（推荐，NAT 机跳过）

改用高位端口可以挡掉大部分针对 22 端口的常规扫描，认证日志也会少很多。操作前确认两件事：

- NAT 共享 IPv4 的机器不要改 SSH 端口，外网入口依赖商家后台端口映射。
- 保持当前窗口不要关，等新端口测通后再删掉 22 端口的放行规则。

下面以 `55555` 为例（可自选 10000–65535）：

```bash
NEW_PORT=55555

ufw allow "${NEW_PORT}/tcp"

cat > /etc/ssh/sshd_config.d/00-foxvps-port.conf << EOF
Port ${NEW_PORT}
EOF

mkdir -p /run/sshd
sshd -t

# 兼容 Ubuntu 24.04/26.04 的 ssh.socket 与 Debian 的 ssh/sshd 服务
systemctl daemon-reload
if systemctl is-active --quiet ssh.socket; then
  systemctl stop ssh.service 2>/dev/null || true
  systemctl restart ssh.socket
else
  systemctl restart ssh || systemctl restart sshd
fi

ss -tlnp | grep "${NEW_PORT}"
```

Ubuntu 24.04 和 26.04 LTS 默认由 `ssh.socket` 接管端口，只重启 `ssh` 或 `sshd` 端口不会变化。如果 `/etc/systemd/system/ssh.socket.d/`、`/run/systemd/system/ssh.socket.d/`、`/usr/local/lib/systemd/system/ssh.socket.d/` 或 `/usr/lib/systemd/system/ssh.socket.d/` 下存在自定义或被 `/dev/null` 屏蔽的 `*.conf` drop-in、`/etc/systemd/system/ssh.socket`、`/run/systemd/system/ssh.socket` 或 `/usr/local/lib/systemd/system/ssh.socket` 存在直接单元覆写，或 `sshd-socket-generator` 缺失、被 `{/etc,/run,/usr/local/lib}/systemd/system-generators/` 屏蔽/覆写，还需创建 `/etc/systemd/system/ssh.socket.d/zz-foxvps-port.conf`（必须先用空的 `ListenStream=` 清空继承项再写入新端口；默认双栈写 `BindIPv6Only=both` 与 `ListenStream=55555`，纯 IPv6 监听改用 `BindIPv6Only=ipv6-only` 与 `ListenStream=[::]:55555`，内核已禁用 IPv6 即 `ipv6.disable=1` / 无 `/proc/sys/net/ipv6` 时去掉 `BindIPv6Only=both` 并写 `ListenStream=0.0.0.0:55555`），或直接运行 `foxvps ssh-port 55555` 自动处理：

```ini
[Socket]
BindIPv6Only=both
ListenStream=
ListenStream=55555
```

看到新端口已在监听后，另开终端用 `ssh -p 55555 root@你的VPS_IP` 测试登录。确认能登进去，再回到 VPS 执行 `ufw delete allow ssh`。如果 `ss -tlnp` 里看到 `22` 仍开着，用 `grep -rniE '^[[:space:]]*Port([[:space:]]*=[[:space:]]*|[[:space:]]+)[0-9]+' /etc/ssh/` 检查并注释旧的 `Port 22`，再执行一次重启命令。

### 3. 安装 Fail2ban 防爆破（推荐，保留密码登录时建议装）

密码登录操作简单，跨电脑和手机连接也方便，目前仍是大多数人的默认方式。保留密码登录时，用强密码配合 Fail2ban 自动封禁连续试错的 IP，能挡住绝大多数暴力破解。（如果后面在第 4 步关掉了密码只用密钥、而且不跑公网 Web 服务，跳过 Fail2ban 可以省一点常驻内存。）

Debian 12 / 13 默认不装 `rsyslog`，磁盘上没有 `/var/log/auth.log`，老配置写死该路径会启动报错。这里统一走 `backend = systemd` 并联动 `ufw`：

```bash
apt install -y fail2ban python3-systemd

cat > /etc/fail2ban/jail.d/99-foxvps.local << 'EOF'
[sshd]
enabled = true
backend = systemd
banaction = ufw
banaction_allports = ufw
# 若第 2 步改了 SSH 端口，建议同步改为实际数字如 55555（banaction=ufw 默认按源 IP 封禁全端口，切换为 nftables 时按此 port 生效；不要写行内 # 注释）
port = ssh
maxretry = 3
findtime = 10m
bantime = 24h
EOF

systemctl enable fail2ban --now
fail2ban-client status sshd
```

Debian/Ubuntu 上的 `banaction = ufw` 会直接按源 IP 封禁全部端口。如果未启用 UFW，先执行 `apt install -y nftables`，再把上面两处 `ufw` 分别换成 `nftables` 和 `nftables[type=allports]`。

### 4. 配置 Ed25519 密钥并关闭密码登录（可选）

密钥登录安全性更高，但多设备使用时需要管理私钥文件，操作门槛比密码登录高一些。如果只在固定电脑上使用、或者同时管理多台服务器希望免密登录，可以按下面 4 步开启；平时习惯用强密码的机器跳过这一步即可。

**第 1 步：在你自己的电脑上生成密钥（不是在 VPS 上）**

打开你电脑本地的终端（macOS 的“终端”、Linux 终端或 Windows 的 PowerShell），运行：

```bash
ssh-keygen -t ed25519
```

过程中会有两处提示：
- 提示保存路径（`Enter file in which to save the key`）时直接回车，使用默认位置（macOS / Linux 在 `~/.ssh/`，Windows 在 `C:\Users\你的用户名\.ssh\`）。
- 提示 `Enter passphrase` 时，想免密直接连就连续回车留空；想多一层口令保护就输入一个私钥密码并回车确认。

生成后会得到两个文件：
- `id_ed25519`（无后缀）：私钥，只留在你自己的电脑上，不要发给任何人，也不要传到服务器。
- `id_ed25519.pub`（带 `.pub`）：公钥，下面要传到 VPS 上。

**第 2 步：把公钥传到 VPS**

第 2 小节改过 SSH 端口就把下面命令里的 `55555` 换成实际端口；没改端口就把 `-p 55555` 整段删掉。执行时会要求输入一次当前 VPS 密码：

- **macOS / Linux 终端**：
  ```bash
  ssh-copy-id -i ~/.ssh/id_ed25519.pub -p 55555 root@你的VPS_IP
  ```
- **Windows PowerShell**（Windows 自带终端没有 `ssh-copy-id`，用下面这行）：
  ```powershell
  Get-Content $HOME\.ssh\id_ed25519.pub | ssh -p 55555 root@你的VPS_IP "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
  ```

如果平时用的是 Termius、FinalShell、MobaXterm 等客户端，也可以在其密钥管理里导入或生成密钥，再把 `id_ed25519.pub` 里的那一整行文本追加到 VPS 的 `/root/.ssh/authorized_keys` 中。

**第 3 步：新开终端测试免密登录**

保持当前已连上的 VPS 窗口不要关，新开一个本地终端运行（没改端口去掉 `-p 55555`）：

```bash
ssh -p 55555 root@你的VPS_IP
```

确认不再询问 VPS 密码、直接能登进服务器（若第 1 步设了私钥口令，这里会问私钥口令而不是 VPS 密码）。

**第 4 步：确认成功后再在 VPS 上关闭密码登录**

```bash
cat > /etc/ssh/sshd_config.d/00-foxvps-auth.conf << 'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

mkdir -p /run/sshd && sshd -t && if systemctl is-active --quiet ssh.socket; then systemctl reload ssh 2>/dev/null || { systemctl stop ssh.service 2>/dev/null || true; systemctl restart ssh.socket; }; else systemctl reload ssh || systemctl reload sshd; fi

# 使用非回环远端上下文核对最终生效值（避免 Match Address 127.0.0.1 遮蔽），必须看到 passwordauthentication no 和 kbdinteractiveauthentication no
# 若配置里存在 Match User root，也再换一个非匹配用户（例如 user=nobody）复核一次，避免其他账号仍允许密码登录
sshd -T -C user=root,host=remote.invalid,addr=203.0.113.1 | grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) '
```

如果输出里仍是 `passwordauthentication yes`，通常是 `/etc/ssh/sshd_config` 主文件在 `Include /etc/ssh/sshd_config.d/*.conf` 之前已存在 `PasswordAuthentication yes`，或存在字典序早于 `00-foxvps-auth.conf` 的其他 drop-in 文件 / `Match` 段覆盖。SSH 同名参数遵循“先读到的生效”，跑 `LC_ALL=C grep -rniE 'PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication' /etc/ssh/` 找到对应行改成 `no` 或注释掉，再重载服务并复查一次。

---

## 四、按内存规格配置 ZRAM 与 SWAP

先看 `free -h` 里的 **`available`**（可用内存），不要只看 `free`——Linux 会拿空闲内存做磁盘缓存，真要用时会自动腾出来。

参考下面规格二选一，不要把 ZRAM 直接叠在大磁盘 SWAP 上（原因见 [docs/swap-and-zram.md](docs/swap-and-zram.md)）：

- 4GB 以上且负载较轻：可以不配。
- 512MB–1GB 内存，或磁盘 I/O 很差：选方案 A（ZRAM，内存中用 `zstd` 压缩，不写盘）。
- 1GB–4GB 内存、磁盘富余的 SSD / NVMe：选方案 B（传统 2GB `/swapfile`，不占 CPU；进阶可了解 ZSWAP）。
- OpenVZ / LXC 容器机：通常没有权限自建，先跳过。

下面两条方案全部调用系统自带工具，不依赖外部脚本源。

### 方案 A：ZRAM（`systemd-zram-generator` + `zstd`）

```bash
apt install -y systemd-zram-generator

cat > /etc/systemd/zram-generator.conf << 'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
fs-type = swap
EOF

cat > /etc/sysctl.d/99-zz-foxvps-memory.conf << 'EOF'
vm.swappiness = 100
vm.page-cluster = 0
EOF

modprobe zram
systemctl daemon-reload
systemctl start systemd-zram-setup@zram0.service
systemctl start dev-zram0.swap
# Debian 12 / Ubuntu 24.04 上 sysctl --system 会最后再读 /etc/sysctl.conf，补一次 sysctl -p 确保即时生效
sysctl --system
sysctl -p /etc/sysctl.d/99-zz-foxvps-memory.conf
swapon --show && zramctl
```

*(手动创建的 `/etc/systemd/zram-generator.conf` 和 `/etc/sysctl.d/99-zz-foxvps-memory.conf` 不含 Foxvps 托管标记，`foxvps rollback` 不会自动删除它们，需按下方命令手动清理。)*

使用纯 ZRAM 时 `vm.swappiness` 调高到 `100`、`vm.page-cluster` 设为 `0`，让系统积极压缩冷内存页腾出空间。如果精简云内核未编译 `zram` 模块导致启动失败，运行下面命令清理配置并恢复默认值，再改用方案 B：

```bash
rm -f /etc/systemd/zram-generator.conf /etc/sysctl.d/99-zz-foxvps-memory.conf
systemctl daemon-reload
sysctl -w vm.swappiness=60 vm.page-cluster=3
```

### 方案 B：传统磁盘 SWAP（以 2GB 为例）

```bash
install -m 600 /dev/null /swapfile \
  && (fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress) \
  && chmod 600 /swapfile \
  && mkswap /swapfile \
  && swapon /swapfile

grep -qE '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab

echo 'vm.swappiness = 10' > /etc/sysctl.d/99-zz-foxvps-memory.conf
sysctl --system
sysctl -p /etc/sysctl.d/99-zz-foxvps-memory.conf

swapon --show && free -h
```

*(手动创建的 `/etc/sysctl.d/99-zz-foxvps-memory.conf` 不含 Foxvps 托管标记，`foxvps rollback` 不会自动删除它。)*

磁盘比内存慢得多，`vm.swappiness` 调低到 `10` 是为了尽量少读写硬盘。根分区为 Btrfs 文件系统时，推荐直接用 `btrfs filesystem mkswapfile --size 2g /swapfile`；如果手动用 `dd`，必须先用 `install -m 600 /dev/null /swapfile` 创建 600 权限空文件并执行 `chattr +C /swapfile` 关闭写时复制，写入数据后再执行 `chmod 600 /swapfile`。

---

## 五、网络与 TCP 调优

先分清三个常被混在一起的概念：

- **原生 BBR（BBRv1）**：Linux 4.9 以上内核自带的拥塞控制算法，2 行配置即可开启。
- **BBRv3**：第三代改进版。截至 2026 年底，它仍未合入 Linux 主线内核（Debian 13 的 6.12 LTS 和 Ubuntu 24.04/26.04 的 6.8/7.0 自带的 `bbr` 都是 BBRv1）。网上的“一键 BBRv3”需要替换整个内核并修改引导，存在重启失联风险，普通机器不建议折腾。
- **TCP 调优**：包含拥塞控制、网卡队列规则（`qdisc`）、读写缓冲区（BDP）、路由初始窗口（`initcwnd`）、连接队列和针对商家限速器的出向整形（HTB + `fq`）。

Debian 13 已经移除了 `/etc/sysctl.conf`，参数必须写入 `/etc/sysctl.d/`。先做下面这 2 行基础配置：

```bash
cat > /etc/sysctl.d/99-zz-foxvps-bbr.conf << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

sysctl --system
sysctl -p /etc/sysctl.d/99-zz-foxvps-bbr.conf

# 核对参数与网卡实际队列
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
tc qdisc show
```

*(手动创建的 `/etc/sysctl.d/99-zz-foxvps-bbr.conf` 不含 Foxvps 托管标记，`foxvps rollback` 不会自动删除它；如需撤销请删掉该文件并按原值用 `sysctl -w` 写回或重启。)*

改完 `default_qdisc` 后，已经启动的网卡有时仍停留在 `fq_codel`。确认主网卡名（如 `eth0` 或 `ens3`）和当前 root 队列：

```bash
# 单队列网卡（如 fq_codel / pfifo_fast）
tc qdisc replace dev 你的网卡名 root fq

# 多队列网卡（root 为 mq 时保留 mq，让全部发送子队列按新的 default_qdisc=fq 重建）
tc qdisc replace dev 你的网卡名 root mq
```

如果开启原生 BBR + `fq` 后单线程仍然跑不满标称带宽，或者高负载时重传偏高，接着看完整专题：[TCP 调优详解（BBR / BBRv3 / BDP 缓冲 / 限速器整形与回滚）](docs/tcp-tuning.md)。

---

## 六、按需业务工具：Docker 与 WARP

### Docker（要跑容器再装）

Ubuntu 26.04 LTS 已移除 cgroup v1，不要装过于老旧的 Docker 版本。运行远程安装脚本前，也可先用 `curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 <URL> -o docker-install.sh && less docker-install.sh` 下载查看内容再执行。

**海外 VPS（官方安装脚本）：**

```bash
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://get.docker.com | sh
systemctl enable docker --now
docker compose version
```

**大陆服务器（国内镜像源）：**

使用开源脚本 [LinuxMirrors](https://github.com/SuperManito/LinuxMirrors)（运行后可交互选择阿里云、腾讯云、清华等软件源，并按需配置 Docker Hub 镜像加速；使用 `foxvps docker --region cn --yes` 非交互安装时，软件源用 `mirrors.aliyun.com/docker-ce`，Docker Hub 默认走官方 `registry.hub.docker.com`，如需加速请显式传 `--registry <你的加速域名[:端口]>`）：

```bash
bash <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://linuxmirrors.cn/docker.sh) --protocol https --close-firewall false
systemctl enable docker --now
docker compose version
```

如果能访问 `get.docker.com`、只想把安装包源切到阿里云，也可以直接跑（该方式仍需先连通 `get.docker.com`；大陆机器若遇连接重置，直接用上面的 `LinuxMirrors`）：

```bash
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://get.docker.com | sh -s -- --mirror Aliyun
systemctl enable docker --now
docker compose version
```

大陆服务器后续拉取 Docker Hub 镜像较慢时，阿里云、腾讯云、华为云用户可在各自控制台免费领取专属镜像加速地址。

装完注意一件事：**Docker 映射端口（如 `-p 5432:5432`）走的是 `PREROUTING` 和 `FORWARD` 链，会绕过 UFW 所在的 `INPUT` 链。** 不需要公网直连的数据库和后台面板，端口一律写成 `-p 127.0.0.1:5432:5432`，对外走反代，自己管理走 SSH 隧道。平时用 `docker ps --format "table {{.Names}}\t{{.Ports}}"` 检查有没有误绑到 `0.0.0.0`。

### Cloudflare WARP（按需）

适合 IPv6-Only 小鸡访问 IPv4 资源，或单独给特定域名做 SOCKS5 分流出口。Cloudflare 共享出口 IP 并非住宅 IP，部分网站仍会弹验证；全局接管也会多绕一跳增加延迟，甚至误改默认路由断掉 SSH。上游仓库 [fscarmen/warp](https://gitlab.com/fscarmen/warp) 已迁至 GitLab。

---

## 拓展阅读

- [TCP 调优详解：从 BBR、BBRv3 到 BDP 缓冲与限速器整形](docs/tcp-tuning.md)
- [SWAP、ZRAM、ZSWAP 原理与选型](docs/swap-and-zram.md)
- [常见一键脚本改动清单与 2026 验机工具](docs/scripts-and-tools.md)

脚本入口见 [foxvps.sh](foxvps.sh)；遇到使用问题或发现系统兼容差异可在仓库 Issues 反馈。

参考来源（核验时间：2026-12）：NodeSeek 社区经验贴、[Kylin010/tcpfit](https://github.com/Kylin010/tcpfit)、[VPSKnow VPS 工具页](https://vpsknow.com/vps-tools)，以及 Debian 13 / Ubuntu 24.04 & 26.04 官方文档。

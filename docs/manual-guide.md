# Linux VPS 手动配置手册

适用系统：Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS。默认以 `root` 执行（普通用户先运行 `sudo -i`）。
改动防火墙和 SSH 配置时，保持当前窗口不要关，另开一个新窗口确认能连上再退出旧连接。

## 一、先摸底、先验机

OpenVZ / LXC 容器共享宿主机内核，做不了 SWAP、ZRAM 和换核；硬件缩水、回程绕路或 IP 进黑名单，最好在退款窗口内测出来。以下只读命令不改任何文件：

```bash
grep PRETTY_NAME /etc/os-release && uname -r && systemd-detect-virt
free -h && df -hT / /tmp
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
```

`systemd-detect-virt` 输出 `kvm` / `xen` / `vmware` 属独立内核；输出 `openvz` / `lxc` 受容器限制。Debian 13 上 `/tmp` 默认是 `tmpfs`（直接占内存），小内存机器不要往 `/tmp` 下大文件或编译代码。硬件与回程验机工具见 [常见一键脚本与验机工具](scripts-and-tools.md)。

## 二、双栈 VPS 优先使用 IPv4（纯 IPv6 机跳过）

不少双栈 VPS 的 IPv6 线路绕路或丢包严重，但 glibc 默认优先选 IPv6，常让 `apt update`、`curl` 先卡在 IPv6 上。改 `/etc/gai.conf` 只调整同时有 A 与 AAAA 记录时的优先级，不关闭 IPv6，入站连接和纯 IPv6 目标都不受影响。

先确认机器确实双栈且 IPv4 连通（纯 IPv4 无需改，纯 IPv6 / NAT64 严禁写入）：

```bash
ip -4 route show default && ip -6 route show default
curl -4 -sI --connect-timeout 3 https://deb.debian.org | head -n 1
```

glibc 见到任意一条生效的 `precedence` 就会替换整张内置默认表，因此必须把 5 条标准表写齐，只把 IPv4 映射前缀 `::ffff:0:0/96` 从 `10` 提到 `100`：

```bash
[ -f /etc/gai.conf ] && cp -p /etc/gai.conf /etc/gai.conf.bak
cat >> /etc/gai.conf << 'EOF'
# >>> foxvps-ipv4-first >>>
# 完整保留 glibc 默认 precedence 表，仅将 IPv4 (::ffff:0:0/96) 提至 100
precedence  ::1/128        50
precedence  ::/0           40
precedence  2002::/16      30
precedence  ::/96          20
precedence  ::ffff:0:0/96  100
# <<< foxvps-ipv4-first <<<
EOF
```

验证默认走 IPv4 且 IPv6 仍通（仅对新启动的 glibc 进程即时生效；纯 Go 静态程序与 Docker 容器内不读宿主机 `/etc/gai.conf`）：

```bash
getent ahosts deb.debian.org | head -n 3
curl -sv -o /dev/null https://deb.debian.org 2>&1 | grep -m1 Trying
curl -6 -I --connect-timeout 5 https://deb.debian.org | head -n 1
```

撤销时删掉标记段或从 `/etc/gai.conf.bak` 还原。

## 三、更新系统、基础工具与时区

```bash
apt update && apt upgrade -y
apt install -y sudo curl wget ca-certificates ufw nano htop tmux
timedatectl set-timezone Asia/Shanghai && timedatectl
```

镜像源慢或报 `Release file ... is expired` 时，先检查对时或运行 `foxvps mirror` 换源。确认 `timedatectl` 显示 `System clock synchronized: yes`（时间偏差过大会导致 HTTPS 证书校验与 2FA 报错）。若 `sudo` 报 `unable to resolve host`，补一行本机解析：

```bash
grep -qw "$(hostname)" /etc/hosts || echo "127.0.0.1 $(hostname)" >> /etc/hosts
```

20GB 以上硬盘无需调整 `systemd-journald`（系统默认上限为分区 10%、最多 4GB）；5GB–10GB 小硬盘可写入 `/etc/systemd/journald.conf.d/99-foxvps.conf`（`[Journal]` 下设 `SystemMaxUse=200M`、`SystemMaxFileSize=50M`）并执行 `journalctl --vacuum-size=200M && systemctl restart systemd-journald`。长期无人值守机可按需安装 `unattended-upgrades` 自动打安全补丁。

## 四、安全底线：UFW、SSH 与 Fail2ban

### 1. 开启 UFW 防火墙（必做）

开启前必须先放行当前 SSH 端口，否则 `ufw enable` 会直接断连：

```bash
ufw default deny incoming && ufw default allow outgoing
ufw allow ssh       # 默认 22；非 22 端口改为 你的端口/tcp
ufw allow 80/tcp    # 不建站可跳过
ufw allow 443/tcp
ufw enable && ufw status
```

阿里云、腾讯云、AWS、甲骨文等商家后台另有一层安全组，放行端口时两边都要开。内核通过 `ipv6.disable=1` 禁用 IPv6 时，需先把 `/etc/default/ufw` 中的 `IPV6=yes` 改为 `IPV6=no`。

### 2. 修改 SSH 端口（推荐，NAT 机跳过）

NAT 共享 IPv4 机器不要改 SSH 端口，否则后台端口映射失效。以 `55555` 为例（自选 1024–65535）：

```bash
NEW_PORT=55555
ufw allow "${NEW_PORT}/tcp"
printf 'Port %s\n' "$NEW_PORT" > /etc/ssh/sshd_config.d/00-foxvps-port.conf
mkdir -p /run/sshd && sshd -t && systemctl daemon-reload
if systemctl is-active --quiet ssh.socket; then
  systemctl stop ssh.service 2>/dev/null || true && systemctl restart ssh.socket
else
  systemctl restart ssh || systemctl restart sshd
fi
ss -tlnp | grep ":${NEW_PORT}\b"
```

另开终端跑 `ssh -p 55555 root@你的VPS_IP` 测通后，再回到 VPS 执行 `ufw delete allow ssh`。

<details>
<summary>排障：Ubuntu 24.04/26.04 的 ssh.socket 端口没生效，或 22 端口仍开着</summary>

若存在自定义 `ssh.socket.d/*.conf` 覆写导致端口没变，新建 `/etc/systemd/system/ssh.socket.d/zz-foxvps-port.conf`（必须先写空 `ListenStream=` 清空继承项；禁 IPv6 时去掉 `BindIPv6Only=both` 并改为 `ListenStream=0.0.0.0:55555`）：

```ini
[Socket]
BindIPv6Only=both
ListenStream=
ListenStream=55555
```

若 `ss -tlnp` 里看到 `22` 仍开着，跑 `grep -rniE '^[[:space:]]*Port[[:space:]=]+[0-9]+' /etc/ssh/` 注释旧的 `Port 22` 后重载。

</details>

### 3. 安装 Fail2ban 防爆破（保留密码登录时建议装）

Debian 12 / 13 默认无 `/var/log/auth.log`，统一走 `backend = systemd` 并联动 UFW（改过 SSH 端口时把 `port = ssh` 改成实际数字；未开 UFW 时先装 `nftables` 并把两处 `ufw` 换成 `nftables` 与 `nftables[type=allports]`）：

```bash
apt install -y fail2ban python3-systemd
cat > /etc/fail2ban/jail.d/99-foxvps.local << 'EOF'
[sshd]
enabled = true
backend = systemd
banaction = ufw
banaction_allports = ufw
port = ssh
maxretry = 3
findtime = 10m
bantime = 24h
EOF
systemctl enable fail2ban --now && fail2ban-client status sshd
```

### 4. 配置 Ed25519 密钥并关闭密码登录（可选）

1. **在本地电脑终端生成密钥**：`ssh-keygen -t ed25519`（私钥 `id_ed25519` 留在本地，只上传 `.pub` 公钥）。
2. **上传公钥到 VPS**（没改端口删掉 `-p 55555`）：
   - macOS / Linux：`ssh-copy-id -i ~/.ssh/id_ed25519.pub -p 55555 root@你的VPS_IP`
   - Windows PowerShell：
     ```powershell
     Get-Content $HOME\.ssh\id_ed25519.pub | ssh -p 55555 root@你的VPS_IP "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
     ```
3. **另开终端测试免密登录**：`ssh -p 55555 root@你的VPS_IP`，确认不问 VPS 密码能登进去。
4. **确认成功后再关闭密码登录**：
   ```bash
   cat > /etc/ssh/sshd_config.d/00-foxvps-auth.conf << 'EOF'
   PubkeyAuthentication yes
   PasswordAuthentication no
   KbdInteractiveAuthentication no
   EOF
   mkdir -p /run/sshd && sshd -t && (systemctl reload ssh || systemctl reload sshd)
   sshd -T -C user=root,host=remote.invalid,addr=203.0.113.1 | grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) '
   ```

<details>
<summary>排障：核对结果仍是 passwordauthentication yes</summary>

OpenSSH 同名参数遵循“先读到的生效”。跑 `LC_ALL=C grep -rniE 'PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication' /etc/ssh/`，找到主文件里排在 `Include` 之前或 `Match` 段中的 `yes` 改为 `no` 或注释，重载后再用 `user=root` 和 `user=nobody` 各复查一次。

</details>

## 五、内存优化：ZRAM 或传统 SWAP（二选一）

选型原理、LRU 反转与 Btrfs 注意事项见 [SWAP、ZRAM、ZSWAP 原理与选型](swap-and-zram.md)（不要把 ZRAM 叠在大磁盘 SWAP 上，容器机跳过）。

### 方案 A：ZRAM（512MB–1GB 小内存或慢盘）

```bash
apt install -y systemd-zram-generator
cat > /etc/systemd/zram-generator.conf << 'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
fs-type = swap
EOF
printf 'vm.swappiness = 100\nvm.page-cluster = 0\n' > /etc/sysctl.d/99-zz-foxvps-memory.conf
modprobe zram && systemctl daemon-reload
systemctl start systemd-zram-setup@zram0.service dev-zram0.swap
sysctl -p /etc/sysctl.d/99-zz-foxvps-memory.conf && swapon --show && zramctl
```

<details>
<summary>排障：精简云内核缺 zram 模块启动失败</summary>

运行 `rm -f /etc/systemd/zram-generator.conf /etc/sysctl.d/99-zz-foxvps-memory.conf && systemctl daemon-reload && sysctl -w vm.swappiness=60 vm.page-cluster=3` 清理后改用方案 B。

</details>

### 方案 B：传统磁盘 SWAP（1GB–4GB 常规 SSD / NVMe，以 2GB 为例）

```bash
install -m 600 /dev/null /swapfile \
  && (fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress) \
  && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
grep -qE '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
echo 'vm.swappiness = 10' > /etc/sysctl.d/99-zz-foxvps-memory.conf
sysctl -p /etc/sysctl.d/99-zz-foxvps-memory.conf && swapon --show && free -h
```

根分区是 Btrfs 时，用 `btrfs filesystem mkswapfile --size 2g /swapfile` 代替前两步，详见 [swap-and-zram.md](swap-and-zram.md)。

## 六、网络加速：原生 BBR + `fq`

Debian 13 已移除 `/etc/sysctl.conf`，参数统一写入 `/etc/sysctl.d/`：

```bash
printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' > /etc/sysctl.d/99-zz-foxvps-bbr.conf
sysctl -p /etc/sysctl.d/99-zz-foxvps-bbr.conf
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc && tc qdisc show
```

已启动的主网卡（如 `eth0` / `ens3`）仍停留在 `fq_codel` 时，当场切换（单队列 `root fq`；多队列 `mq` 改用 `root mq`）：

```bash
tc qdisc replace dev 你的网卡名 root fq
```

开启后单线程仍跑不满带宽，再看 [TCP 调优详解](tcp-tuning.md)。

## 七、按需安装 Docker

运行远程脚本前可以先用 `curl -o` 下载并用 `less` 看一遍：

```bash
# 海外 VPS（官方脚本）
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://get.docker.com | sh

# 大陆服务器（LinuxMirrors）
bash <(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 https://linuxmirrors.cn/docker.sh) --protocol https --close-firewall false

systemctl enable docker --now && docker compose version
```

Docker 映射端口（如 `-p 5432:5432`）走 `PREROUTING`/`FORWARD` 链，会绕过 UFW。不对外直连的数据库和面板一律写成 `-p 127.0.0.1:5432:5432`，用 `docker ps --format "table {{.Names}}\t{{.Ports}}"` 复查。

---

[← 返回首页](../README.md) · [TCP 调优详解 →](tcp-tuning.md)

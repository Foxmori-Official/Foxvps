# Foxvps — 2026 新手 VPS 入门配置与扫盲教程

适用系统：**Debian 12 / 13** · **Ubuntu 24.04 / 26.04 LTS**

这一页从上到下直接照着做就行。每一步都会先用大白话告诉你**「要不要做、这一步是干嘛的」**，再给**可直接复制的 2026 正确命令**——不依赖容易 404 的第三方脚本（比如老帖里的 `yuju520` 已经失效），也帮你提前避开 Debian 13 和 Ubuntu 24.04/26.04 的新坑。

> **开始前注意两件事：**
> 1. 以下命令默认以 `root` 身份运行（如果你登录的是普通用户，先输入 `sudo -i` 切换成 `root`）。
> 2. 凡涉及**防火墙和 SSH 改端口/关密码**的操作，**先不要关当前窗口**，另外开一个新终端连上测试成功，再关旧窗口！

---

## 总览清单：哪些必做、哪些选做？

| 步骤 | 内容 | 建议级别 | 预计耗时 | 一句话作用 |
| --- | --- | --- | --- | --- |
| [第一步](#第一步更新系统与安装基础工具) | 更新系统 + 基础工具 | 🔴 **必做** | 1–3 分钟 | 修补漏洞，装齐下载和防火墙工具 |
| [第二步](#第二步设置上海时区与检查对时) | 上海时区 + 检查对时 | 🔴 **必做** | 10 秒 | 日志时间正常，证书与验证不报错 |
| [第三步](#第三步开启-ufw-防火墙) | 开启 UFW 防火墙 | 🔴 **必做** | 30 秒 | 关掉多余端口，只留需要的门 |
| [第四步](#第四步限制系统日志大小) | 限制系统日志大小 | 🟠 **强烈推荐** | 15 秒 | 防止小硬盘放几个月悄悄爆盘 |
| [第五步](#第五步内存优化zram-与-swap-二选一) | ZRAM 或 SWAP 二选一 | 🟠 **小内存必做** | 30 秒 | 防止 512M–2G 小鸡爆内存闪退/卡死 |
| [第六步](#第六步开启-bbr-网络加速) | 开启内核原生 BBR | 🟠 **强烈推荐** | 15 秒 | 提升跨国连接速度，零风险 |
| [第七步](#第七步ssh-安全加固改端口与密钥登录) | SSH 改端口 / 密钥登录 | 🟠 **强烈推荐** | 2 分钟 | 大幅减少扫爆骚扰，根治密码爆破 |
| [第八步](#第八步安装-fail2ban-防爆破) | 安装 Fail2ban | 🟡 **推荐** | 1 分钟 | 自动拉黑连续猜错 SSH 密码的 IP |
| [第九步](#第九步安装-docker要用容器再装) | 安装 Docker + 防坑 | ⚪ **按需选做** | 1–2 分钟 | 要跑容器再装，顺手防爆盘和绕防火墙 |
| [第十步](#第十步新机验机与进阶工具) | 性能/回程/IP 体检 | ⚪ **按需选做** | 3–20 分钟 | 看清机器底细（新机退货前尤其有用） |

> 💡 刚拿到新 VPS 如果还在退款期，也可以先做[第十步](#第十步新机验机与进阶工具)跑一遍体检，确认硬件和线路没问题再慢慢配。

---

## 第一步：更新系统与安装基础工具

**建议级别：🔴 必做**

### 这一步是干嘛的？
新开的 VPS 系统镜像往往是几个月前打包的，先更新一遍补上安全漏洞，再装几个后面立刻会用到的基础小工具。

很多人问第一行命令里每个单词到底啥意思，直接拆开看：

| 命令 / 包名 | 大白话作用 | 为什么要装 |
| --- | --- | --- |
| `apt update` | 刷新“软件目录清单” | 只更新清单，不改系统；不先刷新，后面装软件可能找不到最新版 |
| `apt upgrade -y` | 把已装软件更新到新版并补安全漏洞 | `-y` 表示遇到询问自动点确认，不用一直敲回车 |
| `sudo` | 让普通用户临时借用管理员权限 | 部分 Debian 最小化系统默认没装 |
| `curl` / `wget` | 命令行里的下载工具 | 后面下载脚本、测试接口全靠它们 |
| `ca-certificates` | 系统的 HTTPS 安全证书库 | 没装的话，访问 `https://` 网址会报错打不开 |
| `ufw` | 简单好用的防火墙开关 | 第三步立刻要用来给服务器关门防扫描 |

### 如何做（二选一）

**方案 A：极简版（推荐新手，系统最干净）**
```bash
apt update && apt upgrade -y
apt install -y sudo curl wget ca-certificates ufw
```

**方案 B：实用全能版（日常折腾、建站常用）**
在极简版基础上，多装几个顺手的小工具（`nano`/`vim` 改文本、`htop` 看 CPU 内存、`tmux`/`screen` 防 SSH 断连、`git` 拉项目、`unzip`/`tar` 解压、`lsof` 查端口、`jq` 看 JSON）：
```bash
apt update && apt upgrade -y
apt install -y sudo curl wget ca-certificates ufw nano vim git htop tmux screen unzip tar lsof jq
```

> 小贴士：跑耗时长的大脚本前，敲一下 `screen -S test`（或者 `tmux`），就算电脑突然断网，服务器上的任务也不会中断。

---

## 第二步：设置上海时区与检查对时

**建议级别：🔴 必做**

### 这一步是干嘛的？
海外 VPS 默认多是 UTC 时间（比北京时间慢 8 小时），改成上海时间看日志更顺眼；顺便确认系统对时（NTP）是正常的——服务器时间如果差太多，HTTPS 证书、2FA 动态验证码和不少加密协议都会直接报错。

### 如何做
```bash
timedatectl set-timezone Asia/Shanghai
timedatectl
```
看到输出里有 `Time zone: Asia/Shanghai` 以及 `System clock synchronized: yes` 就妥了。

> **小避坑**：如果你以后用 `sudo` 时冒出 `sudo: unable to resolve host xxx: Name or service not known`，说明系统主机名没写进本地解析，不影响使用，顺手跑下面这行就能消掉：
> ```bash
> grep -q "$(hostname)" /etc/hosts || echo "127.0.0.1 $(hostname)" >> /etc/hosts
> ```

---

## 第三步：开启 UFW 防火墙

**建议级别：🔴 必做**

### 这一步是干嘛的？
相当于给 VPS 装个门禁：**默认拦住所有外来连接，只放行你允许的端口**，避免以后误装的服务直接裸露到公网上。

> ⚠️ **保命提醒**：开启前**必须先放行 SSH**，否则一敲 `ufw enable` 自己就被关门外了！

### 如何做
```bash
ufw default deny incoming
ufw default allow outgoing

ufw allow ssh       # 先放行默认 22 端口（如果你原本就用别的 SSH 端口，改成 你的端口/tcp）
ufw allow 80/tcp    # 建站/申请 HTTPS 证书常用（不建站也可以先不加）
ufw allow 443/tcp   # 建站/加密访问常用

ufw enable
ufw status
```
输入 `ufw enable` 后会问一句是否继续，输入 `y` 回车即可。

> 小贴士：阿里云、腾讯云、甲骨文、AWS 等商家网页后台还有一层「云防火墙 / 安全组」——如果新开端口连不上，别忘了两边都要放行。

---

## 第四步：限制系统日志大小

**建议级别：🟠 强烈推荐（10G/20G 小硬盘必做）**

### 这一步是干嘛的？
Debian/Ubuntu 的系统日志（`systemd-journald`）默认不怎么管上限，小硬盘 VPS 跑几个月，光日志就可能悄悄吃掉好几个 G 导致爆盘。这里限制为**总大小最多 500M，单个文件最多 50M**。

### 如何做
```bash
# 1. 立即清理超出 500M 的旧日志（提示 freed 0B 说明还不到 500M，正常）
journalctl --vacuum-size=500M

# 2. 用独立的 drop-in 文件设置上限（系统更新不冲突，想撤销删掉这一个文件就行）
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-foxvps.conf << 'EOF'
[Journal]
SystemMaxUse=500M
SystemMaxFileSize=50M
EOF

# 3. 重启日志服务生效，并查看当前占用
systemctl restart systemd-journald
journalctl --disk-usage
```

> 小贴士：在 **Debian 13** 上，`/tmp` 默认是挂在内存里的（`tmpfs`）。小内存机器别把大文件往 `/tmp` 塞，容易直接吃光内存。

---

## 第五步：内存优化——ZRAM 与 SWAP 二选一

**建议级别：🟠 512M–2G 小内存必做，4G 以上可选**

### 这一步是干嘛的？
内存不够用时，Linux 会直接杀掉占内存最大的程序（俗称 OOM），甚至让机器卡死失联。给它配一点缓冲空间能稳很多。

**怎么二选一？（选一个就行，不要乱叠在一起！）**
- **选方案 A（ZRAM）**：在**内存里实时压缩**，不写硬盘、速度快、保护小鸡 SSD 寿命 → 适合 **512M–1G 极小内存或硬盘慢的机器**。
- **选方案 B（传统 SWAP）**：在**硬盘上划一块文件**当临时内存，不占 CPU → 适合 **1G–4G 内存、硬盘充裕的机器**。

老教程里引用的 `yuju520` 一键 SWAP 脚本已经 404 失效了，其实根本不用第三方脚本——下面两条方案全是系统自带命令，永久可用。

#### 方案 A：ZRAM（使用系统官方 `systemd-zram-generator` + `zstd`）
```bash
apt install -y systemd-zram-generator

cat > /etc/systemd/zram-generator.conf << 'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
swap-priority = 100
fs-type = swap
EOF

# 纯 ZRAM 建议调高 swappiness，积极压缩冷内存腾出空间
cat > /etc/sysctl.d/99-zram.conf << 'EOF'
vm.swappiness = 100
vm.page-cluster = 0
EOF

systemctl daemon-reload
systemctl start /dev/zram0
sysctl --system
zramctl
```
*(若极精简云内核缺 `zram` 模块导致启动失败，删掉上面两个配置文件并改用方案 B 即可。)*

#### 方案 B：传统硬盘 SWAP（以创建 2GB 为例）
```bash
# 1. 创建 2G 空文件（fallocate 失败时自动回退到 dd）
fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress

# 2. 设权限、格式化并立即启用
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile

# 3. 开机自动挂载（不重复写入）
grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab

# 4. 磁盘 SWAP 建议调低 swappiness（真紧张再用硬盘，避免拖慢系统）
echo 'vm.swappiness = 10' > /etc/sysctl.d/99-swap.conf
sysctl --system

# 5. 验证结果
swapon --show && free -h
```

> 小贴士：用 `systemd-detect-virt` 看看你的虚拟化类型——如果是 `openvz` 或 `lxc` 容器机，通常没权限自建 ZRAM/SWAP。想弄懂 **ZRAM、SWAP 和 ZSWAP** 的完整区别，可以看拓展阅读：[docs/swap-and-zram.md](docs/swap-and-zram.md)。

---

## 第六步：开启 BBR 网络加速

**建议级别：🟠 强烈推荐**

### 这一步是干嘛的？
海外 VPS 离国内物理距离远、偶尔丢一两个包很正常。Linux 默认的算法（CUBIC）一看到丢包就猛刹车降速；换成 Google 开源的 **BBR**，它会自己判断路宽和延迟，稳着发包，跨国连接（下载、网页、SSH）通常明显更流畅。

新手常被 **BBR、BBRv3、TCP 调优** 绕晕，先看这 3 行就够了：

| 名称 | 一句话大白话 | 新手要不要折腾 |
| --- | --- | --- |
| **原生 BBR（BBRv1）** | Linux 系统自带，2 行配置，稳妥提速 | ✅ **必开，就是下面这两行** |
| **BBRv3** | 第三代升级版，但 **2026 年内核仍未内置**；网上“一键 BBRv3”其实是**替换整个内核** | ❌ **别碰（有变砖失联风险）** |
| **TCP 调优** | 包含 BBR + 队列 + 缓冲区 + 整形等整套参数；盲抄网上大参数反而容易撑爆小内存 | ⚪ **先用原生 BBR，真跑不满再考虑** |

### 如何做（2026 正确写法）
> ⚠️ **避坑**：**Debian 13 已经不再读取 `/etc/sysctl.conf`**，老教程往那里写重启后就失效了！正确位置是 `/etc/sysctl.d/`。

```bash
cat > /etc/sysctl.d/99-bbr.conf << 'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

sysctl --system

# 验证（返回 bbr 和 fq 即成功）
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
```

> 想彻底搞懂 BBR、BBRv3、BDP 缓冲区和 `Kylin010/tcpfit` 实测调优的区别，看拓展阅读：[docs/bbr-and-tcp.md](docs/bbr-and-tcp.md)。

---

## 第七步：SSH 安全加固——改端口与密钥登录

**建议级别：🟠 强烈推荐**

### 这一步是干嘛的？
新 VPS 刚上线几分钟就会被全球脚本扫描 22 端口尝试猜密码：
- **改端口**（比如改成 `55555`）：能挡掉 95% 的盲扫噪音，日志干净很多；
- **密钥登录 + 关密码**：才是**根治暴力破解**的终极方法（没有私钥文件，别人猜一辈子也进不来）。

> ⚠️ **两条红线，千万看清楚：**
> 1. **NAT VPS 不要改 SSH 端口！** 共享 IP 的 NAT 机依赖商家端口映射，改完直接连不上。
> 2. **改完后必须保持当前窗口不断开，新开一个窗口测通了，再关旧窗口！**

### A. 修改 SSH 端口（示例改成 `55555`，可自选 10000–65535）
```bash
NEW_PORT=55555

# 1. 先在防火墙里放行新端口！
ufw allow "${NEW_PORT}/tcp"

# 2. 用 drop-in 文件修改端口
cat > /etc/ssh/sshd_config.d/99-foxvps-port.conf << EOF
Port ${NEW_PORT}
EOF

# 3. 检查语法有没有写错
sshd -t

# 4. 重载并重启（自动兼容 Ubuntu 24.04/26.04 的 ssh.socket 与 Debian 的 ssh/sshd）
systemctl daemon-reload
if systemctl is-active --quiet ssh.socket; then
  systemctl restart ssh.socket
else
  systemctl restart ssh || systemctl restart sshd
fi

# 5. 确认新端口真的在监听了！
ss -tlnp | grep "${NEW_PORT}"
```
- **现在立刻新开一个终端窗口**，用 `ssh -p 55555 root@你的IP` 测试能否登录。
- **确认新窗口登录成功后**，再回到服务器关掉旧的 22 端口：`ufw delete allow ssh`。
- *为什么专门处理 `ssh.socket`？* 因为 Ubuntu 24.04 / 26.04 默认改用 `ssh.socket` 接管端口，按老教程只重启 `sshd` 端口根本不会变！如果验证时发现 `22` 还在监听，检查一下 `grep -rn '^Port' /etc/ssh/`，把旧的 `Port 22` 注释掉再重启一次。

### B. （强烈推荐）改用 Ed25519 密钥登录并关闭密码
1. 在**你自己的电脑**（Mac/Linux/Windows 终端）生成密钥并上传公钥（把端口和 IP 换成你的）：
   ```bash
   ssh-keygen -t ed25519
   ssh-copy-id -p 55555 root@你的VPS_IP
   ```
2. **新开一个终端窗口测试**：确保不用输服务器密码就能直接登进 VPS！
3. **测试通过后**，在 **VPS 上**关闭密码登录：
   ```bash
   cat > /etc/ssh/sshd_config.d/99-foxvps-auth.conf << 'EOF'
   PubkeyAuthentication yes
   PasswordAuthentication no
   EOF

   sshd -t && (systemctl reload ssh || systemctl reload sshd)

   # 核对最终生效值（必须看到 passwordauthentication no）
   sshd -T | grep -E '^(passwordauthentication|pubkeyauthentication) '
   ```
   *(如果看到还是 `yes`，通常是云镜像自带的 `/etc/ssh/sshd_config.d/50-cloud-init.conf` 排在前面覆盖了它，检查 `grep -rn PasswordAuthentication /etc/ssh/` 改掉即可。)*

---

## 第八步：安装 Fail2ban 防爆破

**建议级别：🟡 推荐**

### 这一步是干嘛的？
像个小门卫，盯着 SSH 登录失败记录：**10 分钟内猜错 3 次，自动把对方 IP 拉黑 24 小时**。

### 如何做（2026 兼容 Debian 12/13 & Ubuntu）
老教程常写死 `auth.log` 和旧版 `iptables`，在新系统上经常报错起不来。下面写法直接走 `systemd` 日志并联动 `ufw`：

```bash
apt install -y fail2ban

cat > /etc/fail2ban/jail.d/99-foxvps.local << 'EOF'
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
backend = systemd
banaction = ufw
banaction_allports = ufw

[sshd]
enabled = true
backend = systemd
port = ssh       # ⚠️ 如果第七步改了端口，把 ssh 改成你的真实端口号，如 55555
maxretry = 3
findtime = 10m
bantime = 24h
EOF

systemctl enable fail2ban --now
fail2ban-client status sshd
```
*(如果你没装 UFW，把上面两处 `ufw` 改成 `nftables` / `nftables[type=allports]` 即可。)*

---

## 第九步：安装 Docker（要用容器再装）

**建议级别：⚪ 按需选做**

### 这一步是干嘛的？
跑网站、自托管工具、面板等项目很方便；**不打算跑 Docker 完全不用装**，省内存省硬盘。

### 如何做（海外服务器官方源）
```bash
curl -fsSL https://get.docker.com | sh
systemctl enable docker --now
docker compose version
```
*(大陆服务器访问官方源较慢，可改用国内镜像安装源。)*

### 装完 Docker 必做的两个防坑设置
1. **限制容器日志大小（防爆盘）**：默认日志无上限，跑久了会写爆硬盘。新建 `/etc/docker/daemon.json`（若文件已存在注意合并内容，别覆盖）：
   ```json
   {
     "log-driver": "json-file",
     "log-opts": {
       "max-size": "20m",
       "max-file": "3"
     }
   }
   ```
   然后 `systemctl restart docker`。
2. **小心 Docker 绕过 UFW！**：就算你开了 UFW 防火墙，Docker 里写 `-p 5432:5432` 依然会**直接暴露到公网**！不想公网直接访问的数据库/后台面板，端口一律写成 **`-p 127.0.0.1:5432:5432`**（只对本机开放，再用反代或 SSH 隧道访问）。

---

## 第十步：新机验机与进阶工具

**建议级别：⚪ 按需选做**

### 这一步是干嘛的？
看看这台 VPS 的 CPU、硬盘、三网回程线路和 IP 干净程度到底怎么样。跑长测试前记得先 `screen -S test`，**公开截图分享前一定遮掉你的 IP 和主机名**。

这里仅列 2026 年仍在维护的常用官方入口：

```bash
# 1. 快速看硬件、磁盘读写与多地测速（Bench.sh，约 1–3 分钟）
bash <(curl -fsSL https://raw.githubusercontent.com/teddysun/across/master/bench.sh)

# 2. 综合节点质量体检（NodeQuality，约 15–20 分钟）
bash <(curl -fsSL https://run.NodeQuality.com)

# 3. 安装 NextTrace 查三网回程路由
bash <(curl -fsSL https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh)
# 例如测上海电信 / 北京联通 / 广州移动回程：
nexttrace 101.227.255.45
nexttrace 202.106.0.20
nexttrace 211.136.192.6
```

- **单栈 IPv6-Only 小鸡想补 IPv4 / 改善部分解锁**：可查阅仍在维护的 [fscarmen/warp（GitLab 官方库）](https://gitlab.com/fscarmen/warp)。
- **觉得跨国带宽还是跑不满（进阶）**：先用 [Kylin010/tcpfit](https://github.com/Kylin010/tcpfit) 的只读 `detect` 看看机器画像，确认有快照和控制台再考虑调优。

---

## 想多懂一点？拓展扫盲阅读（可选）

上面十步已经够把一台 VPS 稳稳当当地初始化好了。如果你还好奇背后的原理、或者想搞清楚网上各种一键脚本都在干什么，再点开下面 3 篇短文就行：

- [BBR、BBRv3 和 TCP 调优到底有什么区别？](docs/bbr-and-tcp.md)
- [SWAP、ZRAM、ZSWAP 到底有什么区别、怎么选？](docs/swap-and-zram.md)
- [市面上常见一键脚本黑盒对照表 & 2026 验机工具清单](docs/scripts-and-tools.md)

---

### 项目说明与致谢
- **当前阶段**：纯教程扫盲（不含 `.sh` 脚本）；定稿后下一阶段会整理成**零外部脚本依赖、带改前快照与回滚能力的自托管初始化脚本**。
- **参考来源**（核验：2026-12）：NodeSeek 社区经验贴、[Kylin010/tcpfit](https://github.com/Kylin010/tcpfit)、[VPSKnow VPS 工具页](https://vpsknow.com/vps-tools)，以及 Debian 13 / Ubuntu 24.04 & 26.04 官方文档。

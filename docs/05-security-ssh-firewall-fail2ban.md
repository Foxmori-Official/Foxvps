# 第五章：安全加固扫盲——SSH、防火墙（UFW/nftables）与 Fail2ban 如何协同

> 一台带公网 IP 的新 VPS 接上网后，通常 **5 分钟内** 就会开始被全球自动化僵尸网络扫描 22 端口尝试爆破。这章讲清三道防线各自防什么、为什么“只改个 SSH 端口”远远不够，以及 2026 年改端口和装 Fail2ban 最容易踩的坑。

---

## 1. 建立「纵深防御」观念

安全不是靠某一个神奇开关，而是三道门一层层配合：

1. **第一道门：防火墙（云安全组 + 本机 UFW/nftables）**——只让需要的端口有人敲门，其余端口全部静音。
2. **第二道门：SSH 认证（最关键！）**——就算有人敲到了 SSH 的门，没有你的私钥，他算到天荒地老也进不来。
3. **第三道门：动态封禁（Fail2ban / CrowdSec）**——看到谁在疯狂乱试密码或扫漏洞，直接把它的 IP 拉黑一段时间，省得它刷爆日志和浪费 CPU。

---

## 2. 防线一：SSH 安全（密钥登录 > 改端口）

### 为什么改端口不能替代密钥？
把默认的 `22` 改成比如 `55555`，确实能瞬间清静掉 95% 的盲扫脚本（日志干净很多）；但遇到有针对性的端口扫描器，高位端口几秒就被扫出来了。真正挡住暴力破解的，是 **Ed25519 密钥登录 + 关闭密码登录**。

- **密钥登录原理**：你本地电脑生成一对钥匙（私钥留自己电脑绝不外传，公钥放到服务器的 `~/.ssh/authorized_keys`）。登录时服务器只考一道数学题，只有持有私钥的人能答对，根本没有“猜密码”这一说。
- **操作铁律**：
  1. 先创建常规 sudo 用户并把公钥传好，**新开一个终端窗口测试密钥能正常登录**；
  2. **确认能登进去之后**，再关闭密码登录（`PasswordAuthentication no`）；
  3. 每次改完 SSH 配置，先跑 `sudo sshd -t` 检查语法，**绝不关闭当前已登录的 SSH 窗口**，直到新开窗口用新端口/新方式连接成功！

### 2026 必避大坑 ①：不要直接 `sed` 改 `/etc/ssh/sshd_config`
应该把自定义配置放进 **`/etc/ssh/sshd_config.d/99-local.conf`**。而且注意一个 SSH 规则：**同名参数“最先读到的生效”**——如果主文件或 cloud-init 留下的 `50-cloud-init.conf` 里已经写了 `PasswordAuthentication yes`，你在 `99-local.conf` 里写 `no` 可能被前面的覆盖！改完务必用 `sudo sshd -T` 看**最终生效值**。

### 2026 必避大坑 ②：Ubuntu 24.04 / 26.04 LTS 的 `ssh.socket` 陷阱
无数人照搬老教程改 SSH 端口，在 Ubuntu 24.04 / 26.04 上翻车：
- **发生了什么**：新版 Ubuntu 为了省内存，改用 systemd 的 **Socket Activation（套接字激活）**——平时 `sshd` 根本没在后台跑，而是由 **`ssh.socket`** 替它守着 22 端口，有人连接时才按需唤醒 `sshd`。
- **翻车现象**：你改完 `Port 55555`，跑了 `systemctl restart sshd`，再一查发现**服务器依然只监听 22 端口**！更惨的是，如果此时你把防火墙的 22 关了、只放行了 55555，当场失联。
- **正确动作**：改完 `Port` 后必须执行：
  ```bash
  sudo systemctl daemon-reload
  sudo systemctl restart ssh.socket
  ```
  （或者直接用 `/etc/systemd/system/ssh.socket.d/port.conf` 覆写 `ListenStream=`），并且立刻用 **`sudo ss -tlnp | grep -E 'ssh|systemd'`** 亲眼确认新端口真的在监听。

### ⚠️ NAT VPS 警示
如果你买的是**共享 IPv4 的 NAT 小鸡**，外网连接靠商家后台分配的端口映射，**千万不要乱改容器/系统里的 SSH 端口**，否则映射直接失效。

### 2026 小贴士：OpenSSH 10.2 与后量子密钥交换
Ubuntu 26.04 LTS 默认带 **OpenSSH 10.2**，开箱启用了后量子混合密钥交换算法（`mlkem768x25519-sha256`）。如果你本地电脑或某些老 SSH 客户端太旧，首次连接可能会提示算法警告，把本地 SSH 客户端更新到较新版即可。

---

## 3. 防线二：防火墙（UFW、iptables、nftables 是啥关系？）

初学者很容易被这三个词绕晕：
- **`iptables`**（上一代）和 **`nftables`**（新一代，Debian 12/13 与现代 Ubuntu 默认）：真正待在 Linux 内核里干活、按规则拦截数据包的**防火墙引擎**。
- **`UFW`（Uncomplicated Firewall）**：套在引擎外面的**人类友好型命令行外壳**——你敲一句 `ufw allow 443/tcp`，它替你翻译成一堆底层规则。

### 两件新手最容易忘的事
1. **云厂商控制台还有一层「安全组 / 云防火墙」**：像甲骨文云、AWS、阿里云、腾讯云、部分大厂 VPS，你在系统里放行了端口还不够，云后台安全组没开一样连不上。
2. **开 UFW 前必须先放行 SSH！**：一旦先敲 `ufw enable` 而没放行当前 SSH 端口（包括你改后的自定义端口），规则立刻生效、连接当场断开。正确顺序永远是：**先 `allow` 真实 SSH 端口 → 再 `allow 80/443` → 最后 `ufw enable`**。

> 如果这台 VPS 上装了 **Docker**，千万注意：UFW **默认拦不住 Docker 暴露出来的端口！** 原因和解法见[第六章](06-docker-and-network-addons.md)。

---

## 4. 防线三：动态封禁——Fail2ban 到底做了什么？

### 一键装 Fail2ban 脚本背后做的 3 件事
1. 安装 `fail2ban` 软件包；
2. 写规则文件（`/etc/fail2ban/jail.local` 或 `/etc/fail2ban/jail.d/*.conf`）：设定“比如 24 小时内（`findtime`）试错 3 次（`maxretry`），就把这个 IP 拉黑 24 小时（`bantime`）”；
3. 启动服务，周期性读登录失败日志，一命中阈值就调用防火墙加黑名单。

### 2026 年 Debian 12/13 上最常见的 3 个 Fail2ban 翻车点
1. **写死 `logpath = /var/log/auth.log`**：新 Debian 默认不装 `rsyslog`，根本没有这个文件，Fail2ban 直接启动失败报错 `Have not found any log file for sshd jail`。
2. **写死 `action = iptables[...]`**：系统默认防火墙早已转到 `nftables`（或装了 `ufw`），应该匹配使用 `nftables` 或 `ufw`。
3. **写死 `port = ssh` 但 SSH 改了端口**：你把 SSH 挪到了 `55555`，Fail2ban 却还在封 `22` 端口，等于**演了一出寂寞**。

**2026 现代精简配置示例**（写入 `/etc/fail2ban/jail.d/sshd-local.conf`，端口务必替换为你真实的 SSH 端口）：

```ini
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
backend = systemd
banaction = nftables
banaction_allports = nftables[type=allports]

[sshd]
enabled = true
backend = systemd
port = ssh       # 若改了端口请填写实际数字，如 55555
maxretry = 3
findtime = 10m
bantime = 24h
```

### 进阶对比：Fail2ban vs CrowdSec 怎么选？

| 对比维度 | Fail2ban | CrowdSec |
| --- | --- | --- |
| **实现与资源占用** | 轻量 Python，几~十几 MB 内存 | Go 引擎 + 防火墙 Bouncer，约 100MB 内存 |
| **情报来源** | 纯本地（得先挨打才能学乖） | **全球社区威胁情报**（提前封掉刚扫过别人的恶毒 IP） |
| **适合场景** | 极简小鸡、主要只暴露 SSH 的个人机 | 跑公网网站 / 反代（Nginx/Caddy/Traefik）/ 多容器服务器 |

---

## 5. 只读自查命令

```bash
# 1. 看 SSH 最终生效配置（不是看注释掉的文本）
sudo sshd -T | grep -E '^(port|permitrootlogin|passwordauthentication|pubkeyauthentication) '

# 2. 看真实监听端口（核对端口改动是否真的生效）
sudo ss -tlnp | grep -E 'ssh|systemd'

# 3. 看 UFW 防火墙规则
sudo ufw status verbose

# 4. 看 Fail2ban 的 sshd 监牢是否在工作、封了几个 IP
sudo fail2ban-client status sshd 2>/dev/null || echo "Fail2ban 未运行或未启用 sshd jail"
```

---

[← 上一章：网络加速终极扫盲——BBR、BBRv3 与 TCP 调优](04-bbr-bbrv3-tcp-tuning.md) · [返回首页](../README.md) · [下一章：Docker 与 WARP 避坑指南 →](06-docker-and-network-addons.md)

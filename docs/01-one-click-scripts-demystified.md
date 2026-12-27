# 第一章：先别急着敲命令——一键脚本黑盒解剖与 2026 系统变化

> 很多人第一次买 VPS，学会的第一条命令不是 `ls`，而是 `bash <(curl -fsSL ...)`。这章先帮你踩下刹车，看清一键脚本背后到底在发生什么，以及为什么 2022–2024 年的老教程在 **2026 年**会频繁翻车。

---

## 1. 盲敲 `bash <(curl ...)` 的 4 个真实风险

`bash <(curl -fsSL 某个网址)` 的本质非常简单：**从网上下载一段你完全没看过内容的脚本，立刻交给你的最高权限（root）去执行。**

即使发帖人是好意，长期来看也有四个逃不掉的风险：

1. **脚本源会失效（404）**：个人开发者随时可能删库、改名、弃坑。比如许多经典 VPS 初始化帖里引用的 `yuju520/Script`（一键 SWAP 脚本），目前已经返回 **404**；老牌工具箱 `BlueSkyXN/SKY-BOX` 也自 2023-12 起长期不再维护。
2. **短域名与内容漂移（供应链风险）**：同一条短链接今天指向 A 版本，半年后可能被重定向到完全不同的内容。哪怕是正规开源项目，`main` 分支也会不断变化，你不看源码就永远不知道这次运行和上次有什么区别。
3. **没有快照与回滚，改乱难收场**：很多脚本直接往 `/etc/sysctl.conf`、`/etc/ssh/sshd_config`、`/etc/fstab` 里用 `sed` 或 `>>` 硬塞内容，既不备份原值，也没有卸载逻辑。重装系统成了唯一出路。
4. **把“体检”和“动手术”混为一谈**：新手常以为“调优脚本”和“跑分脚本”一样点一下看看结果就行，结果一回车就把内核参数、排队规则（qdisc）、防火墙甚至 Linux 内核全换掉了。

---

## 2. 给市面上所有 VPS 脚本分个类（三层模型）

遇到任何脚本或教程，先问自己一句：**它到底属于下面哪一层？**

| 层级 | 代表类型 | 到底干了什么 | 依赖外部服务器吗 | 正确态度 |
| --- | --- | --- | --- | --- |
| **第一层：只读体检类** | YABS、Bench.sh、NextTrace、TcpQuality、XY IP 检测、流媒体解锁 | 读取硬件信息、发测速包、查三网路由、查外部 IP/风控库 | **强依赖**（需要外部测速节点与数据库） | 优先选活跃官方上游；注意高流量/写盘负载与**隐私脱敏 / 关闭报告上传** |
| **第二层：本机基础配置类** | 换时区、装基础包、`journald` 限容、加 SWAP、开 ZRAM、开启内核原生 BBR、配 UFW/SSH/Fail2ban | 全是调用 Linux 系统自带工具改几份配置文件 | **完全不依赖** | **最没必要跑第三方黑盒脚本！** 搞懂原理后几条透明命令就能搞定，不怕外链失效 |
| **第三层：深度系统改造类** | 换 BBRv3 第三方内核、`tcpfit` 动态整形调优、可视化运维面板、代理全家桶、全局 WARP | 改内核、改流量整形、改路由表、常驻后台服务或开公网端口 | 部分依赖 | **高副作用**。必须先打快照、确认 VNC 控制台可用、理解改了哪几个文件与回滚方法 |

记住这个分界线：**凡是第二层“纯本机配置”，永远优先透明可控的方式；只有第一层这种必须连外部检测节点的事，才值得依赖活跃维护的官方工具。**

---

## 3. 2026 年操作系统底层的 6 个关键变化

如果你拿着两三年前收藏的初始化帖，在 **Debian 13 (Trixie)** 或 **Ubuntu 24.04 / 26.04 LTS** 上照抄，下面这 6 处底层变化会直接让老教程“报错”或者“表面成功、重启失效”：

### 变化 ①：Debian 13 已移除 `/etc/sysctl.conf`
- **老教程写法**：`echo "net.ipv4.tcp_congestion_control=bbr" >> /etc/sysctl.conf && sysctl -p`
- **2026 现实**：Debian 13 的 `procps` 包不再提供 `/etc/sysctl.conf`，`systemd-sysctl` 开机时**不再读取这个文件**。你往里写参数，重启后会被**静默忽略**。
- **正确姿势**：把自定义内核参数写进 `/etc/sysctl.d/99-自定义名字.conf`，用 `sysctl --system` 加载。

### 变化 ②：Ubuntu 24.04 / 26.04 LTS 默认使用 `ssh.socket` 监听端口
- **老教程写法**：`sed -i 's/#Port 22/Port 55555/' /etc/ssh/sshd_config && systemctl restart sshd`
- **2026 现实**：Ubuntu 24.04 及以上版本默认用 systemd 套接字激活（`ssh.socket`）接管 22 端口。只改配置文件并重启 `ssh/sshd` 服务，**监听端口根本不会变**，甚至可能把防火墙放行和新端口搞岔。
- **正确姿势**：配置写入 `/etc/ssh/sshd_config.d/99-local.conf`，然后执行 `systemctl daemon-reload && systemctl restart ssh.socket`（详见[第五章](05-security-ssh-firewall-fail2ban.md)）。

### 变化 ③：Debian 12/13 默认没有 `/var/log/auth.log`，且默认用 `nftables`
- **老教程写法**：在 Fail2ban 里同时写死 `logpath = /var/log/auth.log` 和 `action = iptables[...]`。
- **2026 现实**：现代 Debian 默认不再安装 `rsyslog`，SSH 日志直接进 `systemd-journald`，磁盘上根本没有 `auth.log`，Fail2ban 会直接报错起不来。防火墙底层也已转向 `nftables`。
- **正确姿势**：明确设置 `backend = systemd` 和 `banaction = nftables`（或 `ufw`）。

### 变化 ④：Debian 13 默认将 `/tmp` 挂载为 `tmpfs`（内存盘）
- **老教程认知**：`/tmp` 用的是硬盘空间，临时大文件放心往里丢。
- **2026 现实**：Debian 13 默认把 `/tmp` 放进内存（`tmpfs`）。在 512MB–1GB 小内存 VPS 上往 `/tmp` 下载大镜像、解压或编译程序，会直接吃光内存触发 OOM 杀进程。

### 变化 ⑤：主配置文件越来越强调 `.d/` drop-in 目录
- **老教程写法**：直接用 `sed` 改 `/etc/systemd/journald.conf`、`/etc/ssh/sshd_config`、`/etc/sysctl.conf`。
- **2026 现实**：系统大版本更新或安全升级时，修改过的主配置文件容易弹出冲突提示或被覆盖；现代 Linux 生态（Debian 13 甚至把 APT 源也迁到了 `deb822` 的 `.sources` 格式）统一推崇在对应的 `*.d/` 目录里放独立小文件。

### 变化 ⑥：2026 新内核与工具链细节
- **Debian 13 (Trixie)**：搭载 **Linux 6.12 LTS**，默认进程调度器已从 CFS 切换为 **EEVDF**。
- **Ubuntu 26.04 LTS**：搭载 **Linux 7.0**，彻底移除遗留的 **cgroup v1**（极老版本的 Docker 会不兼容），引入 Rust 重写的 **`sudo-rs`**，且自带 **OpenSSH 10.2**（默认启用后量子混合密钥交换 `mlkem768x25519-sha256`——如果你本机电脑的 SSH 客户端太老，连接时可能会看到算法协商提示，升级本地客户端即可）。

---

## 4. 动手前的「只读体检摸底命令包」

在改任何东西之前，先复制下面这段**100% 只读、零副作用**的命令，看看你手上这台 VPS 到底是什么底细：

```bash
echo "=== 1. 系统版本与内核 ==="
grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
uname -r

echo "=== 2. 虚拟化类型（kvm / openvz / lxc）==="
systemd-detect-virt

echo "=== 3. 内存与现有 Swap ==="
free -h
swapon --show || true

echo "=== 4. 硬盘与 /tmp 挂载方式 ==="
df -hT / /tmp

echo "=== 5. 当前监听端口（谁在对外开门）==="
ss -tlnp

echo "=== 6. 当前拥塞控制与队列规则 ==="
sysctl net.ipv4.tcp_available_congestion_control net.ipv4.tcp_congestion_control net.core.default_qdisc
```

重点记住你看到的两个关键信息：
- **`systemd-detect-virt` 如果是 `openvz` 或 `lxc`**：说明你拿的是共享宿主内核的容器机——**无法自建传统 Swap、无法换内核（也就装不了 BBRv3），`tc` 流量整形也常常受限**。
- **`df -hT /tmp` 如果是 `tmpfs`**：说明临时目录直接占内存，小内存机切忌把大文件塞进 `/tmp`。

---

[← 返回首页](../README.md) · [下一章：系统基础、时区、软件包与日志瘦身 →](02-system-and-logs.md)

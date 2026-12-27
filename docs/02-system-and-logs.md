# 第二章：系统基础、时区、软件包与日志瘦身——打好地基不爆盘

> 很多一键初始化脚本的“第一大步”看起来很高大上，其实拆开就是更新软件包、装几个命令行工具、改个时区、再给系统日志设个上限。这章带你逐条看懂它们为什么存在。

---

## 1. `apt update` 和 `apt upgrade` 到底干了什么？

在 Debian / Ubuntu 上，新机开出来的镜像往往是几个月前打包的，里面可能带着已知安全漏洞。

- **`apt update`**：**只刷新“软件目录清单”**，不安装也不升级任何程序（就像去餐厅先拿最新菜单，还没点菜）。
- **`apt upgrade -y`**：对照最新清单，把已安装的软件包升级到当前大版本内的新版和安全补丁（一般不随意卸载依赖；涉及底层核心变更时才会用到 `full-upgrade`）。

### 极简包 vs 全能包：装的东西分别是干啥的？

很多教程会给你“方案 A 极简”和“方案 B 全能”，其实就是按需求装常用工具：

| 软件包 | 大白话作用 | 什么时候需要 |
| --- | --- | --- |
| `sudo` | 让普通用户临时借用管理员权限执行命令 | Debian 最小化镜像有时默认没装 |
| `curl` / `wget` | 命令行下载工具、测 HTTP 响应 | 几乎必装 |
| `ca-certificates` | HTTPS 根证书库（没有它连正常网站都会报 SSL 错） | 必装 |
| `ufw` | 简单易用的防火墙管理工具（详见[第五章](05-security-ssh-firewall-fail2ban.md)） | 推荐 |
| `nano` / `vim` | 终端里的文本编辑器（新手用 `nano` 最直观） | 常用 |
| `htop` | 彩色实时监控 CPU/内存/进程的仪表盘 | 排查卡顿神工具 |
| `tmux` / `screen` | **防断连虚拟终端**——SSH 断了后台跑着的命令不会死 | 跑长耗时任务（如 YABS、编译）必装 |
| `lsof` | 查看某个端口或文件被哪个进程占着 | 排障常用 |
| `jq` | 在命令行里漂亮地格式化和提取 JSON | 运维/调试常用 |
| `git` | 拉取开源仓库、管理配置版本 | 常用 |
| `unzip` / `tar` | 解压缩文件 | 常用 |

> 没必要为了“看起来齐全”把 `python3-pip`、`python3-venv` 等全都装上——用到哪个装哪个，系统更干净。

---

## 2. 时区（`Asia/Shanghai`）与 NTP 时间同步

很多新手以为改时区只是为了“看日志不用心算加 8 小时”，其实还有更关键的一层：**时间同步（NTP）**。

- **改时区（`timedatectl set-timezone Asia/Shanghai`）**：只影响**显示方式**（把 UTC 换算成东八区展示给你看），不改变底层时间戳。
- **NTP 同步（`systemd-timesyncd` 或 `chrony`）**：校准机器的**真实世界时间**。一旦服务器时间飘了超过几十秒到几分钟：
  - HTTPS / TLS 证书校验可能直接失败；
  - 双重验证（TOTP / 2FA）动态口令会全部报错；
  - 某些对时间窗敏感的加密通信协议（如部分代理协议）会直接断连。

```bash
# 只读查看当前时区与 NTP 同步状态
timedatectl status
```

正常情况下应该看到 `System clock synchronized: yes` 和 `NTP service: active`。

---

## 3. 常见小报错揭秘：`sudo: unable to resolve host`

很多一键脚本会默默往 `/etc/hosts` 追加一行，就是为了消除这个看起来吓人、其实无害的提示：

```text
sudo: unable to resolve host my-vps: Name or service not known
```

**原因很简单**：`sudo` 在记录审计日志时会试着解析本机的主机名（`hostname`）。一些云厂商的模板只改了 `/etc/hostname`，却忘了在 `/etc/hosts` 里把主机名指回 `127.0.0.1`。

```bash
# 只读检查：看看主机名是不是已经写进 /etc/hosts 了
hostname
cat /etc/hosts
```

如果 `/etc/hosts` 里确实没有你的主机名，手动补上一行 `127.0.0.1 你的主机名`（或者用 `127.0.1.1`，Debian 习惯写法）提示就消失了。

---

## 4. 为什么 10G/20G 小硬盘 VPS 放几个月会莫名爆盘？

排查小硬盘 VPS 爆盘，头号元凶往往不是你的网站数据，而是**没人管住的系统日志**。

Linux 系统里有两套常见的日志机制：
1. **`systemd-journald`（二进制日志）**：systemd 生态的标准日志中心，记录内核、SSH、各种服务的输出。默认配置下，如果没设上限，它最多可以吃掉磁盘空间的 10% 或高达 4GB——对 10GB–15GB 硬盘的便宜小鸡非常肉疼。
2. **`logrotate`（文本日志轮转）**：专门管 Nginx、旧版 `syslog`、各类应用自己写的 `.log` 文本文件，按天或按大小切分、压缩并删除老日志。

### 一键日志瘦身脚本背后做了什么？
其实就是两件事：
1. 立即清理旧日志：`journalctl --vacuum-size=500M`（如果提示 `freed 0B`，说明本来就不满 500M，很正常）。
2. 写死上限：限制总大小（`SystemMaxUse=500M`）和单文件大小（`SystemMaxFileSize=50M`），然后重启 `systemd-journald`。

### 2026 正确写法 vs 老教程坑点
- ❌ **老教程写法**：用 `sed -i` 直接修改主文件 `/etc/systemd/journald.conf`（系统升级时容易冲突提示或被覆盖）。
- ✅ **2026 推荐写法（Drop-in）**：新建独立文件 `/etc/systemd/journald.conf.d/99-local.conf`，这样清晰、可逆、升级零冲突：

```ini
[Journal]
SystemMaxUse=500M
SystemMaxFileSize=50M
```

写完后执行 `sudo systemctl restart systemd-journald` 生效。

```bash
# 只读查看当前 journald 占了多少硬盘
journalctl --disk-usage
```

> **顺手提醒另一个小盘/小内存杀手**：在 **Debian 13** 上，`/tmp` 默认是 `tmpfs`（占的是内存而非硬盘）；而在某些容器或旧系统上，`/var/lib/docker`（镜像和容器日志）才是最大吞盘怪兽，详见[第六章](06-docker-and-network-addons.md)。

---

## 5. 自动安全更新（`unattended-upgrades`）：该不该开？

很多 2026 年的加固指南都会推荐装 `unattended-upgrades`。它的原理是：**定期自动拉取并安装操作系统官方的安全补丁**，不用你天天登录敲 `apt upgrade`。

- **它做什么**：默认只自动装**安全更新仓库**里的修复补丁，不会乱升跨大版本软件。
- **适合谁**：跑基础服务、懒得每周手动巡检的小鸡、个人长期在线服务器。
- **注意点**：
  - 极少情况下，自动更新某个基础库或服务会导致对应进程重启（比如 SSH 或 Nginx 短暂重连）；
  - 涉及**内核安全补丁**时，它会自动装好新内核，但**不会默认自动重启**（除非你主动配置自动重启），仍需要你挑维护时间手动重启一次才能真正切到新内核；
  - 跑高可用核心业务的企业机器通常不用它，而是走灰度发布与变更窗口。

```bash
# 只读查看是否已经启用自动更新
systemctl status unattended-upgrades 2>/dev/null || echo "未安装"
```

---

[← 上一章：一键脚本黑盒解剖与 2026 系统变化](01-one-click-scripts-demystified.md) · [返回首页](../README.md) · [下一章：SWAP、ZRAM、ZSWAP 到底有什么区别 →](03-memory-swap-zram-zswap.md)

# 第六章：Docker 与 WARP 避坑指南——最容易被一键脚本忽略的隐患

> 很多一键脚本装完 Docker、配完 UFW 防火墙，终端里一路绿色 `OK`，你以为万事大吉。实际上，Docker 绕过 UFW 暴露数据库/管理面板，是个人 VPS 上**排名第一的安全事故高发点**。这章帮你把 Docker 和 Cloudflare WARP 的隐藏副作用一次性说清。

---

## 1. Docker 官方安装脚本（`get.docker.com`）到底做了什么？

它并不神秘，拆开就是标准 4 步：
1. 识别你的系统发行版与版本；
2. 写入 Docker 官方软件源与 GPG 签名密钥（防止包被篡改）；
3. 安装 `docker-ce`（引擎）、`containerd.io`（容器运行时）、`docker-compose-plugin`（Compose 插件）；
4. 启动并设置 Docker 开机自启。

> 小提示：大陆服务器访问官方源较慢，通常会改用镜像安装源（如国内云镜像站）；海外 VPS 直接用官方源即可。另外 **Ubuntu 26.04 LTS** 已彻底移除 cgroup v1，切勿在上面装极老版本的 Docker（< 20.10）。

---

## 2. 超级大坑：为什么开了 UFW，Docker 容器还是全网裸奔？

### 原因：数据包根本没走 UFW 守着的那扇门！

```text
外网请求访问 VPS 本机服务（比如 SSH 22）:
  网卡进入 ──► INPUT 链（UFW 规则守在这里 ✅）──► 本机进程

外网请求访问 Docker 映射端口（-p 5432:5432）:
  网卡进入 ──► PREROUTING (Docker 做 DNAT 改目标地址) ──► FORWARD 链（直接绕过 UFW ❌）──► 容器
```

也就是说：就算你的 `ufw status` 漂漂亮亮地写着 **“默认拒绝所有入站，只放行 22/80/443”**，只要你在 Docker 里写了 `-p 5432:5432`（等价于 `-p 0.0.0.0:5432:5432`），**全世界的扫描器都能直接连上你的数据库、Redis 或未授权后台面板！**

### 3 种解法（按最推荐到进阶排序）

1. **最简单、最安全：非公网服务一律绑死 `127.0.0.1`**
   - 不要写 `ports: - "5432:5432"`，改为：
     ```yaml
     ports:
       - "127.0.0.1:5432:5432"
     ```
   - 这样端口只在服务器**本机回环**上可见，公网彻底打不通。需要对外提供网页时交给宿主机反代（Nginx / Caddy），自己偶尔管理数据库/后台时用 **SSH 端口转发隧道** 连。
2. **必须公网按来源 IP 限制时：写进 `DOCKER-USER` 链**
   - Docker 专门预留了 `DOCKER-USER` 钩子，它在 Docker 自己放行规则之前执行。你可以在这里只放行可信 IP、丢弃其余外网请求（需要配合 `iptables-persistent` 或对应防火墙规则持久化）。
3. **重度 UFW 用户：使用 `ufw-docker`**
   - 通过社区工具 `chaifeng/ufw-docker` 把 Docker 转发流量的规则纳入 UFW 语法统一管控。

### 怎么验证自己到底有没有漏端口？
- **别只看 `ufw status`！** 它不会告诉你 Docker 偷偷开了什么门。
- 本机先看 `docker ps --format "table {{.Names}}\t{{.Ports}}"`，凡是看到 `0.0.0.0:xxx->` 或 `[::]:xxx->` 的，默认都对公网开放！
- 最靠谱的验真方式：拿另一台电脑（或本地终端）用 `nmap -Pn -p 端口号 你的VPS公网IP` 扫一下；如果显示 `open`，说明它确实暴露在公网上。

---

## 3. 容易被忘的硬盘炸弹：Docker 容器日志默认无上限

Docker 默认使用 `json-file` 日志驱动，且**不限制单容器日志文件大小**。一个报错频繁或者访问量大的容器，几个月就能写出一份几十 GB 的 `.log` 文件直接把小鸡塞爆。

标准做法是在 `/etc/docker/daemon.json` 里加上日志轮转上限（改前若文件已存在注意合并 JSON，不要覆盖已有字段）：

```json
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "20m",
    "max-file": "3"
  }
}
```

意思是：**每个容器单个日志最多 20MB，最多保留 3 份轮转**（单容器上限 60MB）。修改后重启 Docker（注意会对已有新创建容器生效；已建容器需重建）。

---

## 4. Cloudflare WARP 扫盲：它到底是什么、不是什么？

### 它到底是什么？
WARP 是 Cloudflare 提供的基于 **WireGuard** 协议的加密隧道服务。装在 VPS 上后，本质是**多出一张虚拟网卡或一个本地 SOCKS5 出口**，让你的 VPS 往外发请求时先经过 Cloudflare 的网络再出去，目标网站看到的是 Cloudflare 的 IP 而不是你 VPS 原本的 IP。

### 常见用途 vs 真实副作用

| 适合用 WARP 的场景 | 常见误解与真实副作用 |
| --- | --- |
| **IPv6-Only 小鸡**访问仅支持 IPv4 的网站/GitHub | **不是“原生住宅 IP 万能药”**：Cloudflare 共享出口 IP 人用得多，部分风控严的网站依然会弹验证或限制 |
| 某些严重“送中”或被封锁机房 IP 的分流兜底 | **多绕一跳增加延迟**：走 WARP 往往会让路由绕行最近的 Cloudflare 节点 |
| 仅对特定域名分流（配合本地 SOCKS5 模式） | **全局接管风险高**：脚本若直接接管默认路由/DNS，配置不当会断掉你当前的 SSH 或拖慢整机直连入站 |

### 上游维护现状提醒
社区最知名的 `fscarmen` WARP 脚本主仓库早已从 GitHub 迁至 **[GitLab (`gitlab.com/fscarmen/warp`)](https://gitlab.com/fscarmen/warp)**。如确有使用需求，务必核对官方源，并优先考虑 **SOCKS5 / 仅补充缺失协议栈（IPv6-Only 加 IPv4）** 的克制模式，避免在主力生产机上无脑开全局双栈接管。

---

## 5. 只读自查命令

```bash
# 1. 一眼看清哪些容器把端口映射到了 0.0.0.0（公网）
docker ps --format "table {{.Names}}\t{{.Ports}}"

# 2. 查看 Docker 占用多少磁盘（镜像/容器/数据卷/构建缓存）
docker system df

# 3. 查看 daemon.json 是否配置了日志上限
cat /etc/docker/daemon.json 2>/dev/null || echo "尚未配置 /etc/docker/daemon.json"

# 4. 检查宿主机有没有 WARP 虚拟网卡或进程
ip link show | grep -iE 'warp|wgcf' || echo "未发现 warp/wgcf 网卡"
```

---

[← 上一章：安全加固扫盲——SSH、防火墙与 Fail2ban](05-security-ssh-firewall-fail2ban.md) · [返回首页](../README.md) · [下一章：新机体检与工具透明指南 →](07-benchmark-and-verification.md)

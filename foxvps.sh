#!/usr/bin/env bash
# Foxvps v2.2.0 — 2027 Linux VPS 自动检测与一键配置脚本
# 适用系统：Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS
# 仓库地址：https://github.com/Foxmori-Official/Foxvps
#
# 本机配置只调用系统自带工具，不依赖第三方脚本源。
# 配置文件均写入 *.d/ 目录，首次改动前自动保存基线快照，支持 rollback 回滚。

set -uo pipefail
umask 022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

VERSION="2.2.0"
REPO_RAW_URL="https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh"
INSTALL_BIN="/usr/local/bin/foxvps"

STATE_DIR="/var/lib/foxvps"
BACKUP_DIR="${STATE_DIR}/backups"
SNAPSHOT="${STATE_DIR}/baseline.snapshot"
LOCK_FILE="/var/lock/foxvps.lock"
LOCK_HELD=0

# 托管配置文件路径（99-zz- 确保字典序晚于 Debian 12 的 99-sysctl.conf；00- 确保早于 50-cloud-init.conf）
SYSCTL_BBR="/etc/sysctl.d/99-zz-foxvps-bbr.conf"
SYSCTL_TCP="/etc/sysctl.d/99-zz-foxvps-tcp.conf"
SYSCTL_MEM="/etc/sysctl.d/99-zz-foxvps-memory.conf"
ZRAM_CONF="/etc/systemd/zram-generator.conf"
ZRAM_BACKUP="${BACKUP_DIR}/zram-generator.conf.orig"
JOURNAL_CONF="/etc/systemd/journald.conf.d/99-foxvps.conf"
SSH_PORT_CONF="/etc/ssh/sshd_config.d/00-foxvps-port.conf"
SSH_AUTH_CONF="/etc/ssh/sshd_config.d/00-foxvps-auth.conf"
F2B_CONF="/etc/fail2ban/jail.d/99-foxvps.local"
SWAPFILE="/swapfile"
SWAP_OWNED="${STATE_DIR}/swapfile.owned"
ZRAM_OWNED="${STATE_DIR}/zram.owned"
UFW_OWNED="${STATE_DIR}/ufw.owned"
JOURNAL_BACKUP="${BACKUP_DIR}/99-foxvps.journal.orig"
JOURNAL_OWNED="${STATE_DIR}/journal.owned"
F2B_BACKUP="${BACKUP_DIR}/99-foxvps.f2b.orig"
F2B_OWNED="${STATE_DIR}/fail2ban.owned"
APT_BACKUP_DIR="${BACKUP_DIR}/apt-orig"
APT_OWNED="${STATE_DIR}/apt.owned"

SNAPSHOT_SYSCTL_KEYS=(
  net.ipv4.tcp_congestion_control
  net.core.default_qdisc
  vm.swappiness
  vm.page-cluster
  net.core.rmem_max
  net.core.wmem_max
  net.core.rmem_default
  net.core.wmem_default
  net.ipv4.tcp_rmem
  net.ipv4.tcp_wmem
  net.ipv4.tcp_mem
  net.ipv4.tcp_window_scaling
  net.ipv4.tcp_moderate_rcvbuf
  net.ipv4.tcp_adv_win_scale
  net.core.netdev_max_backlog
  net.core.somaxconn
  net.ipv4.tcp_max_syn_backlog
  net.ipv4.tcp_slow_start_after_idle
  net.ipv4.tcp_no_metrics_save
  net.ipv4.tcp_mtu_probing
  net.ipv4.tcp_sack
  net.ipv4.tcp_dsack
  net.ipv4.tcp_timestamps
  net.ipv4.tcp_syncookies
  net.ipv4.tcp_tw_reuse
  net.ipv4.tcp_fin_timeout
  net.ipv4.tcp_keepalive_time
)

# ── 输出辅助 ────────────────────────────────────────────────────────────────
if [ -t 1 ]; then
  _c_cyan=$'\033[0;36m'
  _c_green=$'\033[0;32m'
  _c_yellow=$'\033[0;33m'
  _c_red=$'\033[0;31m'
  _c_bold=$'\033[1m'
  _c_reset=$'\033[0m'
else
  _c_cyan='' _c_green='' _c_yellow='' _c_red='' _c_bold='' _c_reset=''
fi

info() { printf '%s[信息]%s %s\n' "$_c_cyan" "$_c_reset" "$*"; }
ok()   { printf '%s[完成]%s %s\n' "$_c_green" "$_c_reset" "$*"; }
warn() { printf '%s[注意]%s %s\n' "$_c_yellow" "$_c_reset" "$*" >&2; }
die()  { printf '%s[错误]%s %s\n' "$_c_red" "$_c_reset" "$1" >&2; exit "${2:-1}"; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行（普通用户先执行 sudo -i）"
}

need_apt() {
  command -v apt-get >/dev/null 2>&1 || die "仅支持基于 Debian / Ubuntu（apt-get）的系统"
}

apt_update_once() {
  if [ "${APT_UPDATED:-0}" -eq 1 ]; then
    return 0
  fi
  info "刷新软件包清单..."
  local apt_err=""
  if apt_err="$(DEBIAN_FRONTEND=noninteractive apt-get update -qq 2>&1)"; then
    APT_UPDATED=1
    return 0
  fi
  [ -n "$apt_err" ] && printf '%s\n' "$apt_err" >&2
  if printf '%s\n' "$apt_err" | grep -qE 'Release file for .* (is expired|is not valid yet)'; then
    warn "检测到镜像站 Release 文件有效期异常（常见于云商镜像站同步延迟或系统时间未对时）"
    warn "保持 GPG 签名校验，跳过 Valid-Until 检查重试 apt-get update（后续建议换源或注释过期仓库）..."
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Check-Valid-Until=false update -qq \
      || die "apt-get update 仍然失败，请检查 /etc/apt/sources.list"
    APT_UPDATED=1
    return 0
  fi
  die "apt-get update 失败"
}

apt_install() {
  apt_update_once
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" || die "安装软件包失败: $*"
}

take_lock() {
  [ "$LOCK_HELD" -eq 1 ] && return 0
  command -v flock >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || return 0
  [ -w "$(dirname "$LOCK_FILE")" ] || return 0
  exec 9>"$LOCK_FILE" || return 0
  if ! flock -n 9; then
    die "另一个 foxvps 进程正在运行（锁文件: ${LOCK_FILE}）"
  fi
  LOCK_HELD=1
}

confirm() {
  local prompt="$1" default="${2:-n}" ans
  [ -t 0 ] || return 1
  if [ "$default" = "y" ]; then
    read -r -p "${prompt} [Y/n]: " ans || return 1
    ans="${ans:-y}"
  else
    read -r -p "${prompt} [y/N]: " ans || return 1
    ans="${ans:-n}"
  fi
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

is_uint() {
  [[ "${1:-}" =~ ^[0-9]+$ ]]
}

# ── 自动检测 ────────────────────────────────────────────────────────────────
detect_virt() {
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    systemd-detect-virt 2>/dev/null || echo "unknown"
  else
    echo "unknown"
  fi
}

is_container_virt() {
  case "$(detect_virt)" in
    openvz|lxc|lxc-libvirt) return 0 ;;
    *) return 1 ;;
  esac
}

detect_default_iface() {
  ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

detect_root_qdisc() {
  local iface="$1"
  [ -n "$iface" ] || { echo "unknown"; return; }
  tc qdisc show dev "$iface" 2>/dev/null | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}'
}

detect_nic_link_mbps() {
  local iface="$1" s=""
  [ -n "$iface" ] || return 0
  s="$(cat "/sys/class/net/${iface}/speed" 2>/dev/null || true)"
  if [[ "$s" =~ ^[0-9]+$ ]] && [ "$s" -gt 0 ] && [ "$s" -le 100000 ]; then
    echo "$s"
  fi
}

detect_nic_driver() {
  local iface="$1" drv=""
  [ -n "$iface" ] || { echo "unknown"; return 0; }
  if [ -L "/sys/class/net/${iface}/device/driver" ]; then
    drv="$(basename "$(readlink -f "/sys/class/net/${iface}/device/driver" 2>/dev/null)" 2>/dev/null || true)"
  fi
  if [ -z "$drv" ] && command -v ethtool >/dev/null 2>&1; then
    drv="$(ethtool -i "$iface" 2>/dev/null | awk -F': ' '/^driver:/ {print $2; exit}' || true)"
  fi
  [ -n "$drv" ] && echo "$drv" || echo "unknown"
}

detect_nic_rx_queues() {
  local iface="$1" q=0
  [ -n "$iface" ] || { echo 1; return 0; }
  if [ -d "/sys/class/net/${iface}/queues" ]; then
    q="$(find "/sys/class/net/${iface}/queues" -maxdepth 1 -type d -name 'rx-*' 2>/dev/null | wc -l | tr -d ' ')"
  fi
  is_uint "$q" && [ "$q" -ge 1 ] && echo "$q" || echo 1
}

detect_ram_mb() {
  awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0
}

detect_root_avail_mb() {
  df -Pm / 2>/dev/null | awk 'NR==2 {print $4}' || echo 0
}

detect_root_total_gb() {
  df -Pm / 2>/dev/null | awk 'NR==2 {printf "%d", ($2 + 512) / 1024}' || echo 0
}

detect_root_fstype() {
  df -T / 2>/dev/null | awk 'NR==2 {print $2}' || echo "unknown"
}

detect_ssh_ports() {
  local ports=""
  mkdir -p /run/sshd 2>/dev/null || true
  if command -v sshd >/dev/null 2>&1; then
    ports="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -nu | tr '\n' ' ')"
  fi
  if [ -z "${ports// /}" ] && command -v ss >/dev/null 2>&1; then
    ports="$(ss -tlnp 2>/dev/null | awk '/sshd|ssh\.socket/ {n=split($4,a,":"); p=a[n]; if(p~/^[0-9]+$/) print p}' | sort -nu | tr '\n' ' ')"
  fi
  ports="${ports#"${ports%%[![:space:]]*}"}"
  ports="${ports%"${ports##*[![:space:]]}"}"
  [ -n "$ports" ] && echo "$ports" || echo "22"
}

ssh_password_auth_enabled() {
  mkdir -p /run/sshd 2>/dev/null || true
  if command -v sshd >/dev/null 2>&1; then
    local v
    v="$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication"{print $2; exit}')"
    [ "$v" = "no" ] && return 1
  fi
  return 0
}

ufw_is_active() {
  command -v ufw >/dev/null 2>&1 || return 1
  ufw status 2>/dev/null | head -n 1 | grep -q '^Status: active'
}

active_non_zram_swap() {
  swapon --show=NAME --noheadings 2>/dev/null | grep -v '^/dev/zram' || true
}

active_zram_swap() {
  swapon --show=NAME --noheadings 2>/dev/null | grep '^/dev/zram' || true
}

recommend_memory_plan() {
  if is_container_virt; then
    echo "skip:container"
    return 0
  fi
  if [ -n "$(active_zram_swap)" ] || [ -n "$(active_non_zram_swap)" ]; then
    echo "skip:active"
    return 0
  fi
  local ram_mb avail_mb
  ram_mb="$(detect_ram_mb)"
  avail_mb="$(detect_root_avail_mb)"
  if [ "$ram_mb" -le 1200 ]; then
    if modprobe -n zram >/dev/null 2>&1 || [ -e /dev/zram0 ]; then
      echo "zram"
    elif [ "$avail_mb" -ge 2500 ]; then
      echo "swap:1G"
    else
      echo "skip:low_disk"
    fi
  elif [ "$ram_mb" -le 4500 ]; then
    if [ "$avail_mb" -ge 4096 ]; then
      echo "swap:2G"
    elif modprobe -n zram >/dev/null 2>&1; then
      echo "zram"
    else
      echo "skip:low_disk"
    fi
  else
    echo "skip:enough_ram"
  fi
}

detect_docker_region() {
  local src_files="/etc/apt/sources.list"
  if [ -d /etc/apt/sources.list.d ]; then
    src_files="${src_files} $(find /etc/apt/sources.list.d -maxdepth 1 -type f 2>/dev/null | tr '\n' ' ')"
  fi
  # shellcheck disable=SC2086
  if grep -qsEi 'huaweicloud|aliyun|aliyuncs|tsinghua|ustc|tencent|tencentyun|163\.com|\.cn/(debian|ubuntu)' $src_files 2>/dev/null; then
    echo "cn"
  else
    echo "global"
  fi
}

detect_apt_mirror_summary() {
  local files=() f hosts
  for f in /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list; do
    [ -f "$f" ] && files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || { echo "未检测到"; return 0; }
  hosts="$(grep -hE '^[[:space:]]*(URIs:|deb[[:space:]])' "${files[@]}" 2>/dev/null \
    | grep -oE 'https?://[^/[:space:]]+' \
    | sed -E 's|^https?://||' \
    | sort -u \
    | paste -sd, - \
    | sed 's/,/, /g' || true)"
  [ -n "$hosts" ] && echo "$hosts" || echo "未检测到"
}

short_swap_status() {
  local line
  line="$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | awk '{print $1"(" $2 ")"}' | paste -sd, - || true)"
  [ -n "$line" ] && echo "$line" || echo "无"
}

# ── 基线快照与自动安装 ──────────────────────────────────────────────────────
take_snapshot() {
  [ -f "$SNAPSHOT" ] && return 0
  mkdir -p "$STATE_DIR" "$BACKUP_DIR"
  local iface qdisc tz swap_existed ufw_active
  iface="$(detect_default_iface)"
  qdisc="$(detect_root_qdisc "$iface")"
  tz="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo "")"
  swap_existed=0
  [ -e "$SWAPFILE" ] && swap_existed=1
  ufw_active=0
  ufw_is_active && ufw_active=1

  {
    printf 'CREATED_AT=%q\n' "$(date -Is 2>/dev/null || date)"
    printf 'DEFAULT_IFACE=%q\n' "$iface"
    printf 'ROOT_QDISC=%q\n' "$qdisc"
    printf 'TIMEZONE=%q\n' "$tz"
    printf 'SWAPFILE_PREEXISTED=%q\n' "$swap_existed"
    printf 'UFW_WAS_ACTIVE=%q\n' "$ufw_active"
    local key val safe_key
    for key in "${SNAPSHOT_SYSCTL_KEYS[@]}"; do
      val="$(sysctl -n "$key" 2>/dev/null | tr '\t' ' ' | tr -s ' ' || true)"
      safe_key="${key//./_}"
      safe_key="${safe_key//-/_}"
      printf 'SYSCTL_%s=%q\n' "$safe_key" "$val"
    done
  } > "$SNAPSHOT"
  ok "已记录首次改动前基线快照: ${SNAPSHOT}"
}

self_install_quiet() {
  [ "$(id -u)" -eq 0 ] || return 0
  local src="${BASH_SOURCE[0]:-$0}"
  if [ -f "$src" ] && [ -r "$src" ] && [[ "$src" != /dev/fd/* ]]; then
    if [ -f "$INSTALL_BIN" ] && cmp -s "$src" "$INSTALL_BIN" 2>/dev/null; then
      return 0
    fi
    install -m 755 "$src" "$INSTALL_BIN" 2>/dev/null && \
      ok "已安装全局命令 ${INSTALL_BIN}，以后直接输入 foxvps 即可打开"
  elif [ ! -f "$INSTALL_BIN" ]; then
    if curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 "$REPO_RAW_URL" -o "$INSTALL_BIN" 2>/dev/null; then
      chmod 755 "$INSTALL_BIN"
      ok "已安装全局命令 ${INSTALL_BIN}，以后直接输入 foxvps 即可打开"
    fi
  fi
}

download_script() {
  local dest="$1" primary="$2" fallback="${3:-}"
  rm -f "$dest"
  if curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 "$primary" -o "$dest" && [ -s "$dest" ]; then
    return 0
  fi
  rm -f "$dest"
  if [ -n "$fallback" ]; then
    warn "主地址下载失败，尝试备用地址: ${fallback}"
    if curl -fsSL --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 "$fallback" -o "$dest" && [ -s "$dest" ]; then
      return 0
    fi
    rm -f "$dest"
  fi
  return 1
}

# ── 1. detect / status（只读）───────────────────────────────────────────────
print_compact_header() {
  local os_short kernel virt ram_total ram_avail disk_total disk_avail
  local iface cc qdisc ufw_st ssh_ports f2b_st swap_st

  os_short="$(grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' | sed 's/ GNU\/Linux//')"
  kernel="$(uname -r 2>/dev/null | cut -d- -f1)"
  virt="$(detect_virt)"
  ram_total="$(free -h 2>/dev/null | awk '/Mem:/ {print $2}')"
  ram_avail="$(free -h 2>/dev/null | awk '/Mem:/ {print $7}')"
  disk_total="$(df -h / 2>/dev/null | awk 'NR==2 {print $2}')"
  disk_avail="$(df -h / 2>/dev/null | awk 'NR==2 {print $4}')"
  iface="$(detect_default_iface)"
  qdisc="$(detect_root_qdisc "$iface")"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo ?)"
  ssh_ports="$(detect_ssh_ports)"
  if command -v ufw >/dev/null 2>&1; then
    ufw_st="$(ufw status 2>/dev/null | head -n 1 | sed 's/^Status: //')"
  else
    ufw_st="未装"
  fi
  if command -v fail2ban-client >/dev/null 2>&1; then
    systemctl is-active --quiet fail2ban 2>/dev/null && f2b_st="运行" || f2b_st="未启"
  else
    f2b_st="未装"
  fi
  swap_st="$(short_swap_status)"

  printf '\n%s================ Foxvps v%s ================%s\n' "$_c_bold" "$VERSION" "$_c_reset"
  printf '  系统: %s (%s, %s) | 内存: %s (余 %s) | 硬盘: %s (余 %s)\n' \
    "${os_short:-?}" "$kernel" "$virt" "${ram_total:-?}" "${ram_avail:-?}" "${disk_total:-?}" "${disk_avail:-?}"
  printf '  网络: %s / %s+%s | UFW: %s | SSH: %s | Fail2ban: %s | Swap: %s\n' \
    "${iface:-?}" "$cc" "${qdisc:-?}" "$ufw_st" "$ssh_ports" "$f2b_st" "$swap_st"
  printf '%s-----------------------------------------------%s\n' "$_c_bold" "$_c_reset"
}

cmd_detect() {
  local os_name kernel virt cpus ram_total ram_avail swap_line zram_line
  local root_fs root_info tmp_fs tmp_info iface qdisc cc def_qdisc
  local ssh_ports ssh_mode pw_auth ufw_st f2b_st docker_st tz ntp docker_reg mem_plan

  os_name="$(grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')"
  kernel="$(uname -r 2>/dev/null || echo unknown)"
  virt="$(detect_virt)"
  cpus="$(nproc 2>/dev/null || echo unknown)"
  ram_total="$(free -h 2>/dev/null | awk '/Mem:/ {print $2}')"
  ram_avail="$(free -h 2>/dev/null | awk '/Mem:/ {print $7}')"
  swap_line="$(swapon --show --noheadings 2>/dev/null | tr '\n' ';' | sed 's/;$//' || true)"
  [ -n "$swap_line" ] || swap_line="无"
  zram_line="$(zramctl --noheadings 2>/dev/null | tr '\n' ';' | sed 's/;$//' || true)"
  [ -n "$zram_line" ] || zram_line="未启用"

  root_fs="$(detect_root_fstype)"
  root_info="$(df -h / 2>/dev/null | awk 'NR==2 {print $2 " 总计 / " $4 " 可用 (" $5 ")"}')"
  tmp_fs="$(df -T /tmp 2>/dev/null | awk 'NR==2 {print $2}')"
  tmp_info="$(df -h /tmp 2>/dev/null | awk 'NR==2 {print $2 " 总计 / " $4 " 可用"}')"

  iface="$(detect_default_iface)"
  qdisc="$(detect_root_qdisc "$iface")"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  def_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"

  ssh_ports="$(detect_ssh_ports)"
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    ssh_mode="ssh.socket (systemd 套接字激活)"
  elif systemctl is-active --quiet ssh.service 2>/dev/null || systemctl is-active --quiet sshd.service 2>/dev/null; then
    ssh_mode="ssh/sshd.service"
  else
    ssh_mode="未检测到活跃单元"
  fi
  ssh_password_auth_enabled && pw_auth="开启" || pw_auth="已关闭"

  if command -v ufw >/dev/null 2>&1; then
    ufw_st="$(ufw status 2>/dev/null | head -n 1 | sed 's/^Status: //' || echo unknown)"
  else
    ufw_st="未安装"
  fi
  if command -v fail2ban-client >/dev/null 2>&1; then
    systemctl is-active --quiet fail2ban 2>/dev/null && f2b_st="运行中" || f2b_st="已安装（未运行）"
  else
    f2b_st="未安装"
  fi
  if command -v docker >/dev/null 2>&1; then
    systemctl is-active --quiet docker 2>/dev/null && docker_st="运行中" || docker_st="已安装（未运行）"
  else
    docker_st="未安装"
  fi

  tz="$(timedatectl show -p Timezone --value 2>/dev/null || echo unknown)"
  ntp="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
  docker_reg="$(detect_docker_region)"
  mem_plan="$(recommend_memory_plan)"

  printf '%s=== Foxvps 机器画像（只读）===%s\n' "$_c_bold" "$_c_reset"
  printf '  系统版本:     %s\n' "${os_name:-unknown}"
  printf '  内核版本:     %s\n' "$kernel"
  printf '  虚拟化类型:   %s\n' "$virt"
  printf '  CPU 核心:     %s\n' "$cpus"
  printf '  物理内存:     %s（当前可用 available: %s）\n' "${ram_total:-?}" "${ram_avail:-?}"
  printf '  现有 Swap:    %s\n' "$swap_line"
  printf '  ZRAM 状态:    %s\n' "$zram_line"
  printf '  自动内存建议: %s\n' "$mem_plan"
  printf '  根分区 (/):   %s | %s\n' "$root_fs" "$root_info"
  printf '  临时 (/tmp):  %s | %s\n' "$tmp_fs" "$tmp_info"
  [ "$tmp_fs" = "tmpfs" ] && printf '                提示: /tmp 位于内存盘，小内存机避免往 /tmp 放大文件\n'
  printf '  默认网卡:     %s（当前 qdisc: %s）\n' "${iface:-unknown}" "${qdisc:-unknown}"
  printf '  TCP 拥塞算法: %s（default_qdisc: %s）\n' "$cc" "$def_qdisc"
  printf '  SSH 端口/认证:%s（%s，密码登录: %s）\n' " $ssh_ports" "$ssh_mode" "$pw_auth"
  printf '  UFW 防火墙:   %s\n' "$ufw_st"
  printf '  Fail2ban:     %s\n' "$f2b_st"
  printf '  Docker:       %s（自动识别镜像源: %s）\n' "$docker_st" "$docker_reg"
  printf '  系统软件源:   %s\n' "$(detect_apt_mirror_summary)"
  printf '  时区 / NTP:   %s / synchronized=%s\n' "$tz" "$ntp"
  if is_container_virt; then
    warn "检测到容器虚拟化 (${virt})，通常无法自建 SWAP/ZRAM 或修改底层队列规则"
  fi
}

cmd_status() {
  cmd_detect
  printf '\n%s=== Foxvps 托管文件与状态 ===%s\n' "$_c_bold" "$_c_reset"
  local f found=0
  for f in \
    "$SNAPSHOT" "$SWAP_OWNED" "$ZRAM_OWNED" "$APT_OWNED" \
    "$SYSCTL_BBR" "$SYSCTL_TCP" "$SYSCTL_MEM" \
    "$ZRAM_CONF" "$JOURNAL_CONF" \
    "$SSH_PORT_CONF" "$SSH_AUTH_CONF" "$F2B_CONF"; do
    if [ -e "$f" ]; then
      printf '  [存在] %s\n' "$f"
      found=1
    fi
  done
  [ "$found" -eq 0 ] && printf '  尚无 Foxvps 托管文件或快照\n'
  printf '\n'
  printf '  当前 vm.swappiness   = %s\n' "$(sysctl -n vm.swappiness 2>/dev/null || echo ?)"
  printf '  当前 vm.page-cluster = %s\n' "$(sysctl -n vm.page-cluster 2>/dev/null || echo ?)"
  printf '  当前 rmem_max        = %s\n' "$(sysctl -n net.core.rmem_max 2>/dev/null || echo ?)"
  printf '  当前 wmem_max        = %s\n' "$(sysctl -n net.core.wmem_max 2>/dev/null || echo ?)"
}

# ── 2. auto（核心：自动检测 + 确认一次 + 一路跑完）─────────────────────────
cmd_auto() {
  need_root; need_apt; take_lock
  local yes=0 skip_upgrade=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      --skip-upgrade) skip_upgrade=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  local ram_mb disk_gb ssh_ports cur_cc cur_qdisc iface mem_plan
  local do_journal=0 do_f2b=0 do_bbr=0
  ram_mb="$(detect_ram_mb)"
  disk_gb="$(detect_root_total_gb)"
  ssh_ports="$(detect_ssh_ports)"
  iface="$(detect_default_iface)"
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")"
  cur_qdisc="$(detect_root_qdisc "$iface")"
  mem_plan="$(recommend_memory_plan)"

  [ "$disk_gb" -le 12 ] && do_journal=1
  ssh_password_auth_enabled && do_f2b=1
  if [ "$cur_cc" != "bbr" ] || [ "$cur_qdisc" != "fq" ]; then
    do_bbr=1
  fi

  printf '\n%s=== 自动检测完成，本次将执行以下操作 ===%s\n' "$_c_bold" "$_c_reset"
  if [ "$skip_upgrade" -eq 1 ]; then
    printf '  1. 基础环境: 刷新源 + 安装常用工具 (sudo/curl/wget/ca-certificates/ufw/nano/htop/tmux) + 上海时区（跳过 upgrade）\n'
  else
    printf '  1. 基础环境: apt update/upgrade + 安装常用工具 + 上海时区 + 修复 hosts\n'
  fi
  if [ "$do_journal" -eq 1 ]; then
    printf '  2. 系统日志: 硬盘约 %sG（<=12G），限制 journald 上限为 200M/50M\n' "$disk_gb"
  else
    printf '  2. 系统日志: 硬盘约 %sG，保留系统默认上限（跳过）\n' "$disk_gb"
  fi
  printf '  3. 防火墙:   启用 UFW，先放行当前 SSH 端口 (%s)\n' "$ssh_ports"
  if [ "$do_f2b" -eq 1 ]; then
    printf '  4. Fail2ban: 检测到密码登录开启，启用 sshd 防爆破（systemd + 自动联动端口 %s）\n' "$ssh_ports"
  else
    printf '  4. Fail2ban: 检测到密码登录已关闭，跳过以省内存\n'
  fi
  case "$mem_plan" in
    zram)           printf '  5. 内存优化: 内存 %sMB，启用 ZRAM（zstd，ram/2，swappiness=100）\n' "$ram_mb" ;;
    swap:1G)        printf '  5. 内存优化: 内存 %sMB（无 zram 模块），创建 1G SWAP（swappiness=10）\n' "$ram_mb" ;;
    swap:2G)        printf '  5. 内存优化: 内存 %sMB，创建 2G SWAP（swappiness=10）\n' "$ram_mb" ;;
    skip:active)    printf '  5. 内存优化: 已有 Swap/ZRAM（%s），跳过\n' "$(short_swap_status)" ;;
    skip:container) printf '  5. 内存优化: 容器虚拟化 (%s)，跳过\n' "$(detect_virt)" ;;
    skip:enough_ram) printf '  5. 内存优化: 内存充足（%sMB），跳过\n' "$ram_mb" ;;
    skip:low_disk)  printf '  5. 内存优化: 磁盘可用空间偏少，跳过\n' ;;
  esac
  if [ "$do_bbr" -eq 1 ]; then
    printf '  6. 网络加速: 启用原生 BBR + fq（并立即切换 %s 队列）\n' "${iface:-主网卡}"
  else
    printf '  6. 网络加速: 已启用 BBR + fq，跳过\n'
  fi
  printf '\n  （提示: 改 SSH 端口、配密钥、装 Docker 可按需从主菜单单独进入）\n\n'

  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    confirm "确认按上述方案自动执行（全程不再重复询问）？" y || die "已取消"
  fi

  take_snapshot
  if [ "$skip_upgrade" -eq 1 ]; then
    cmd_init --profile tools --skip-upgrade
  else
    cmd_init --profile tools
  fi
  [ "$do_journal" -eq 1 ] && cmd_journal --max 200M --file 50M
  cmd_ufw --yes
  [ "$do_f2b" -eq 1 ] && cmd_fail2ban --port auto

  case "$mem_plan" in
    zram)    cmd_zram ;;
    swap:1G) cmd_swap --size 1G ;;
    swap:2G) cmd_swap --size 2G ;;
  esac

  [ "$do_bbr" -eq 1 ] && cmd_bbr

  printf '\n%s=== 一键初始化已完成 ===%s\n' "$_c_green" "$_c_reset"
  printf '  UFW: %s | SSH 端口: %s | Swap: %s | 网络: %s+%s\n' \
    "$(ufw status 2>/dev/null | head -n 1 | sed 's/^Status: //')" \
    "$(detect_ssh_ports)" \
    "$(short_swap_status)" \
    "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo ?)" \
    "$(detect_root_qdisc "$iface")"
  info "如需撤销全部变动（默认保留 SSH 和 Swap），运行: foxvps rollback"
}

# ── 3. init（更新系统、基础包、时区、hosts）──────────────────────────────────
cmd_init() {
  need_root; need_apt; take_lock
  local profile="minimal" tz="Asia/Shanghai" skip_upgrade=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --profile) profile="${2:-minimal}"; shift 2 ;;
      --tz) tz="${2:-Asia/Shanghai}"; shift 2 ;;
      --skip-upgrade) skip_upgrade=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  case "$profile" in
    minimal|tools) ;;
    *) die "--profile 仅支持 minimal 或 tools" ;;
  esac

  take_snapshot
  apt_update_once
  if [ "$skip_upgrade" -eq 0 ]; then
    info "升级现有软件包（apt-get upgrade）..."
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y || die "apt-get upgrade 失败"
  else
    info "已跳过 apt-get upgrade"
  fi

  if [ "$profile" = "tools" ]; then
    info "安装基础与常用工具（sudo curl wget ca-certificates ufw nano htop tmux）..."
    apt_install sudo curl wget ca-certificates ufw nano htop tmux
  else
    info "安装基础工具包（sudo curl wget ca-certificates ufw）..."
    apt_install sudo curl wget ca-certificates ufw
  fi

  if command -v timedatectl >/dev/null 2>&1; then
    info "设置时区为 ${tz}..."
    timedatectl set-timezone "$tz" || warn "设置时区失败: ${tz}"
  fi

  local hn
  hn="$(hostname 2>/dev/null || true)"
  if [ -n "$hn" ] && ! grep -qwF "$hn" /etc/hosts 2>/dev/null; then
    echo "127.0.0.1 ${hn}" >> /etc/hosts
    ok "已在 /etc/hosts 补齐主机名 ${hn}"
  fi

  ok "基础环境初始化完成"
}

# ── 4. journal（可选：限制系统日志大小）──────────────────────────────────────
cmd_journal() {
  need_root; take_lock
  local max_use="200M" max_file="50M" off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --max) max_use="${2:-200M}"; shift 2 ;;
      --file) max_file="${2:-50M}"; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    rm -f "$JOURNAL_CONF"
    systemctl restart systemd-journald 2>/dev/null || true
    ok "已移除 ${JOURNAL_CONF} 并重启 systemd-journald"
    return 0
  fi

  [[ "$max_use" =~ ^[0-9]+[KMG]$ ]] || die "--max 格式示例: 200M 或 500M"
  [[ "$max_file" =~ ^[0-9]+[KMG]$ ]] || die "--file 格式示例: 50M"
  take_snapshot

  journalctl --vacuum-size="$max_use" >/dev/null 2>&1 || true
  if [ -f "$JOURNAL_CONF" ] && [ ! -f "$JOURNAL_BACKUP" ] && [ ! -f "$JOURNAL_OWNED" ]; then
    mkdir -p "$BACKUP_DIR"; cp -a "$JOURNAL_CONF" "$JOURNAL_BACKUP"
  fi
  mkdir -p "$(dirname "$JOURNAL_CONF")" "$STATE_DIR"
  cat > "$JOURNAL_CONF" << EOF
[Journal]
SystemMaxUse=${max_use}
SystemMaxFileSize=${max_file}
EOF
  : > "$JOURNAL_OWNED"
  systemctl restart systemd-journald || die "重启 systemd-journald 失败"
  ok "已限制系统日志: 总计 ${max_use} / 单文件 ${max_file}"
  journalctl --disk-usage 2>/dev/null || true
}

# ── 5. ufw ──────────────────────────────────────────────────────────────────
cmd_ufw() {
  need_root; need_apt; take_lock
  local extra_ports="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --ports) extra_ports="${2:-}"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  command -v ufw >/dev/null 2>&1 || apt_install ufw
  take_snapshot

  local was_active=0
  ufw_is_active && was_active=1

  local ssh_ports p
  ssh_ports="$(detect_ssh_ports)"
  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    confirm "将先放行 SSH 端口 (${ssh_ports}) 再启用 UFW，是否继续？" y || die "已取消"
  fi

  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  for p in $ssh_ports; do
    is_uint "$p" && ufw allow "${p}/tcp" comment 'Foxvps SSH' >/dev/null
  done

  if [ -n "$extra_ports" ]; then
    local IFS=','
    for p in $extra_ports; do
      p="${p//[[:space:]]/}"
      if [[ "$p" =~ ^[0-9]+$ ]]; then
        ufw allow "${p}/tcp" comment 'Foxvps Custom' >/dev/null
      elif [[ "$p" =~ ^[0-9]+/(tcp|udp)$ ]]; then
        ufw allow "$p" comment 'Foxvps Custom' >/dev/null
      else
        warn "跳过无效端口格式: ${p}"
      fi
    done
  fi

  ufw --force enable >/dev/null || die "UFW 启用失败"
  if [ "$was_active" -eq 0 ]; then
    mkdir -p "$STATE_DIR"; : > "$UFW_OWNED"
  fi
  ok "UFW 已启用（SSH 端口 ${ssh_ports} 已放行；云后台安全组需同步放行）"
  ufw status
}

# ── 6. ssh-port（兼容 Ubuntu 24.04/26.04 ssh.socket 与 Debian ssh/sshd）─────
restart_ssh_daemon() {
  systemctl daemon-reload
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl restart ssh.socket
  else
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
  fi
}

cmd_ssh_port() {
  need_root; take_lock
  local port="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      *) [ -z "$port" ] && { port="$1"; shift; } || die "未知参数: $1" ;;
    esac
  done

  if [ -z "$port" ] && [ -t 0 ]; then
    warn "NAT 共享 IPv4 机器不要改 SSH 端口，否则端口映射失效"
    read -r -p "输入新的 SSH 端口（22 或 1024-65535，回车取消）: " port || die "已取消"
    [ -n "$port" ] || die "已取消"
  fi
  is_uint "$port" || die "端口必须是整数"
  if [ "$port" -ne 22 ] && { [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; }; then
    die "端口范围应为 22 或 1024-65535"
  fi

  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    confirm "确认将 SSH 端口改为 ${port}？" n || die "已取消"
  fi
  take_snapshot

  local old_ports had_conf=0 prev_conf=""
  old_ports="$(detect_ssh_ports)"
  if [ -f "$SSH_PORT_CONF" ]; then
    had_conf=1
    prev_conf="$(cat "$SSH_PORT_CONF")"
  fi

  if ufw_is_active && [ "$port" -ne 22 ]; then
    ufw allow "${port}/tcp" comment 'Foxvps SSH' >/dev/null || die "UFW 放行新端口 ${port} 失败"
  fi

  mkdir -p /etc/ssh/sshd_config.d /run/sshd
  if [ "$port" -eq 22 ]; then
    rm -f "$SSH_PORT_CONF"
  else
    printf 'Port %s\n' "$port" > "$SSH_PORT_CONF"
  fi

  if ! sshd -t 2>&1; then
    warn "sshd 配置语法校验失败，正在自动还原..."
    [ "$had_conf" -eq 1 ] && printf '%s\n' "$prev_conf" > "$SSH_PORT_CONF" || rm -f "$SSH_PORT_CONF"
    die "SSH 端口未修改"
  fi

  restart_ssh_daemon || die "重启 SSH 服务失败，请立即检查"
  sleep 1

  if ss -tlnp 2>/dev/null | grep -qE ":${port}[[:space:]]"; then
    ok "SSH 已在端口 ${port} 监听"
  else
    warn "暂未看到 :${port} 监听，请检查旧配置: grep -rn '^Port' /etc/ssh/"
    return 1
  fi

  warn "请保持当前窗口不断开，另开新终端测试: ssh -p ${port} root@你的VPS_IP"
  if [ "$old_ports" != "$port" ] && ufw_is_active; then
    info "确认新端口登录成功后，再手动删除旧端口规则（例: ufw delete allow 22/tcp）"
  fi
}

# ── 7. ssh-key（可选：导入公钥 / 防锁死关闭密码登录）────────────────────────
has_valid_authorized_key() {
  [ -s /root/.ssh/authorized_keys ] || return 1
  grep -qE '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) ' /root/.ssh/authorized_keys
}

cmd_ssh_key() {
  need_root; take_lock
  local pubkey="" disable_pw=0 yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --pubkey) pubkey="${2:-}"; shift 2 ;;
      --disable-password) disable_pw=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ -n "$pubkey" ]; then
    case "$pubkey" in
      ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*\ *|sk-ssh-*\ *|sk-ecdsa-*\ *) ;;
      *) die "公钥格式无效，应为 id_ed25519.pub 等文件里的整行内容" ;;
    esac
    mkdir -p /root/.ssh
    chmod 700 /root/.ssh
    touch /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    if grep -qxF "$pubkey" /root/.ssh/authorized_keys; then
      info "该公钥已存在于 /root/.ssh/authorized_keys"
    else
      printf '%s\n' "$pubkey" >> /root/.ssh/authorized_keys
      ok "已写入公钥到 /root/.ssh/authorized_keys"
    fi
  fi

  if [ "$disable_pw" -eq 1 ]; then
    has_valid_authorized_key || die "未检测到有效的 /root/.ssh/authorized_keys 公钥，已拒绝关闭密码登录（防锁死）"
    if [ "$yes" -eq 0 ] && [ -t 0 ]; then
      warn "关闭密码登录前，请确认你已在新窗口通过密钥成功登录"
      confirm "确认关闭 SSH 密码登录？" n || die "已取消"
    fi
    take_snapshot
    mkdir -p /etc/ssh/sshd_config.d /run/sshd
    cat > "$SSH_AUTH_CONF" << 'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
EOF
    if ! sshd -t 2>&1; then
      rm -f "$SSH_AUTH_CONF"
      die "sshd 配置语法校验失败，已还原"
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || restart_ssh_daemon || die "重载 SSH 失败"
    local eff
    eff="$(sshd -T 2>/dev/null | grep -E '^(passwordauthentication|pubkeyauthentication) ' || true)"
    printf '%s\n' "$eff"
    if echo "$eff" | grep -qx 'passwordauthentication no'; then
      ok "密码登录已关闭，仅允许密钥登录"
    else
      warn "生效值仍包含 passwordauthentication yes，检查: grep -rn PasswordAuthentication /etc/ssh/"
      return 1
    fi
  elif [ -z "$pubkey" ]; then
    info "本机生成 Ed25519 密钥: ssh-keygen -t ed25519"
    info "macOS/Linux 上传公钥: ssh-copy-id -i ~/.ssh/id_ed25519.pub -p <端口> root@<IP>"
  fi
}

# ── 8. fail2ban（自动识别 systemd 后端、UFW/nftables 与 SSH 端口）────────────
cmd_fail2ban() {
  need_root; need_apt; take_lock
  local port_arg="auto" maxretry=3 findtime="10m" bantime="24h"
  while [ $# -gt 0 ]; do
    case "$1" in
      --port) port_arg="${2:-auto}"; shift 2 ;;
      --maxretry) maxretry="${2:-3}"; shift 2 ;;
      --findtime) findtime="${2:-10m}"; shift 2 ;;
      --bantime) bantime="${2:-24h}"; shift 2 ;;
      *) die "未知参数: $1" ;;
    esac
  done

  is_uint "$maxretry" || die "--maxretry 必须是正整数"
  command -v fail2ban-client >/dev/null 2>&1 || apt_install fail2ban python3-systemd
  take_snapshot

  local f2b_port banact banall
  if [ "$port_arg" = "auto" ]; then
    f2b_port="$(detect_ssh_ports | tr ' ' ',')"
    f2b_port="${f2b_port:-22}"
  else
    f2b_port="$port_arg"
  fi
  if ufw_is_active; then
    banact="ufw"; banall="ufw"
  else
    banact="nftables"; banall="nftables[type=allports]"
  fi

  if [ -f "$F2B_CONF" ] && [ ! -f "$F2B_BACKUP" ] && [ ! -f "$F2B_OWNED" ]; then
    mkdir -p "$BACKUP_DIR"; cp -a "$F2B_CONF" "$F2B_BACKUP"
  fi
  mkdir -p "$(dirname "$F2B_CONF")" "$STATE_DIR"
  cat > "$F2B_CONF" << EOF
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
backend = systemd
banaction = ${banact}
banaction_allports = ${banall}

[sshd]
enabled = true
backend = systemd
port = ${f2b_port}
maxretry = ${maxretry}
findtime = ${findtime}
bantime = ${bantime}
EOF
  : > "$F2B_OWNED"

  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban || die "启动 fail2ban 失败，请运行 journalctl -u fail2ban -n 30 排查"
  sleep 1
  if fail2ban-client status sshd >/dev/null 2>&1; then
    ok "Fail2ban 已启动（backend=systemd, banaction=${banact}, port=${f2b_port}）"
  else
    warn "fail2ban 服务已启动，但 sshd jail 尚未就绪"
    return 1
  fi
}

# ── 9. zram / swap ──────────────────────────────────────────────────────────
cmd_zram() {
  need_root; take_lock
  local size_arg="auto" algo="zstd" off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) size_arg="${2:-auto}"; shift 2 ;;
      --algo) algo="${2:-zstd}"; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    systemctl stop dev-zram0.swap >/dev/null 2>&1 || true
    systemctl stop 'systemd-zram-setup@zram0.service' >/dev/null 2>&1 || true
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0' && swapoff /dev/zram0 >/dev/null 2>&1 || true
    [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    if [ -f "$ZRAM_BACKUP" ]; then
      cp -a "$ZRAM_BACKUP" "$ZRAM_CONF"; rm -f "$ZRAM_BACKUP"
    elif [ -f "$ZRAM_OWNED" ] || grep -q 'zram-size' "$ZRAM_CONF" 2>/dev/null; then
      rm -f "$ZRAM_CONF"
    fi
    rm -f "$ZRAM_OWNED"
    [ -f "$SYSCTL_MEM" ] && grep -q 'foxvps-zram' "$SYSCTL_MEM" 2>/dev/null && rm -f "$SYSCTL_MEM"
    systemctl daemon-reload
    sysctl -qw vm.swappiness=60 vm.page-cluster=3 2>/dev/null || true
    ok "ZRAM 已关闭并恢复默认 vm.swappiness=60 / vm.page-cluster=3"
    return 0
  fi

  is_container_virt && die "容器虚拟化（$(detect_virt)）不支持自建 ZRAM"
  local disk_swap
  disk_swap="$(active_non_zram_swap)"
  [ -z "$disk_swap" ] || die "检测到已有磁盘 Swap (${disk_swap//$'\n'/ })。不建议将 ZRAM 直接叠在磁盘 Swap 上，请先关闭磁盘 Swap"
  modprobe zram 2>/dev/null || die "当前内核未提供 zram 模块，请改用传统磁盘 Swap"

  need_apt; take_snapshot
  dpkg -s systemd-zram-generator >/dev/null 2>&1 || apt_install systemd-zram-generator

  local zram_size_expr="ram / 2"
  if [ "$size_arg" != "auto" ]; then
    is_uint "$size_arg" || die "--size 请填 auto 或 MB 整数（如 512）"
    zram_size_expr="$size_arg"
  fi
  if [ -f "$ZRAM_CONF" ] && [ ! -f "$ZRAM_BACKUP" ] && [ ! -f "$ZRAM_OWNED" ]; then
    mkdir -p "$BACKUP_DIR"; cp -a "$ZRAM_CONF" "$ZRAM_BACKUP"
  fi

  cat > "$ZRAM_CONF" << EOF
[zram0]
zram-size = ${zram_size_expr}
compression-algorithm = ${algo}
swap-priority = 100
fs-type = swap
EOF
  cat > "$SYSCTL_MEM" << 'EOF'
# foxvps-zram
vm.swappiness = 100
vm.page-cluster = 0
EOF
  mkdir -p "$STATE_DIR"; : > "$ZRAM_OWNED"

  systemctl daemon-reload
  systemctl restart 'systemd-zram-setup@zram0.service' >/dev/null 2>&1 || true
  if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0'; then
    systemctl start dev-zram0.swap >/dev/null 2>&1 || systemctl start /dev/zram0 >/dev/null 2>&1 || true
  fi
  if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0'; then
    rm -f "$ZRAM_CONF" "$SYSCTL_MEM" "$ZRAM_OWNED"
    systemctl daemon-reload
    sysctl -qw vm.swappiness=60 vm.page-cluster=3 2>/dev/null || true
    die "ZRAM 启用失败，已自动清理配置，请改用 foxvps swap --size 2G"
  fi

  sysctl --system >/dev/null 2>&1 || true
  sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || sysctl -qw vm.swappiness=100 vm.page-cluster=0
  ok "ZRAM 已启用（${algo}，size=${zram_size_expr}，vm.swappiness=100）"
  zramctl 2>/dev/null || true
}

parse_size_mb() {
  local raw="$1"
  if [[ "$raw" =~ ^([0-9]+)[Mm]$ ]]; then echo "${BASH_REMATCH[1]}"
  elif [[ "$raw" =~ ^([0-9]+)[Gg]$ ]]; then echo $(( BASH_REMATCH[1] * 1024 ))
  elif [[ "$raw" =~ ^[0-9]+$ ]]; then echo $(( raw * 1024 ))
  else return 1; fi
}

cmd_swap() {
  need_root; take_lock
  local size_raw="2G" swappiness=10 off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) size_raw="${2:-2G}"; shift 2 ;;
      --swappiness) swappiness="${2:-10}"; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    [ -f "$SWAP_OWNED" ] || die "未找到 ${SWAP_OWNED} 标记，为防止误删原有 Swap，已停止操作"
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
      swapoff "$SWAPFILE" || die "swapoff ${SWAPFILE} 失败（可能内存紧张无法收回）"
    fi
    rm -f "$SWAPFILE" "$SWAP_OWNED"
    sed -i '\|^/swapfile[[:space:]]|d' /etc/fstab
    [ -f "$SYSCTL_MEM" ] && grep -q 'foxvps-swap' "$SYSCTL_MEM" 2>/dev/null && rm -f "$SYSCTL_MEM"
    sysctl -qw vm.swappiness=60 2>/dev/null || true
    ok "已关闭并移除 Foxvps 创建的 ${SWAPFILE}，恢复 vm.swappiness=60"
    return 0
  fi

  is_container_virt && die "容器虚拟化（$(detect_virt)）通常无权挂载 Swap"
  [ -z "$(active_zram_swap)" ] || die "检测到 ZRAM 正在运行。不建议将 ZRAM 直接叠在磁盘 Swap 上，请先运行: foxvps zram --off"
  is_uint "$swappiness" && [ "$swappiness" -le 200 ] || die "--swappiness 应为 0-200 的整数"

  local size_mb
  size_mb="$(parse_size_mb "$size_raw")" || die "--size 格式无效，示例: 512M、1G、2G、4G"
  if [ "$size_mb" -lt 256 ] || [ "$size_mb" -gt 16384 ]; then
    die "Swap 大小限制在 256M - 16G 之间"
  fi

  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
    [ -f "$SWAP_OWNED" ] && { info "${SWAPFILE} 已启用（Foxvps 创建），跳过"; return 0; }
    die "${SWAPFILE} 已存在且非 Foxvps 创建，请勿覆盖"
  fi
  [ -e "$SWAPFILE" ] && die "${SWAPFILE} 已存在但未启用，请先确认用途后再操作"

  local avail_mb
  avail_mb="$(detect_root_avail_mb)"
  [ "$avail_mb" -ge $(( size_mb + 1024 )) ] || die "根分区可用空间仅 ${avail_mb}MB，创建 ${size_mb}MB Swap 后余量不足 1GB"

  take_snapshot
  info "创建 ${size_mb}MB Swap 文件（${SWAPFILE}）..."
  if [ "$(detect_root_fstype)" = "btrfs" ]; then
    touch "$SWAPFILE"
    command -v chattr >/dev/null 2>&1 && chattr +C "$SWAPFILE" 2>/dev/null || warn "btrfs 未能执行 chattr +C"
    dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb" status=none || { rm -f "$SWAPFILE"; die "dd 创建失败"; }
  else
    fallocate -l "${size_mb}M" "$SWAPFILE" 2>/dev/null \
      || dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb" status=none \
      || { rm -f "$SWAPFILE"; die "创建 swapfile 失败"; }
  fi

  chmod 600 "$SWAPFILE"
  if ! mkswap "$SWAPFILE" >/dev/null 2>&1 || ! swapon "$SWAPFILE" 2>&1; then
    rm -f "$SWAPFILE"; die "mkswap / swapon 失败，已清理"
  fi
  grep -qE '^/swapfile[[:space:]]' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  cat > "$SYSCTL_MEM" << EOF
# foxvps-swap
vm.swappiness = ${swappiness}
EOF
  mkdir -p "$STATE_DIR"; : > "$SWAP_OWNED"

  sysctl --system >/dev/null 2>&1 || true
  sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || sysctl -qw "vm.swappiness=${swappiness}"
  ok "传统 Swap 已启用（${size_mb}MB，vm.swappiness=${swappiness}）"
}

# ── 10. bbr / tcp ───────────────────────────────────────────────────────────
apply_fq_to_default_iface() {
  local iface cur
  iface="$(detect_default_iface)"
  [ -n "$iface" ] && command -v tc >/dev/null 2>&1 || return 0
  cur="$(detect_root_qdisc "$iface")"
  [ "$cur" = "fq" ] && return 0
  if tc qdisc replace dev "$iface" root fq 2>/dev/null; then
    ok "已将网卡 ${iface} 队列从 ${cur:-unknown} 切换为 fq"
  else
    warn "未能即时切换网卡 ${iface} 队列为 fq（重启后或容器环境限制）"
  fi
}

cmd_bbr() {
  need_root; take_lock
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr || die "当前内核不支持原生 BBR（需要 Linux 4.9+）"
  take_snapshot

  cat > "$SYSCTL_BBR" << 'EOF'
# foxvps-bbr (原生 BBRv1 + fq，不替换内核)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl -p "$SYSCTL_BBR" >/dev/null 2>&1 || sysctl -qw net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr
  apply_fq_to_default_iface
  ok "原生 BBR + fq 已启用"
}

cmd_tcp() {
  local bw="" rtt="" role="auto" dry_run=0 yes=0 off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --bw) bw="${2:-}"; shift 2 ;;
      --rtt) rtt="${2:-}"; shift 2 ;;
      --role) role="${2:-auto}"; shift 2 ;;
      --dry-run) dry_run=1; shift ;;
      --yes|-y) yes=1; shift ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1（可选: [--bw Mbps] [--rtt ms] [--role auto|proxy|mixed|bulk] [--dry-run] [--yes] | --off）" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    need_root; take_lock
    rm -f "$SYSCTL_TCP"
    sysctl --system >/dev/null 2>&1 || true
    ok "已移除 ${SYSCTL_TCP} 并重新加载 sysctl"
    return 0
  fi

  case "$role" in
    auto|proxy|mixed|bulk) ;;
    *) die "--role 仅支持 auto / proxy / mixed / bulk" ;;
  esac

  local iface driver rx_queues link_mbps ram_mb cores virt kernel cc_avail
  local bw_src="" rtt_src="" eff_role=""
  iface="$(detect_default_iface)"
  driver="$(detect_nic_driver "$iface")"
  rx_queues="$(detect_nic_rx_queues "$iface")"
  link_mbps="$(detect_nic_link_mbps "$iface")"
  ram_mb="$(detect_ram_mb)"
  cores="$(nproc 2>/dev/null || echo 1)"
  virt="$(detect_virt)"
  kernel="$(uname -r 2>/dev/null || echo unknown)"
  cc_avail="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || echo "")"

  if [ -n "$bw" ]; then
    is_uint "$bw" && [ "$bw" -ge 1 ] && [ "$bw" -le 100000 ] || die "--bw 应为 1-100000 的整数（Mbps）"
    bw_src="手动指定"
  elif [ -n "$link_mbps" ]; then
    bw="$link_mbps"
    [ "$bw" -gt 10000 ] && bw=10000
    bw_src="网卡标称速率"
  else
    if [ "$ram_mb" -le 512 ]; then bw=300
    elif [ "$ram_mb" -le 1024 ]; then bw=500
    elif [ "$ram_mb" -le 4096 ]; then bw=1000
    else bw=2000
    fi
    bw_src="虚拟网卡按内存规格自动估算"
  fi

  if [ -n "$rtt" ]; then
    is_uint "$rtt" && [ "$rtt" -ge 1 ] && [ "$rtt" -le 2000 ] || die "--rtt 应为 1-2000 的整数（ms）"
    rtt_src="手动指定"
  else
    rtt=150
    rtt_src="默认跨海参考值"
  fi

  if [ "$role" = "auto" ]; then
    if [ "$ram_mb" -le 1024 ]; then eff_role="proxy"; else eff_role="mixed"; fi
  else
    eff_role="$role"
  fi

  local bdp_bytes target_bytes cap_bytes buf_max buf_reason buf_def
  local p_low p_mid p_high backlog bdp_mb buf_max_mb buf_def_mb
  local mem_low_mb mem_mid_mb mem_high_mb half_max
  bdp_bytes=$(( bw * rtt * 125 ))
  target_bytes=$(( bdp_bytes * 2 + 2097152 ))
  cap_bytes=$(( ram_mb * 32768 ))
  [ "$cap_bytes" -gt 268435456 ] && cap_bytes=268435456
  [ "$cap_bytes" -lt 4194304 ] && cap_bytes=4194304

  buf_max="$target_bytes"
  buf_reason="2×BDP + 2MB 余量"
  if [ "$buf_max" -lt 4194304 ]; then
    buf_max=4194304
    buf_reason="下限 4MB"
  elif [ "$buf_max" -gt "$cap_bytes" ]; then
    buf_max="$cap_bytes"
    buf_reason="受 tcp_mem 预算约束 (内存/32)"
  fi

  case "$eff_role" in
    proxy) buf_def=1048576 ;;
    bulk)
      buf_def="$bdp_bytes"
      [ "$buf_def" -lt 1048576 ] && buf_def=1048576
      [ "$buf_def" -gt 8388608 ] && buf_def=8388608
      ;;
    *) buf_def=2097152 ;;
  esac
  half_max=$(( buf_max / 2 ))
  [ "$buf_def" -gt "$half_max" ] && buf_def="$half_max"

  p_low=$(( ram_mb * 16 ))
  p_mid=$(( ram_mb * 32 ))
  p_high=$(( ram_mb * 64 ))
  [ "$p_low" -lt 4096 ] && p_low=4096
  [ "$p_mid" -lt 8192 ] && p_mid=8192
  [ "$p_high" -lt 16384 ] && p_high=16384

  if [ "$ram_mb" -le 512 ]; then backlog=4096; else backlog=16384; fi

  bdp_mb="$(awk -v v="$bdp_bytes" 'BEGIN{printf "%.1f", v/1048576}')"
  buf_max_mb="$(awk -v v="$buf_max" 'BEGIN{printf "%.1f", v/1048576}')"
  buf_def_mb="$(awk -v v="$buf_def" 'BEGIN{printf "%.1f", v/1048576}')"
  mem_low_mb=$(( p_low * 4 / 1024 ))
  mem_mid_mb=$(( p_mid * 4 / 1024 ))
  mem_high_mb=$(( p_high * 4 / 1024 ))

  local link_disp="n/a（虚拟网卡）"
  [ -n "$link_mbps" ] && link_disp="${link_mbps} Mbps"
  printf '\n%s=== 自动检测与 TCP 参数推导 ===%s\n' "$_c_bold" "$_c_reset"
  printf '  网卡 / 驱动:  %s / %s（RX 队列: %s）\n' "${iface:-unknown}" "$driver" "$rx_queues"
  printf '  链路速率:     %s\n' "$link_disp"
  printf '  系统 / 规格:  %s | %s | %s vCPU | %s MB RAM\n' "$kernel" "$virt" "$cores" "$ram_mb"
  printf '  拥塞算法:     %s\n' "${cc_avail:-unknown}"
  printf '  推导带宽:     %s Mbps（%s）\n' "$bw" "$bw_src"
  printf '  参考 RTT:     %s ms（%s）\n' "$rtt" "$rtt_src"
  printf '  BDP:          %s MB\n' "$bdp_mb"
  printf '  缓冲区上限:   %s MB / %s（%s）\n' "$buf_max_mb" "$buf_max" "$buf_reason"
  printf '  默认缓冲区:   %s MB / %s（角色: %s）\n' "$buf_def_mb" "$buf_def" "$eff_role"
  printf '  tcp_mem:      %sM / %sM / %sM（%s %s %s 页）\n' "$mem_low_mb" "$mem_mid_mb" "$mem_high_mb" "$p_low" "$p_mid" "$p_high"
  printf '  队列 backlog: %s\n\n' "$backlog"

  if [ "$dry_run" -eq 1 ]; then
    info "当前为 --dry-run 预览模式，未修改任何系统参数"
    return 0
  fi

  need_root; take_lock
  if [ -f /etc/sysctl.d/99-tcpfit.conf ]; then
    warn "检测到 /etc/sysctl.d/99-tcpfit.conf，建议只保留一套 TCP 调优（可先运行 tcpfit rollback 或仅用其中之一）"
  fi
  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    confirm "确认应用以上自动推导的 TCP 参数？" y || die "已取消"
  fi

  take_snapshot
  modprobe tcp_bbr 2>/dev/null || true
  local cc="bbr"
  if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
    warn "当前内核不支持原生 BBR，回退为 cubic"
    cc="cubic"
  fi

  cat > "$SYSCTL_TCP" << EOF
# foxvps-tcp（自动推导：内存 ${ram_mb}MB / 带宽 ${bw}Mbps / RTT ${rtt}ms / 角色 ${eff_role}）
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = ${cc}

# 缓冲区：上限=${buf_reason}，默认按角色 ${eff_role}
net.core.rmem_max = ${buf_max}
net.core.wmem_max = ${buf_max}
net.core.rmem_default = ${buf_def}
net.core.wmem_default = ${buf_def}
net.ipv4.tcp_rmem = 4096 ${buf_def} ${buf_max}
net.ipv4.tcp_wmem = 4096 ${buf_def} ${buf_max}
net.ipv4.tcp_mem = ${p_low} ${p_mid} ${p_high}
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_moderate_rcvbuf = 1
net.ipv4.tcp_adv_win_scale = 1

# 队列与连接生命周期（不写死 netdev_budget_usecs 和 tcp_fastopen=3）
net.core.netdev_max_backlog = ${backlog}
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_no_metrics_save = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
EOF

  if ! sysctl --ignore -p "$SYSCTL_TCP" >/dev/null 2>&1; then
    local line k v
    while IFS= read -r line; do
      line="${line%%#*}"
      [[ "$line" == *=* ]] || continue
      k="${line%%=*}"; v="${line#*=}"
      k="$(echo "$k" | tr -d '[:space:]')"
      v="$(echo "$v" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
      [ -n "$k" ] && sysctl -qw "${k}=${v}" 2>/dev/null || true
    done < "$SYSCTL_TCP"
  fi
  apply_fq_to_default_iface
  ok "TCP 自动调优已应用（${cc}+fq，buf_max=${buf_max_mb}MB，buf_def=${buf_def_mb}MB，tcp_mem=${mem_low_mb}M/${mem_mid_mb}M/${mem_high_mb}M）"
}

# ── 11. docker（自动识别国内/海外源）────────────────────────────────────────
cmd_docker() {
  need_root
  local region="auto" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --region) region="${2:-auto}"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$region" = "auto" ]; then
    region="$(detect_docker_region)"
    info "自动识别软件源地区: $([ "$region" = "cn" ] && echo "大陆（使用 LinuxMirrors）" || echo "海外（使用 get.docker.com）")"
  fi

  local tmp_script rc=0
  tmp_script="$(mktemp)" || die "创建临时文件失败"
  case "$region" in
    global)
      if ! download_script "$tmp_script" "https://get.docker.com"; then
        rm -f "$tmp_script"
        die "下载 get.docker.com 失败（大陆网络常出现连接重置，可改用: foxvps docker --region cn）"
      fi
      sh "$tmp_script" || rc=$?
      rm -f "$tmp_script"
      [ "$rc" -eq 0 ] || die "Docker 安装失败（退出码 ${rc}）"
      ;;
    cn)
      if ! download_script "$tmp_script" "https://linuxmirrors.cn/docker.sh"; then
        rm -f "$tmp_script"
        die "下载 https://linuxmirrors.cn/docker.sh 失败"
      fi
      if [ "$yes" -eq 1 ]; then
        bash "$tmp_script" \
          --source mirrors.aliyun.com/docker-ce \
          --source-registry docker.1ms.run \
          --protocol https \
          --use-intranet-source false \
          --install-latest true \
          --close-firewall false \
          --ignore-backup-tips || rc=$?
      else
        bash "$tmp_script" --close-firewall false || rc=$?
      fi
      rm -f "$tmp_script"
      [ "$rc" -eq 0 ] || die "LinuxMirrors 安装失败（退出码 ${rc}）"
      ;;
    aliyun)
      if ! download_script "$tmp_script" "https://get.docker.com"; then
        rm -f "$tmp_script"
        die "下载 get.docker.com 失败（大陆网络常出现连接重置，可改用: foxvps docker --region cn）"
      fi
      sh "$tmp_script" --mirror Aliyun || rc=$?
      rm -f "$tmp_script"
      [ "$rc" -eq 0 ] || die "Docker 安装失败（退出码 ${rc}）"
      ;;
    *)
      rm -f "$tmp_script"
      die "--region 仅支持 auto / global / cn / aliyun"
      ;;
  esac

  systemctl enable docker --now >/dev/null 2>&1 || true
  docker compose version || true
  warn "Docker 映射端口会绕过 UFW。内部数据库或后台请绑定 -p 127.0.0.1:端口:端口"
}

# ── 12. tools（外部验机 / tcpfit）───────────────────────────────────────────
cmd_tools() {
  local name=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) shift ;;
      *) name="$1"; shift ;;
    esac
  done

  local tmp_script rc=0
  case "$name" in
    bench)
      info "来源: https://github.com/teddysun/across (bench.sh)"
      tmp_script="$(mktemp)" || die "创建临时文件失败"
      if ! download_script "$tmp_script" "https://raw.githubusercontent.com/teddysun/across/master/bench.sh"; then
        rm -f "$tmp_script"
        die "下载 bench.sh 失败"
      fi
      bash "$tmp_script" || rc=$?
      rm -f "$tmp_script"
      return "$rc"
      ;;
    nexttrace)
      info "来源: https://github.com/nxtrace/NTrace-core"
      tmp_script="$(mktemp)" || die "创建临时文件失败"
      if ! download_script "$tmp_script" \
        "https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh" \
        "https://nxtrace.org/nt"; then
        rm -f "$tmp_script"
        die "下载 NextTrace 安装脚本失败"
      fi
      sh "$tmp_script" || rc=$?
      rm -f "$tmp_script"
      if [ "$rc" -ne 0 ]; then
        warn "NextTrace 安装未完成（大陆网络拉取 GitHub Releases 二进制较慢或超时时可稍后重试）"
        return "$rc"
      fi
      info "回程示例: nexttrace 101.227.255.45 | nexttrace 202.106.0.20 | nexttrace 211.136.192.6"
      ;;
    nodequality)
      info "来源: https://run.NodeQuality.com（公开结果前记得遮挡 IP 和主机名）"
      tmp_script="$(mktemp)" || die "创建临时文件失败"
      if ! download_script "$tmp_script" "https://run.NodeQuality.com"; then
        rm -f "$tmp_script"
        die "下载 NodeQuality 入口脚本失败"
      fi
      bash "$tmp_script" || rc=$?
      rm -f "$tmp_script"
      if mount 2>/dev/null | grep -q nodequality; then
        warn "检测到未卸载的 nodequality 挂载目录，请先重启 VPS 再清理 .nodequality* 目录"
        return 1
      elif [ "$rc" -ne 0 ]; then
        info "NodeQuality 已结束（退出码 ${rc}；上游脚本收尾 post_cleanup 默认返回 1，若已完成且挂载已清空可忽略）"
      fi
      ;;
    *)
      die "可用工具: bench / nexttrace / nodequality"
      ;;
  esac
}

# ── 12b. mirror（可选：自研切换 / 还原系统 APT 软件源）──────────────────────
apt_https_ready() {
  [ -s /etc/ssl/certs/ca-certificates.crt ]
}

save_apt_state_to_dir() {
  local dir="$1" f base
  mkdir -p "$dir"
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/ubuntu.sources; do
    base="$(basename "$f")"
    rm -f "${dir}/${base}" "${dir}/${base}.absent"
    if [ -f "$f" ]; then
      cp -a "$f" "${dir}/${base}"
    else
      : > "${dir}/${base}.absent"
    fi
  done
}

restore_apt_from_dir() {
  local dir="$1" f base
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/ubuntu.sources; do
    base="$(basename "$f")"
    if [ -f "${dir}/${base}" ]; then
      mkdir -p "$(dirname "$f")"
      cp -a "${dir}/${base}" "$f"
    elif [ -f "${dir}/${base}.absent" ]; then
      rm -f "$f"
    fi
  done
}

backup_apt_orig_once() {
  [ -f "$APT_OWNED" ] && return 0
  take_snapshot
  save_apt_state_to_dir "$APT_BACKUP_DIR"
  mkdir -p "$STATE_DIR"
  : > "$APT_OWNED"
}

mirror_label() {
  case "$1" in
    official) echo "官方源" ;;
    aliyun)   echo "阿里云" ;;
    tuna)     echo "清华 TUNA" ;;
    ustc)     echo "中科大 USTC" ;;
    tencent)  echo "腾讯云" ;;
    *)        echo "$1" ;;
  esac
}

write_apt_sources() {
  local os_id="$1" codename="$2" arch="$3" mirror_key="$4" scheme="$5"
  local main_uri="" sec_uri="" comps="" signed_by="" target_deb822=""
  local ubuntu_path="ubuntu" host=""

  if [ "$os_id" = "debian" ]; then
    case "$mirror_key" in
      official) main_uri="${scheme}://deb.debian.org/debian"; sec_uri="${scheme}://deb.debian.org/debian-security" ;;
      aliyun)   main_uri="${scheme}://mirrors.aliyun.com/debian"; sec_uri="${scheme}://mirrors.aliyun.com/debian-security" ;;
      tuna)     main_uri="${scheme}://mirrors.tuna.tsinghua.edu.cn/debian"; sec_uri="${scheme}://mirrors.tuna.tsinghua.edu.cn/debian-security" ;;
      ustc)     main_uri="${scheme}://mirrors.ustc.edu.cn/debian"; sec_uri="${scheme}://mirrors.ustc.edu.cn/debian-security" ;;
      tencent)  main_uri="${scheme}://mirrors.cloud.tencent.com/debian"; sec_uri="${scheme}://mirrors.cloud.tencent.com/debian-security" ;;
      *) die "不支持的镜像源: ${mirror_key}" ;;
    esac
    case "$codename" in
      buster|bullseye) comps="main contrib non-free" ;;
      *)               comps="main contrib non-free non-free-firmware" ;;
    esac
    [ -f /usr/share/keyrings/debian-archive-keyring.gpg ] && signed_by="/usr/share/keyrings/debian-archive-keyring.gpg"
    [ -f /etc/apt/sources.list.d/debian.sources ] && target_deb822="/etc/apt/sources.list.d/debian.sources"
  elif [ "$os_id" = "ubuntu" ]; then
    case "$arch" in
      amd64|i386) ubuntu_path="ubuntu" ;;
      *)          ubuntu_path="ubuntu-ports" ;;
    esac
    case "$mirror_key" in
      official)
        if [ "$ubuntu_path" = "ubuntu" ]; then
          main_uri="${scheme}://archive.ubuntu.com/ubuntu"
          sec_uri="${scheme}://security.ubuntu.com/ubuntu"
        else
          main_uri="http://ports.ubuntu.com/ubuntu-ports"
          sec_uri="http://ports.ubuntu.com/ubuntu-ports"
        fi
        ;;
      aliyun)  host="mirrors.aliyun.com" ;;
      tuna)    host="mirrors.tuna.tsinghua.edu.cn" ;;
      ustc)    host="mirrors.ustc.edu.cn" ;;
      tencent) host="mirrors.cloud.tencent.com" ;;
      *) die "不支持的镜像源: ${mirror_key}" ;;
    esac
    if [ -n "$host" ]; then
      main_uri="${scheme}://${host}/${ubuntu_path}"
      sec_uri="${scheme}://${host}/${ubuntu_path}"
    fi
    comps="main restricted universe multiverse"
    [ -f /usr/share/keyrings/ubuntu-archive-keyring.gpg ] && signed_by="/usr/share/keyrings/ubuntu-archive-keyring.gpg"
    [ -f /etc/apt/sources.list.d/ubuntu.sources ] && target_deb822="/etc/apt/sources.list.d/ubuntu.sources"
  else
    die "仅支持 Debian / Ubuntu 切换软件源（当前: ${os_id}）"
  fi

  if [ -n "$target_deb822" ]; then
    {
      printf '# Managed by Foxvps mirror (%s)\n' "$mirror_key"
      printf 'Types: deb\n'
      printf 'URIs: %s\n' "$main_uri"
      printf 'Suites: %s %s-updates %s-backports\n' "$codename" "$codename" "$codename"
      printf 'Components: %s\n' "$comps"
      [ -n "$signed_by" ] && printf 'Signed-By: %s\n' "$signed_by"
      printf '\n'
      printf 'Types: deb\n'
      printf 'URIs: %s\n' "$sec_uri"
      printf 'Suites: %s-security\n' "$codename"
      printf 'Components: %s\n' "$comps"
      [ -n "$signed_by" ] && printf 'Signed-By: %s\n' "$signed_by"
    } > "$target_deb822"
    if [ -f /etc/apt/sources.list ] && grep -qE '^[[:space:]]*deb(-src)?[[:space:]]' /etc/apt/sources.list 2>/dev/null; then
      printf '# Managed by Foxvps mirror: 已统一迁移至 %s\n' "$target_deb822" > /etc/apt/sources.list
    fi
  else
    cat > /etc/apt/sources.list << EOF
# Managed by Foxvps mirror (${mirror_key})
deb ${main_uri} ${codename} ${comps}
deb ${main_uri} ${codename}-updates ${comps}
deb ${main_uri} ${codename}-backports ${comps}
deb ${sec_uri} ${codename}-security ${comps}
EOF
  fi
}

cmd_mirror() {
  local target="" use_http=0 yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      official|aliyun|tuna|ustc|tencent|restore|status)
        [ -z "$target" ] && { target="$1"; shift; } || die "重复参数: $1" ;;
      --http) use_http=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1（可选: official / aliyun / tuna / ustc / tencent / restore / status [--http] [--yes]）" ;;
    esac
  done

  local os_id codename arch fmt="sources.list"
  os_id="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}" || true)"
  codename="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}" || true)"
  arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  if [ "$os_id" = "debian" ] && [ -f /etc/apt/sources.list.d/debian.sources ]; then
    fmt="DEB822 (/etc/apt/sources.list.d/debian.sources)"
  elif [ "$os_id" = "ubuntu" ] && [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    fmt="DEB822 (/etc/apt/sources.list.d/ubuntu.sources)"
  fi

  if [ -z "$target" ]; then
    if [ -t 0 ]; then
      printf '\n--- 切换系统软件源（%s %s / %s）---\n' "$os_id" "$codename" "$arch"
      printf '  当前源: %s（格式: %s）\n' "$(detect_apt_mirror_summary)" "$fmt"
      printf '  1. 阿里云   (mirrors.aliyun.com)\n'
      printf '  2. 清华 TUNA (mirrors.tuna.tsinghua.edu.cn)\n'
      printf '  3. 中科大 USTC (mirrors.ustc.edu.cn)\n'
      printf '  4. 腾讯云   (mirrors.cloud.tencent.com)\n'
      printf '  5. 官方源   (Debian/Ubuntu 官方 CDN)\n'
      printf '  6. 还原原始软件源\n'
      printf '  0. 返回\n'
      local c
      read -r -p "请选择: " c || return 0
      case "$c" in
        1) target="aliyun" ;;
        2) target="tuna" ;;
        3) target="ustc" ;;
        4) target="tencent" ;;
        5) target="official" ;;
        6) target="restore" ;;
        0|q|Q|"") return 0 ;;
        *) die "无效选项: ${c}" ;;
      esac
    else
      target="status"
    fi
  fi

  if [ "$target" = "status" ]; then
    printf '%s=== 系统软件源状态（只读）===%s\n' "$_c_bold" "$_c_reset"
    printf '  发行版/代号:  %s / %s (%s)\n' "${os_id:-unknown}" "${codename:-unknown}" "$arch"
    printf '  配置格式:     %s\n' "$fmt"
    printf '  当前源域名:   %s\n' "$(detect_apt_mirror_summary)"
    if [ -f "$APT_OWNED" ] && [ -d "$APT_BACKUP_DIR" ]; then
      printf '  Foxvps 备份:  有（%s，可执行 foxvps mirror restore 还原）\n' "$APT_BACKUP_DIR"
    else
      printf '  Foxvps 备份:  无（尚未改动系统软件源）\n'
    fi
    return 0
  fi

  need_root; need_apt; take_lock

  if [ "$target" = "restore" ]; then
    [ -f "$APT_OWNED" ] && [ -d "$APT_BACKUP_DIR" ] || die "未检测到 Foxvps 切换前的软件源备份"
    restore_apt_from_dir "$APT_BACKUP_DIR"
    rm -rf "$APT_BACKUP_DIR" "$APT_OWNED"
    APT_UPDATED=0
    apt_update_once || true
    ok "已还原原始系统软件源"
    return 0
  fi

  case "$os_id" in
    debian|ubuntu) ;;
    *) die "仅支持 Debian / Ubuntu 切换软件源（当前: ${os_id:-unknown}）" ;;
  esac
  [ -n "$codename" ] || die "无法从 /etc/os-release 识别 VERSION_CODENAME"

  local scheme="https" label tmp_prev was_owned=0
  if [ "$use_http" -eq 1 ] || ! apt_https_ready; then
    scheme="http"
  fi
  label="$(mirror_label "$target")"

  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    confirm "将系统软件源切换为 ${label}（${scheme}，保留第三方源如 docker.sources），是否继续？" y || die "已取消"
  fi

  [ -f "$APT_OWNED" ] && was_owned=1
  tmp_prev="$(mktemp -d)" || die "创建临时备份目录失败"
  save_apt_state_to_dir "$tmp_prev"
  backup_apt_orig_once
  write_apt_sources "$os_id" "$codename" "$arch" "$target" "$scheme"

  info "正在使用新源校验 apt-get update..."
  if DEBIAN_FRONTEND=noninteractive apt-get update -qq; then
    rm -rf "$tmp_prev"
    APT_UPDATED=1
    ok "已切换系统软件源为 ${label}（${scheme}），apt-get update 校验通过"
  else
    restore_apt_from_dir "$tmp_prev"
    if [ "$was_owned" -eq 0 ]; then
      rm -rf "$APT_BACKUP_DIR" "$APT_OWNED"
    fi
    rm -rf "$tmp_prev"
    die "切换为 ${label} 后 apt-get update 校验失败，已自动还原原软件源"
  fi
}

# ── 13. rollback / install / uninstall ──────────────────────────────────────
cmd_rollback() {
  need_root; take_lock
  local purge_swap=0 include_ssh=0 yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --purge-swap) purge_swap=1; shift ;;
      --include-ssh) include_ssh=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    warn "将移除 Foxvps 写入的 BBR/TCP/ZRAM/日志/Fail2ban 配置（默认保留 SSH 端口与 Swap 文件）"
    confirm "确认执行回滚？" n || die "已取消"
  fi

  rm -f "$SYSCTL_BBR" "$SYSCTL_TCP"
  if [ -f "$ZRAM_OWNED" ]; then cmd_zram --off || true
  elif [ -f "$SYSCTL_MEM" ]; then rm -f "$SYSCTL_MEM"
  fi

  if [ "$purge_swap" -eq 1 ] && [ -f "$SWAP_OWNED" ]; then cmd_swap --off || true
  elif [ -f "$SWAP_OWNED" ]; then info "已保留 Foxvps 创建的 /swapfile（如需一并删除请加 --purge-swap）"
  fi

  if [ -f "$JOURNAL_BACKUP" ]; then
    cp -a "$JOURNAL_BACKUP" "$JOURNAL_CONF"
    rm -f "$JOURNAL_BACKUP" "$JOURNAL_OWNED"
    systemctl restart systemd-journald 2>/dev/null || true
  elif [ -f "$JOURNAL_OWNED" ]; then
    rm -f "$JOURNAL_CONF" "$JOURNAL_OWNED"
    systemctl restart systemd-journald 2>/dev/null || true
  fi

  if [ -f "$F2B_BACKUP" ]; then
    cp -a "$F2B_BACKUP" "$F2B_CONF"
    rm -f "$F2B_BACKUP" "$F2B_OWNED"
    systemctl is-active --quiet fail2ban 2>/dev/null && systemctl restart fail2ban 2>/dev/null || true
  elif [ -f "$F2B_OWNED" ]; then
    rm -f "$F2B_CONF" "$F2B_OWNED"
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
      if [ -f /var/log/auth.log ]; then
        systemctl restart fail2ban 2>/dev/null || true
      else
        systemctl stop fail2ban 2>/dev/null || true
        info "已停止 fail2ban（移除 ${F2B_CONF} 后系统无 /var/log/auth.log，保留默认配置重启会报错）"
      fi
    fi
  fi

  if [ -f "$APT_OWNED" ] && [ -d "$APT_BACKUP_DIR" ]; then
    restore_apt_from_dir "$APT_BACKUP_DIR"
    rm -rf "$APT_BACKUP_DIR" "$APT_OWNED"
    info "已还原原始系统软件源"
  fi

  if [ "$include_ssh" -eq 1 ]; then
    rm -f "$SSH_PORT_CONF" "$SSH_AUTH_CONF"
    mkdir -p /run/sshd 2>/dev/null || true
    sshd -t 2>/dev/null && restart_ssh_daemon || true
  fi

  sysctl --system >/dev/null 2>&1 || true

  if [ -f "$SNAPSHOT" ]; then
    # shellcheck disable=SC1090
    source "$SNAPSHOT"
    if [ -f "$UFW_OWNED" ] && [ "${UFW_WAS_ACTIVE:-1}" -eq 0 ] && command -v ufw >/dev/null 2>&1; then
      ufw --force disable >/dev/null 2>&1 || true
      rm -f "$UFW_OWNED"
      info "已关闭由 Foxvps 开启的 UFW 防火墙"
    fi
    if [ -n "${TIMEZONE:-}" ] && command -v timedatectl >/dev/null 2>&1; then
      local cur_tz
      cur_tz="$(timedatectl show -p Timezone --value 2>/dev/null || echo "")"
      if [ "$cur_tz" != "$TIMEZONE" ]; then
        timedatectl set-timezone "$TIMEZONE" 2>/dev/null || true
        info "已恢复时区为 ${TIMEZONE}"
      fi
    fi
    local rkey safe_rkey rval
    for rkey in "${SNAPSHOT_SYSCTL_KEYS[@]}"; do
      safe_rkey="${rkey//./_}"
      safe_rkey="${safe_rkey//-/_}"
      safe_rkey="SYSCTL_${safe_rkey}"
      rval="${!safe_rkey:-}"
      [ -n "$rval" ] && sysctl -qw "${rkey}=${rval}" 2>/dev/null || true
    done
    if [ -n "${DEFAULT_IFACE:-}" ] && [ -n "${ROOT_QDISC:-}" ] && command -v tc >/dev/null 2>&1; then
      tc qdisc replace dev "$DEFAULT_IFACE" root "$ROOT_QDISC" 2>/dev/null || true
    fi
  fi
  ok "回滚完成"
}

cmd_install() {
  need_root
  local src="${BASH_SOURCE[0]:-$0}"
  if [ -f "$src" ] && [ -r "$src" ] && [[ "$src" != /dev/fd/* ]]; then
    install -m 755 "$src" "$INSTALL_BIN"
  else
    curl -fsSL --retry 2 --connect-timeout 15 --max-time 60 "$REPO_RAW_URL" -o "$INSTALL_BIN" || die "下载 ${REPO_RAW_URL} 失败"
    chmod 755 "$INSTALL_BIN"
  fi
  ok "已安装到 ${INSTALL_BIN}，后续直接运行 foxvps 即可"
}

cmd_uninstall() {
  need_root
  local yes=0
  [ "${1:-}" = "--yes" ] || [ "${1:-}" = "-y" ] && yes=1
  if [ "$yes" -eq 0 ] && [ -t 0 ]; then
    confirm "卸载前是否先执行回滚（保留 SSH 和 Swap）？" n && cmd_rollback --yes
  fi
  rm -f "$INSTALL_BIN"
  ok "已移除 ${INSTALL_BIN}（快照目录 ${STATE_DIR} 已保留，如需清理可手动删除）"
}

# ── 精简子菜单与主菜单（7 项）───────────────────────────────────────────────
pause_key() {
  printf '\n'
  read -r -p "按回车返回..." _ || true
}

menu_security() {
  while true; do
    printf '\n--- 安全与 SSH ---\n'
    printf '  1. 开启 UFW 防火墙（自动先放行 SSH 端口 %s）\n' "$(detect_ssh_ports)"
    printf '  2. 修改 SSH 端口（NAT 机跳过）\n'
    printf '  3. 配置 Fail2ban 防爆破（自动识别端口与防火墙）\n'
    printf '  4. 导入 SSH 公钥 / 关闭密码登录（可选）\n'
    printf '  0. 返回\n'
    local c
    read -r -p "请选择: " c || return 0
    case "$c" in
      1)
         local ep=""
         read -r -p "额外放行 TCP 端口（如 80,443；回车仅放行 SSH）: " ep || true
         if [ -n "$ep" ]; then (cmd_ufw --ports "$ep" --yes) || true; else (cmd_ufw --yes) || true; fi
         pause_key ;;
      2) (cmd_ssh_port) || true; pause_key ;;
      3) (cmd_fail2ban --port auto) || true; pause_key ;;
      4)
         local pk=""
         read -r -p "粘贴公钥整行内容（回车跳过导入）: " pk || true
         if [ -n "$pk" ]; then
           if confirm "导入后同时关闭密码登录？" n; then (cmd_ssh_key --pubkey "$pk" --disable-password) || true
           else (cmd_ssh_key --pubkey "$pk") || true; fi
         elif confirm "直接关闭密码登录（需已有 authorized_keys）？" n; then
           (cmd_ssh_key --disable-password) || true
         fi
         pause_key ;;
      0|q|Q) return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

menu_memory() {
  local plan
  plan="$(recommend_memory_plan)"
  printf '\n--- 内存优化（当前 Swap: %s | 自动推荐: %s）---\n' "$(short_swap_status)" "$plan"
  printf '  1. 按推荐自动配置\n'
  printf '  2. 开启 ZRAM（zstd，ram/2）\n'
  printf '  3. 创建传统 SWAP（默认 2G）\n'
  printf '  4. 关闭并清理 Foxvps 配置的 ZRAM / SWAP\n'
  printf '  0. 返回\n'
  local c
  read -r -p "请选择: " c || return 0
  case "$c" in
    1)
       case "$plan" in
         zram)    (cmd_zram) || true ;;
         swap:1G) (cmd_swap --size 1G) || true ;;
         swap:2G) (cmd_swap --size 2G) || true ;;
         *) info "无需或不支持自动配置（${plan}）" ;;
       esac
       pause_key ;;
    2) (cmd_zram) || true; pause_key ;;
    3)
       local sz=""
       read -r -p "SWAP 大小（默认 2G，可选 512M/1G/2G/4G）: " sz || true
       (cmd_swap --size "${sz:-2G}") || true
       pause_key ;;
    4)
       [ -f "$ZRAM_OWNED" ] && { (cmd_zram --off) || true; }
       [ -f "$SWAP_OWNED" ] && { (cmd_swap --off) || true; }
       [ ! -f "$ZRAM_OWNED" ] && [ ! -f "$SWAP_OWNED" ] && info "未检测到 Foxvps 创建的 ZRAM 或 SWAP"
       pause_key ;;
    0|q|Q) return 0 ;;
    *) warn "无效选项: ${c}" ;;
  esac
}

menu_network() {
  printf '\n--- 网络与 TCP 调优 ---\n'
  printf '  1. 开启原生 BBR + fq（基础稳妥，推荐）\n'
  printf '  2. 自动检测并推导 TCP 调优（免手动填参数，按网卡与内存自动算）\n'
  printf '  3. 移除 Foxvps TCP 调优参数\n'
  printf '  0. 返回\n'
  local c
  read -r -p "请选择: " c || return 0
  case "$c" in
    1) (cmd_bbr) || true; pause_key ;;
    2) (cmd_tcp) || true; pause_key ;;
    3) (cmd_tcp --off) || true; pause_key ;;
    0|q|Q) return 0 ;;
    *) warn "无效选项: ${c}" ;;
  esac
}

menu_tools() {
  printf '\n--- 网络与性能测试（调用官方活跃工具）---\n'
  printf '  1. Bench.sh（快速看硬件与测速，1-3 分钟）\n'
  printf '  2. NextTrace（安装并查三网回程）\n'
  printf '  3. NodeQuality（综合体检，15-20 分钟）\n'
  printf '  0. 返回\n'
  local c
  read -r -p "请选择: " c || return 0
  case "$c" in
    1) (cmd_tools bench) || true; pause_key ;;
    2) (cmd_tools nexttrace) || true; pause_key ;;
    3) (cmd_tools nodequality) || true; pause_key ;;
    0|q|Q) return 0 ;;
    *) warn "无效选项: ${c}" ;;
  esac
}

menu_manage() {
  printf '\n--- 详情、换源与回滚 ---\n'
  printf '  1. 查看完整机器画像与托管文件\n'
  printf '  2. 切换 / 还原系统软件源（官方 / 阿里云 / 清华 / 中科大 / 腾讯）\n'
  printf '  3. 限制系统日志（10G 以内小硬盘可选）\n'
  printf '  4. 回滚配置（默认保留 SSH 和 Swap）\n'
  printf '  5. 卸载 foxvps 命令\n'
  printf '  0. 返回\n'
  local c
  read -r -p "请选择: " c || return 0
  case "$c" in
    1) cmd_status; pause_key ;;
    2) (cmd_mirror) || true; pause_key ;;
    3) (cmd_journal) || true; pause_key ;;
    4) (cmd_rollback) || true; pause_key ;;
    5) (cmd_uninstall) || true; exit 0 ;;
    0|q|Q) return 0 ;;
    *) warn "无效选项: ${c}" ;;
  esac
}

menu_loop() {
  need_root
  self_install_quiet
  while true; do
    print_compact_header
    printf '  1. 一键初始化        自动检测配置并一次跑完（推荐）\n'
    printf '  2. 安全与 SSH        UFW / 改 SSH 端口 / Fail2ban / 密钥\n'
    printf '  3. 内存优化          自动推荐 ZRAM 或 SWAP / 关闭清理\n'
    printf '  4. 网络与 TCP 调优   原生 BBR+fq / 自动推导 TCP 参数 / 移除调优\n'
    printf '  5. 安装 Docker       自动识别国内或海外源\n'
    printf '  6. 网络与性能测试    Bench.sh / NextTrace / NodeQuality\n'
    printf '%s-----------------------------------------------%s\n' "$_c_bold" "$_c_reset"
    printf '  7. 详情、换源与回滚    状态 / 换系统源 / 日志 / 回滚 / 卸载\n'
    printf '  0. 退出\n'
    printf '%s===============================================%s\n' "$_c_bold" "$_c_reset"
    local choice
    if ! read -r -p "请输入编号: " choice; then
      printf '\n'
      exit 0
    fi
    case "$choice" in
      1) (cmd_auto) || true; pause_key ;;
      2) menu_security ;;
      3) menu_memory ;;
      4) menu_network ;;
      5) (cmd_docker --region auto) || true; pause_key ;;
      6) menu_tools ;;
      7) menu_manage ;;
      0|q|Q) exit 0 ;;
      *) warn "无效选项: ${choice}" ;;
    esac
  done
}

usage() {
  cat << EOF
Foxvps v${VERSION} — 2027 Linux VPS 自动检测与一键配置脚本
适用系统: Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS

用法:
  foxvps                                交互式菜单（7 项精简菜单，首次自动安装全局命令）
  foxvps auto [--skip-upgrade] [--yes]  自动检测并一键初始化（只确认一次）
  foxvps detect                         只读机器画像
  foxvps status                         只读状态与托管文件清单
  foxvps init [--profile minimal|tools] [--tz Asia/Shanghai] [--skip-upgrade]
  foxvps journal [--max 200M] [--file 50M] | --off
  foxvps ufw [--ports 80,443] [--yes]
  foxvps ssh-port <PORT> [--yes]
  foxvps ssh-key [--pubkey "<KEY>"] [--disable-password] [--yes]
  foxvps fail2ban [--port auto|<PORT>] [--maxretry 3] [--findtime 10m] [--bantime 24h]
  foxvps zram [--size auto|<MB>] [--algo zstd] | --off
  foxvps swap [--size 2G] [--swappiness 10] | --off
  foxvps bbr
  foxvps tcp [--bw <Mbps>] [--rtt <ms>] [--role auto|proxy|mixed|bulk] [--dry-run] [--yes] | --off
  foxvps mirror [official|aliyun|tuna|ustc|tencent|restore|status] [--http] [--yes]
  foxvps docker [--region auto|global|cn|aliyun] [--yes]
  foxvps tools [bench|nexttrace|nodequality]
  foxvps rollback [--purge-swap] [--include-ssh] [--yes]
  foxvps install / uninstall [--yes]
  foxvps help | --version
EOF
}

main() {
  local cmd="${1:-}"
  if [ -z "$cmd" ]; then
    [ -t 0 ] && menu_loop || usage
    return 0
  fi
  shift || true
  case "$cmd" in
    menu)      menu_loop ;;
    auto)      cmd_auto "$@" ;;
    detect)    cmd_detect "$@" ;;
    status)    cmd_status "$@" ;;
    init)      cmd_init "$@" ;;
    journal)   cmd_journal "$@" ;;
    ufw)       cmd_ufw "$@" ;;
    ssh-port)  cmd_ssh_port "$@" ;;
    ssh-key)   cmd_ssh_key "$@" ;;
    fail2ban)  cmd_fail2ban "$@" ;;
    zram)      cmd_zram "$@" ;;
    swap)      cmd_swap "$@" ;;
    bbr)       cmd_bbr "$@" ;;
    tcp)       cmd_tcp "$@" ;;
    mirror)    cmd_mirror "$@" ;;
    docker)    cmd_docker "$@" ;;
    tools)     cmd_tools "$@" ;;
    rollback)  cmd_rollback "$@" ;;
    install)   cmd_install "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help|-h|--help) usage ;;
    --version|-v) echo "foxvps ${VERSION}" ;;
    *) die "未知子命令: ${cmd}（运行 foxvps help 查看用法）" ;;
  esac
}

main "$@"

#!/usr/bin/env bash
# Foxvps v3.0.0 — Debian / Ubuntu VPS 一键初始化与加固
# 适用系统：Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS
# 仓库地址：https://github.com/Foxmori-Official/Foxvps
# 开源协议：GNU AGPL-3.0-or-later（SPDX-License-Identifier: AGPL-3.0-or-later）
# Copyright (C) 2027 狐森 Foxmori (Foxmori-Official)
#
# 本机配置只调用系统自带工具，不拉第三方脚本（docker / tools 子命令除外，执行前会确认）。
# 改动写入带归属标记的托管文件，首次改动前保存基线快照，可用 foxvps rollback 撤销。

set -uo pipefail
umask 022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
if [ -n "${LC_ALL:-}" ]; then
  export LC_CTYPE="${LC_CTYPE:-$LC_ALL}"
  unset LC_ALL
fi
export LC_MESSAGES=C
export LC_COLLATE=C

VERSION="3.0.0"
REPO_RAW_URL="https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh"
REPO_TAG_URL="https://raw.githubusercontent.com/Foxmori-Official/Foxvps/refs/tags/v${VERSION}/foxvps.sh"
INSTALL_BIN="/usr/local/bin/foxvps"
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
APT_NET_OPTS=(-o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 -o Acquire::Retries=1)

STATE_DIR="/var/lib/foxvps"
MANAGED_DIR="${STATE_DIR}/managed"
SNAPSHOT="${STATE_DIR}/baseline.snapshot"
LEGACY_BACKUP_DIR="${STATE_DIR}/backups"
LOCK_FILE="/run/foxvps.lock"
LOCK_HELD=0

# 托管文件（99-zz- 晚于 99-sysctl.conf；00- 早于 50-cloud-init.conf；zz- 晚于其他 socket drop-in）
SYSCTL_BBR="/etc/sysctl.d/99-zz-foxvps-bbr.conf"
SYSCTL_TCP="/etc/sysctl.d/99-zz-foxvps-tcp.conf"
SYSCTL_MEM="/etc/sysctl.d/99-zz-foxvps-memory.conf"
ZRAM_CONF="/etc/systemd/zram-generator.conf"
JOURNAL_CONF="/etc/systemd/journald.conf.d/99-foxvps.conf"
SSH_PORT_CONF="/etc/ssh/sshd_config.d/00-foxvps-port.conf"
SSH_AUTH_CONF="/etc/ssh/sshd_config.d/00-foxvps-auth.conf"
SSH_SOCKET_DROPIN="/etc/systemd/system/ssh.socket.d/zz-foxvps-port.conf"
SSH_SOCKET_DROPIN_LEGACY="/etc/systemd/system/ssh.socket.d/99-foxvps-port.conf"
F2B_CONF="/etc/fail2ban/jail.d/99-foxvps.local"
UFW_DEFAULT_CONF="/etc/default/ufw"
GAI_CONF="/etc/gai.conf"
GAI_BEGIN="# >>> foxvps-ipv4-first >>>"
GAI_END="# <<< foxvps-ipv4-first <<<"
SWAPFILE="/swapfile"
HOSTS_MARK="# foxvps"

SNAPSHOT_SYSCTL_KEYS=(net.ipv4.tcp_congestion_control net.core.default_qdisc vm.swappiness vm.page-cluster)
REVERT_SECS=120
BASE_TOOLS=(sudo curl wget ca-certificates ufw nano htop tmux)

# ── 界面：配色、符号、宽度 ────────────────────────────────────────────────
WIDTH=66
UI_COLOR="none"
UI_GLYPH="utf8"

fx_init_ui() {
  local n
  UI_COLOR="none"
  if [ -z "${NO_COLOR:-}" ] && [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ]; then
    case "${COLORTERM:-}" in
      truecolor|24bit) UI_COLOR="truecolor" ;;
      *)
        case "${TERM:-}" in
          *256color*) UI_COLOR="256" ;;
          *)
            n="$(tput colors 2>/dev/null || echo 8)"
            [[ "$n" =~ ^[0-9]+$ ]] || n=8
            if [ "$n" -ge 256 ]; then UI_COLOR="256"; else UI_COLOR="16"; fi
            ;;
        esac
        ;;
    esac
  fi
  C_R=$'\033[0m'; C_B=$'\033[1m'
  case "$UI_COLOR" in
    truecolor)
      C_FOX=$'\033[38;2;214;148;88m';  C_OK=$'\033[38;2;95;175;135m'
      C_INFO=$'\033[38;2;95;175;175m'; C_WARN=$'\033[38;2;177;133;78m'
      C_ERR=$'\033[38;2;215;95;95m';   C_DIM=$'\033[38;2;128;128;128m' ;;
    256)
      C_FOX=$'\033[38;5;173m'; C_OK=$'\033[38;5;72m'
      C_INFO=$'\033[38;5;73m'; C_WARN=$'\033[38;5;137m'
      C_ERR=$'\033[38;5;167m'; C_DIM=$'\033[38;5;244m' ;;
    16)
      C_FOX=$'\033[1;33m'; C_OK=$'\033[32m'; C_INFO=$'\033[36m'
      C_WARN=$'\033[33m';  C_ERR=$'\033[31m'; C_DIM=$'\033[2m' ;;
    *)
      C_R=''; C_B=''; C_FOX=''; C_OK=''; C_INFO=''; C_WARN=''; C_ERR=''; C_DIM='' ;;
  esac
  if [ -n "${FOXVPS_ASCII:-}" ]; then
    UI_GLYPH="ascii"
    G_TL='+'; G_ML='+'; G_BL='+'; G_H='-'; G_V='|'; G_DOT='/'; G_TO='->'; G_ARROW='>'
    G_OK='[完成]'; G_WARN='[注意]'; G_ERR='[错误]'; G_INFO='[信息]'; G_SKIP='[跳过]'
    G_YES='ok'; G_NO='--'
  else
    UI_GLYPH="utf8"
    G_TL='╭'; G_ML='├'; G_BL='╰'; G_H='─'; G_V='│'; G_DOT='·'; G_TO='→'; G_ARROW='›'
    G_OK='✓ 完成'; G_WARN='! 注意'; G_ERR='✗ 错误'; G_INFO='· 信息'; G_SKIP='– 跳过'
    G_YES='✓'; G_NO='–'
  fi
}
fx_init_ui

info() { printf '  %s%s%s  %s\n' "$C_INFO" "$G_INFO" "$C_R" "$*"; }
ok()   { printf '  %s%s%s  %s\n' "$C_OK" "$G_OK" "$C_R" "$*"; }
warn() { printf '  %s%s%s  %s\n' "$C_WARN" "$G_WARN" "$C_R" "$*" >&2; }
die()  { printf '  %s%s%s  %s\n' "$C_ERR" "$G_ERR" "$C_R" "$1" >&2; exit "${2:-1}"; }
skip() { printf '  %s%s%s  %s\n' "$C_DIM" "$G_SKIP" "$C_R" "$*"; }

# 显示宽度：按 UTF-8 字节扫描，中日韩文字和全角标点算 2 列（只在 $(...) 子 shell 里调用）
dw() {
  LC_ALL=C
  local s="$1" i=0 n=0 o o2 len
  len=${#s}
  while [ "$i" -lt "$len" ]; do
    printf -v o '%d' "'${s:i:1}"
    [ "$o" -lt 0 ] && o=$(( o + 256 ))
    if [ "$o" -lt 128 ]; then
      n=$(( n + 1 )); i=$(( i + 1 ))
    elif [ "$o" -lt 224 ]; then
      n=$(( n + 1 )); i=$(( i + 2 ))
    elif [ "$o" -lt 240 ]; then
      printf -v o2 '%d' "'${s:i+1:1}"
      [ "$o2" -lt 0 ] && o2=$(( o2 + 256 ))
      if { [ "$o" -ge 227 ] && [ "$o" -le 237 ]; } || { [ "$o" -eq 239 ] && { [ "$o2" -eq 188 ] || [ "$o2" -eq 189 ]; }; }; then
        n=$(( n + 2 ))
      else
        n=$(( n + 1 ))
      fi
      i=$(( i + 3 ))
    else
      n=$(( n + 2 )); i=$(( i + 4 ))
    fi
  done
  printf '%s' "$n"
}

rep() {
  local s="" i=0
  while [ "$i" -lt "$2" ]; do s+="$1"; i=$(( i + 1 )); done
  printf '%s' "$s"
}

# cell 颜色 文本 宽度：上色并按显示宽度补空格
cell() {
  local w pad
  w="$(dw "$2")"
  pad=$(( $3 > w ? $3 - w : 0 ))
  printf '%s%s%s%*s' "$1" "$2" "$C_R" "$pad" ''
}

# 卡片只画左边和上下边，右侧不封口，避免中文和框线在不同终端里错位
box_top() {
  local w; w="$(dw "$1")"
  printf '%s%s%s%s %s%s%s %s%s%s\n' "$C_DIM" "$G_TL" "$G_H" "$C_R" "$C_B" "$1" "$C_R" \
    "$C_DIM" "$(rep "$G_H" $(( WIDTH - w - 4 )))" "$C_R"
}
box_mid() {
  local w; w="$(dw "$1")"
  printf '%s%s%s%s %s%s%s %s%s%s\n' "$C_DIM" "$G_ML" "$G_H" "$C_R" "$C_B" "$1" "$C_R" \
    "$C_DIM" "$(rep "$G_H" $(( WIDTH - w - 4 )))" "$C_R"
}
box_bot()  { printf '%s%s%s%s\n' "$C_DIM" "$G_BL" "$(rep "$G_H" $(( WIDTH - 1 )))" "$C_R"; }
box_line() { printf '%s%s%s %s\n' "$C_DIM" "$G_V" "$C_R" "$1"; }
kv()       { box_line "$(cell "$C_DIM" "$1" "${3:-10}")$2"; }

ok_w()   { printf '%s%s%s' "$C_OK" "$1" "$C_R"; }
warn_w() { printf '%s%s%s' "$C_WARN" "$1" "$C_R"; }
err_w()  { printf '%s%s%s' "$C_ERR" "$1" "$C_R"; }
dim_w()  { printf '%s%s%s' "$C_DIM" "$1" "$C_R"; }
fox_w()  { printf '%s%s%s' "$C_FOX" "$1" "$C_R"; }

# 8×8 像素狐（foxmori-favicon-pixel.svg：深松 #263b31、狐橘 #ee995a、奶油 #ffedd2），半块字符压成 3 行
pixel_fox_row() {
  local fg_g bg_g fg_o bg_o fg_c bg_c
  if [ "$UI_COLOR" = "truecolor" ]; then
    fg_g=$'\033[38;2;38;59;49m';    bg_g=$'\033[48;2;38;59;49m'
    fg_o=$'\033[38;2;238;153;90m';  bg_o=$'\033[48;2;238;153;90m'
    fg_c=$'\033[38;2;255;237;210m'; bg_c=$'\033[48;2;255;237;210m'
  else
    fg_g=$'\033[38;5;23m';  bg_g=$'\033[48;5;23m'
    fg_o=$'\033[38;5;209m'; bg_o=$'\033[48;5;209m'
    fg_c=$'\033[38;5;230m'; bg_c=$'\033[48;5;230m'
  fi
  case "$1" in
    1) printf '%s%s▀▀%s%s▀▀%s%s▀▀▀▀%s%s▀▀%s%s▀▀%s' \
         "$fg_o" "$bg_o" "$fg_g" "$bg_o" "$fg_g" "$bg_g" "$fg_g" "$bg_o" "$fg_o" "$bg_o" "$C_R" ;;
    2) printf '%s%s▀▀%s%s▀▀%s%s▀▀▀▀%s%s▀▀%s%s▀▀%s' \
         "$fg_o" "$bg_o" "$fg_o" "$bg_g" "$fg_o" "$bg_o" "$fg_o" "$bg_g" "$fg_o" "$bg_o" "$C_R" ;;
    3) printf '%s%s▀▀%s%s▀▀%s%s▀%s%s▀▀%s%s▀%s%s▀▀%s%s▀▀%s' \
         "$fg_c" "$bg_g" "$fg_c" "$bg_c" "$fg_o" "$bg_c" "$fg_o" "$bg_g" "$fg_o" "$bg_c" "$fg_c" "$bg_c" "$fg_c" "$bg_g" "$C_R" ;;
  esac
}

fx_banner() {
  if { [ "$UI_COLOR" = "truecolor" ] || [ "$UI_COLOR" = "256" ]; } && [ "$UI_GLYPH" = "utf8" ]; then
    printf '  %s   %s%sFox%s%s%svps%s %s\n' "$(pixel_fox_row 1)" "$C_B" "$C_FOX" "$C_R" "$C_B" "$C_OK" "$C_R" "$(dim_w "v${VERSION}")"
    printf '  %s   Debian / Ubuntu VPS 初始化与加固\n' "$(pixel_fox_row 2)"
    printf '  %s   %s\n' "$(pixel_fox_row 3)" "$(dim_w "狐森 Foxmori ${G_DOT} foxmori.com")"
  else
    printf '  %sFoxvps%s v%s  Debian / Ubuntu VPS 初始化与加固  %s foxmori.com\n' "$C_B" "$C_R" "$VERSION" "$G_DOT"
  fi
  printf '\n'
}

# ── 通用：权限、锁、确认 ──────────────────────────────────────────────────
need_root() { [ "$(id -u)" -eq 0 ] || die "请以 root 身份运行（普通用户先执行 sudo -i）"; }
need_apt()  { command -v apt-get >/dev/null 2>&1 || die "仅支持基于 Debian / Ubuntu（apt-get）的系统"; }

# 拿到锁之后顺手把旧版 v2 的托管状态迁移到 managed/
take_lock() {
  [ "$LOCK_HELD" -eq 1 ] && return 0
  LOCK_HELD=1
  if command -v flock >/dev/null 2>&1 && { exec 9>"$LOCK_FILE"; } 2>/dev/null; then
    flock -n 9 || die "另一个 foxvps 进程正在运行（锁文件: ${LOCK_FILE}）"
  fi
  [ "$(id -u)" -eq 0 ] && fx_migrate_v2
  return 0
}

confirm() {
  local prompt="$1" default="${2:-n}" ans
  [ -t 0 ] || return 1
  if [ "$default" = "y" ]; then
    read -r -p "  ${prompt} [Y/n] " ans || return 1
    ans="${ans:-y}"
  else
    read -r -p "  ${prompt} [y/N] " ans || return 1
    ans="${ans:-n}"
  fi
  case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

require_confirm() {
  [ "${3:-0}" -eq 1 ] && return 0
  [ -t 0 ] || die "非交互模式执行此操作请显式传入 --yes"
  confirm "$1" "${2:-n}" || die "已取消"
}

# opt_val 选项名 剩余参数个数 值：校验“选项需要参数值”
opt_val() { [ "$2" -ge 2 ] || die "$1 需要参数值"; }

is_valid_port() {
  [[ "${1:-}" =~ ^[0-9]{1,5}$ ]] || return 1
  [ "$(( 10#$1 ))" -ge 1 ] && [ "$(( 10#$1 ))" -le 65535 ]
}

append_line() {
  local file="$1" line="$2"
  [ ! -L "$file" ] || return 1
  if [ -s "$file" ] && [ "$(tail -c 1 "$file" | wc -l | tr -d ' ')" -eq 0 ]; then
    printf '\n%s\n' "$line" >> "$file"
  else
    printf '%s\n' "$line" >> "$file"
  fi
}

# ── 托管注册表 ────────────────────────────────────────────────────────────
# managed/名称.owned 记录目标路径；.orig 是 Foxvps 第一次改动前的原文件；.absent 表示原来没有这个文件。
# 临时文件放在目标同目录、以 .foxvps. 开头，sysctl.d / *.conf 目录都不会读到它。
fx_write_atomic() {
  local target="$1" mode="${2:-644}" dir tmp
  [ ! -L "$target" ] || { warn "拒绝写入符号链接: ${target}"; return 1; }
  dir="$(dirname "$target")"
  mkdir -p "$dir" || return 1
  tmp="$(mktemp "${dir}/.foxvps.XXXXXX")" || return 1
  if cat > "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

fx_restore_file() {
  local src="$1" target="$2" dir tmp
  dir="$(dirname "$target")"
  mkdir -p "$dir" || return 1
  tmp="${dir}/.foxvps.restore.$$"
  if cp -a "$src" "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

fx_owned()   { [ -f "${MANAGED_DIR}/$1.owned" ]; }
fx_mark()    { mkdir -p "$MANAGED_DIR" && printf '%s\n' "${2:--}" > "${MANAGED_DIR}/$1.owned"; }
fx_unmark()  { rm -f "${MANAGED_DIR}/$1.owned" "${MANAGED_DIR}/$1.orig" "${MANAGED_DIR}/$1.absent"; }

# fx_managed_begin 名称 目标：第一次接管时备份原文件（或记下原来不存在）
fx_managed_begin() {
  local m="${MANAGED_DIR}/$1" target="$2"
  [ -f "${m}.owned" ] && return 0
  mkdir -p "$MANAGED_DIR" || return 1
  rm -f "${m}.orig" "${m}.absent"
  if [ -e "$target" ] || [ -L "$target" ]; then
    cp -a "$target" "${m}.orig" || return 1
  else
    : > "${m}.absent" || return 1
  fi
  printf '%s\n' "$target" > "${m}.owned"
}

# fx_managed_write 名称 目标 权限 < 内容
fx_managed_write() {
  fx_managed_begin "$1" "$2" || { warn "备份 $2 失败"; return 1; }
  fx_write_atomic "$2" "${3:-644}"
}

# fx_managed_revert 名称：还原原文件或删除新建文件，再清掉标记
fx_managed_revert() {
  local m="${MANAGED_DIR}/$1" target
  [ -f "${m}.owned" ] || return 0
  target="$(head -n 1 "${m}.owned" 2>/dev/null)"
  case "$target" in /*) ;; *) fx_unmark "$1"; return 0 ;; esac
  if [ -e "${m}.orig" ] || [ -L "${m}.orig" ]; then
    fx_restore_file "${m}.orig" "$target" || { warn "还原 ${target} 失败（备份保留在 ${m}.orig）"; return 1; }
  elif [ -f "${m}.absent" ]; then
    rm -f "$target" || { warn "删除 ${target} 失败"; return 1; }
  fi
  fx_unmark "$1"
}

fx_managed_list() {
  local f
  for f in "$MANAGED_DIR"/*.owned; do
    [ -f "$f" ] || continue
    basename "$f" .owned
  done
}

# 旧版 v2 的 *.owned 和 backups/ 迁移到 managed/，保证升级后 rollback 仍然有效
fx_migrate_v2() {
  [ -d "$STATE_DIR" ] || return 0
  ls "$STATE_DIR"/*.owned >/dev/null 2>&1 || [ -d "$LEGACY_BACKUP_DIR" ] || return 0
  mkdir -p "$MANAGED_DIR" || return 1
  local b="$LEGACY_BACKUP_DIR" spec name target old_owned bak
  for spec in \
    "bbr|${SYSCTL_BBR}|bbr.owned|99-zz-foxvps-bbr.orig" \
    "zram|${ZRAM_CONF}|zram.owned|zram-generator.conf.orig" \
    "journal|${JOURNAL_CONF}|journal.owned|99-foxvps.journal.orig" \
    "f2b|${F2B_CONF}|fail2ban.owned|99-foxvps.f2b.orig" \
    "ssh-port|${SSH_PORT_CONF}|-|00-foxvps-port.orig" \
    "ssh-auth|${SSH_AUTH_CONF}|-|00-foxvps-auth.orig" \
    "ssh-socket|${SSH_SOCKET_DROPIN}|-|ssh-socket-port.orig"; do
    IFS='|' read -r name target old_owned bak <<< "$spec"
    fx_owned "$name" && continue
    if [ -e "${b}/${bak}" ] || [ -L "${b}/${bak}" ]; then
      mv -f "${b}/${bak}" "${MANAGED_DIR}/${name}.orig" && fx_mark "$name" "$target"
    elif [ -e "${b}/${bak}.absent" ]; then
      : > "${MANAGED_DIR}/${name}.absent" && fx_mark "$name" "$target"
    elif [ "$old_owned" != "-" ] && [ -f "${STATE_DIR}/${old_owned}" ]; then
      : > "${MANAGED_DIR}/${name}.absent" && fx_mark "$name" "$target"
    fi
    [ "$old_owned" != "-" ] && rm -f "${STATE_DIR}/${old_owned}"
    rm -f "${b}/${bak}" "${b}/${bak}.absent" "${b}/${bak}.legacy"
  done
  if ! fx_owned mem && { [ -f "${STATE_DIR}/zram.owned" ] || [ -f "${STATE_DIR}/swapfile.owned" ] || [ -e "${b}/99-zz-foxvps-memory.orig" ] || [ -e "${b}/99-zz-foxvps-memory.orig.absent" ] || fx_owned zram; }; then
    if [ -e "${b}/99-zz-foxvps-memory.orig" ] || [ -L "${b}/99-zz-foxvps-memory.orig" ]; then
      mv -f "${b}/99-zz-foxvps-memory.orig" "${MANAGED_DIR}/mem.orig"
    else
      : > "${MANAGED_DIR}/mem.absent"
    fi
    fx_mark mem "$SYSCTL_MEM"
  fi
  rm -f "${b}/99-zz-foxvps-memory.orig" "${b}/99-zz-foxvps-memory.orig.absent"
  [ -f "${STATE_DIR}/swapfile.owned" ] && { fx_mark swapfile "$SWAPFILE"; rm -f "${STATE_DIR}/swapfile.owned"; }
  [ -f "${STATE_DIR}/ufw.owned" ] && { fx_mark ufw; rm -f "${STATE_DIR}/ufw.owned"; }
  [ -f "${STATE_DIR}/init.owned" ] && { fx_mark tz; rm -f "${STATE_DIR}/init.owned"; }
  if [ -f "${STATE_DIR}/apt.owned" ] && [ -d "${b}/apt-orig" ]; then
    rm -rf "${MANAGED_DIR}/apt"
    mv -f "${b}/apt-orig" "${MANAGED_DIR}/apt" && fx_mark apt
    rm -f "${STATE_DIR}/apt.owned"
  fi
  rm -f "${STATE_DIR}/zram.owned" "${STATE_DIR}/apt.owned"
  rmdir "$b" 2>/dev/null || true
  return 0
}

# ── 基线快照 ──────────────────────────────────────────────────────────────
take_snapshot() {
  [ -f "$SNAPSHOT" ] && return 0
  mkdir -p "$STATE_DIR" || die "创建 ${STATE_DIR} 失败"
  local iface key val tmp custom=0 ufw_on=0 f2b_on=0 f2b_en=0
  iface="$(detect_default_iface)"
  iface_has_custom_shaper "$iface" && custom=1
  ufw_is_active && ufw_on=1
  systemctl is-active --quiet fail2ban 2>/dev/null && f2b_on=1
  systemctl is-enabled --quiet fail2ban 2>/dev/null && f2b_en=1
  tmp="$(mktemp "${SNAPSHOT}.XXXXXX")" || die "写入基线快照失败"
  {
    printf 'CREATED_AT=%q\n' "$(date -Is 2>/dev/null || date)"
    printf 'DEFAULT_IFACE=%q\n' "$iface"
    printf 'ROOT_QDISC=%q\n' "$(detect_root_qdisc "$iface")"
    printf 'QDISC_HAS_CUSTOM_SHAPER=%q\n' "$custom"
    printf 'TIMEZONE=%q\n' "$(detect_timezone)"
    printf 'UFW_WAS_ACTIVE=%q\n' "$ufw_on"
    printf 'F2B_WAS_ACTIVE=%q\n' "$f2b_on"
    printf 'F2B_WAS_ENABLED=%q\n' "$f2b_en"
    for key in "${SNAPSHOT_SYSCTL_KEYS[@]}"; do
      val="$(sysctl -n "$key" 2>/dev/null | tr -s '\t ' ' ' || true)"
      key="${key//./_}"
      printf 'SYSCTL_%s=%q\n' "${key//-/_}" "$val"
    done
  } > "$tmp" && mv -f "$tmp" "$SNAPSHOT" || { rm -f "$tmp"; die "写入基线快照失败"; }
  ok "已记录首次改动前的基线快照: ${SNAPSHOT}"
}

# snap_get 键名：读取快照里的值（在子 shell 里 source，避免污染当前变量）
snap_get() {
  [ -f "$SNAPSHOT" ] || return 0
  ( . "$SNAPSHOT" 2>/dev/null; printf '%s' "${!1:-}" )
}

cleanup_snapshot_if_idle() {
  [ -d "$STATE_DIR" ] || return 0
  [ -n "$(fx_managed_list)" ] && return 0
  ls "$STATE_DIR"/*.owned >/dev/null 2>&1 && return 0
  rm -f "$SNAPSHOT"
}

# ── APT ──────────────────────────────────────────────────────────────────
APT_UPDATED=0
apt_update_once() {
  [ "$APT_UPDATED" -eq 1 ] && return 0
  info "刷新软件包清单..."
  local err
  if err="$(LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" update -qq 2>&1 9>&-)"; then
    APT_UPDATED=1
    return 0
  fi
  printf '%s\n' "$err" >&2
  case "$err" in
    *"is not valid yet"*) die "apt-get update 失败：系统时间落后于软件源。请先运行 timedatectl set-ntp true 对时后重试" ;;
    *"is expired"*)       die "apt-get update 失败：软件源的 Release 文件已过期（镜像同步滞后）。可运行 foxvps mirror 换源后重试" ;;
  esac
  die "apt-get update 失败，请检查网络或运行 foxvps mirror 换源"
}

apt_install() {
  apt_update_once
  info "安装软件包: $*"
  LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" install -y "$@" 9>&- \
    || die "安装失败: $*"
}

pkg_installed() { [ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" = "install ok installed" ]; }

# ── 外部脚本执行器：只走 HTTPS，校验语法、拦截 HTML 错误页，确认后执行 ──
# fx_run_remote 解释器 URL [备用URL] -- 参数...
fx_run_remote() {
  local interp="$1" url="$2" fallback="" dir file rc=0
  shift 2
  if [ "${1:-}" != "--" ] && [ $# -gt 0 ]; then fallback="$1"; shift; fi
  [ "${1:-}" = "--" ] && shift
  command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装: apt install -y curl"
  dir="$(mktemp -d)" || die "创建临时目录失败"
  chmod 700 "$dir"
  file="${dir}/run.sh"
  if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 2 --connect-timeout 15 --max-time 120 "$url" -o "$file" \
    && { [ -z "$fallback" ] || ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 2 --connect-timeout 15 --max-time 120 "$fallback" -o "$file"; }; then
    rm -rf "$dir"
    die "下载失败: ${url}"
  fi
  if [ ! -s "$file" ] || LC_ALL=C awk 'NR<=5 && tolower($0) ~ /<!doctype html|<html/ {h=1} END{exit !h}' "$file" \
    || ! "$interp" -n "$file" 2>/dev/null; then
    rm -rf "$dir"
    die "下载内容不是有效的 ${interp} 脚本: ${url}"
  fi
  "$interp" "$file" "$@" 9>&- || rc=$?
  rm -rf "$dir"
  return "$rc"
}

# ── 自动检测 ──────────────────────────────────────────────────────────────
detect_virt() {
  local v=""
  command -v systemd-detect-virt >/dev/null 2>&1 && v="$(systemd-detect-virt 2>/dev/null || true)"
  if [ -z "$v" ] || [ "$v" = "none" ]; then
    if [ -f /proc/user_beancounters ]; then v="openvz"
    elif [ -f /.dockerenv ]; then v="docker"
    elif [ -f /run/.containerenv ]; then v="podman"
    fi
  fi
  printf '%s' "${v:-none}"
}

is_container_virt() {
  command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null && return 0
  case "$(detect_virt)" in
    openvz|lxc|lxc-libvirt|docker|podman|systemd-nspawn|container-other|wsl) return 0 ;;
  esac
  return 1
}

detect_default_iface() {
  local i
  i="$(LC_ALL=C ip route show default 2>/dev/null | awk '{for(n=1;n<NF;n++) if($n=="dev"){print $(n+1); exit}}')"
  [ -n "$i" ] || i="$(LC_ALL=C ip -6 route show default 2>/dev/null | awk '{for(n=1;n<NF;n++) if($n=="dev"){print $(n+1); exit}}')"
  printf '%s' "$i"
}

detect_root_qdisc() {
  [ -n "${1:-}" ] && command -v tc >/dev/null 2>&1 || { printf 'unknown'; return; }
  local q
  q="$(LC_ALL=C tc qdisc show dev "$1" 2>/dev/null | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}')"
  printf '%s' "${q:-unknown}"
}

# 网卡上除 ingress/clsact 外的所有 qdisc 名称
iface_qdiscs() {
  LC_ALL=C tc qdisc show dev "$1" 2>/dev/null | awk '$1=="qdisc" && $2!="ingress" && $2!="clsact" && $0 !~ /parent ffff:/ {print $2}'
}

iface_uses_fq() {
  [ -n "${1:-}" ] && command -v tc >/dev/null 2>&1 || return 1
  local root; root="$(detect_root_qdisc "$1")"
  [ "$root" = "fq" ] && return 0
  [ "$root" = "mq" ] || return 1
  [ -n "$(iface_qdiscs "$1" | grep -vx mq)" ] && [ -z "$(iface_qdiscs "$1" | grep -vxE 'mq|fq')" ]
}

iface_has_custom_shaper() {
  [ -n "${1:-}" ] && command -v tc >/dev/null 2>&1 || return 1
  iface_qdiscs "$1" | grep -qxE 'htb|hfsc|cbq|cake|tbf|netem|prio|drr|qfq|ets|taprio|cbs|mqprio|multiq'
}

detect_ram_mb()        { LC_ALL=C awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0; }
detect_root_avail_mb() { LC_ALL=C df -Pm / 2>/dev/null | awk 'NR==2 {print $4+0}'; }
detect_root_total_gb() { LC_ALL=C df -Pm / 2>/dev/null | awk 'NR==2 {printf "%d", ($2+512)/1024}'; }
detect_root_fstype()   { LC_ALL=C df -PT / 2>/dev/null | awk 'NR==2 {print $2}'; }

valid_tz() { [[ "${1:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9._+-]*(/[A-Za-z0-9_][A-Za-z0-9._+-]*)*$ ]] && [[ "$1" != *..* ]] && [ -f "/usr/share/zoneinfo/$1" ]; }

detect_timezone() {
  local tz=""
  command -v timedatectl >/dev/null 2>&1 && tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  valid_tz "$tz" || tz="$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|^.*/zoneinfo/||p')"
  valid_tz "$tz" || tz="$(tr -d '[:space:]' 2>/dev/null < /etc/timezone || true)"
  valid_tz "$tz" && printf '%s' "$tz"
}

# sshd 最终生效配置：默认用本机 root 上下文；sshd_remote_cfg 用户 用非回环来源，避开 Match Address 127.0.0.1
sshd_dump_config() {
  command -v sshd >/dev/null 2>&1 || return 0
  mkdir -p /run/sshd 2>/dev/null || true
  LC_ALL=C sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null || LC_ALL=C sshd -T 2>/dev/null || true
}
sshd_remote_cfg() {
  command -v sshd >/dev/null 2>&1 || return 0
  mkdir -p /run/sshd 2>/dev/null || true
  LC_ALL=C sshd -T -C "user=${1:-root},host=remote.invalid,addr=203.0.113.1" 2>/dev/null || true
}
cfg_val() { awk -v k="$1" '$1==k{print $2; exit}'; }

ssh_uses_socket() {
  systemctl is-active --quiet ssh.socket 2>/dev/null \
    || { systemctl is-failed --quiet ssh.socket 2>/dev/null \
         && ! systemctl is-active --quiet ssh.service 2>/dev/null \
         && ! systemctl is-active --quiet sshd.service 2>/dev/null; }
}

# 当前 SSH 端口：ssh.socket 的监听优先，其次 sshd -T，再加上 sshd 实际监听的端口
detect_ssh_ports() {
  local raw="" p out=""
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    raw="$(LC_ALL=C systemctl show -p Listen --value ssh.socket 2>/dev/null \
      | awk '{for(i=1;i<=NF;i++){t=$i; if(t ~ /^\(/ || t ~ /^(127\.|\[::1\])/) continue; n=split(t,a,":"); if(a[n] ~ /^[0-9]+$/) print a[n]}}')"
  fi
  [ -n "$raw" ] || raw="$(sshd_dump_config | awk '$1=="port"{print $2}')"
  if command -v ss >/dev/null 2>&1; then
    raw+=$'\n'"$(LC_ALL=C ss -Htlnp 2>/dev/null | awk '/"sshd"/ && $4 !~ /^(127\.|\[::1\])/ {n=split($4,a,":"); print a[n]}')"
  fi
  for p in $(printf '%s\n' "$raw" | grep -E '^[0-9]+$' | sort -nu); do
    is_valid_port "$p" && out+=" $(( 10#$p ))"
  done
  out="${out# }"
  printf '%s' "${out:-22}"
}

# 当前会话连进来的端口（SSH_CONNECTION 第 4 段）
current_conn_port() {
  local p="${SSH_CONNECTION:-}"
  p="${p##* }"
  is_valid_port "$p" && printf '%s' "$(( 10#$p ))"
}

# 先看 sshd -T 的最终生效值（本机 root、远端 root、远端 nobody）；再看配置文件 Match 段里有没有单独打开密码登录
ssh_password_auth_enabled() {
  local c f
  local -a files=()
  c="$(sshd_dump_config)"
  [ -n "$c" ] || return 0
  c+=$'\n'"$(sshd_remote_cfg root)"$'\n'"$(sshd_remote_cfg nobody)"
  printf '%s\n' "$c" | grep -qE '^(passwordauthentication|kbdinteractiveauthentication) yes$' && return 0
  for f in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
    [ -f "$f" ] && [ -r "$f" ] && files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || return 1
  LC_ALL=C awk 'FNR == 1 {m = 0} {l = tolower($0); sub(/^[ \t]+/, "", l)} l ~ /^#/ {next}
    l ~ /^match([ \t=]|$)/ {m = 1; next}
    m && l ~ /^(passwordauthentication|kbdinteractiveauthentication)[ \t=]+"?yes/ {f = 1}
    END {exit !f}' "${files[@]}" 2>/dev/null
}

ufw_is_active() {
  command -v ufw >/dev/null 2>&1 || return 1
  LC_ALL=C ufw status 2>/dev/null | head -n 1 | grep -q '^Status: active'
}

active_zram_swap()     { swapon --show=NAME --noheadings 2>/dev/null | grep '^/dev/zram' || true; }
active_non_zram_swap() { swapon --show=NAME --noheadings 2>/dev/null | grep -v '^/dev/zram' || true; }
zram_supported()       { modprobe -n zram >/dev/null 2>&1 || [ -e /dev/zram0 ]; }

short_swap_status() {
  local z d
  z="$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | awk '$1 ~ /^\/dev\/zram/ {print $2; exit}')"
  d="$(swapon --show=NAME,SIZE --noheadings 2>/dev/null | awk '$1 !~ /^\/dev\/zram/ {print $2; exit}')"
  if [ -n "$z" ]; then printf 'ZRAM %s' "$z"
  elif [ -n "$d" ]; then printf 'Swap %s' "$d"
  else printf '无 Swap'
  fi
}

# 内存方案：zram | swap:1G | swap:2G | skip:原因
recommend_memory_plan() {
  is_container_virt && { echo "skip:container"; return; }
  { [ -n "$(active_zram_swap)" ] || [ -n "$(active_non_zram_swap)" ]; } && { echo "skip:active"; return; }
  local ram avail
  ram="$(detect_ram_mb)"; avail="$(detect_root_avail_mb)"
  if [ "$ram" -le 1200 ]; then
    if zram_supported; then echo "zram"
    elif [ "${avail:-0}" -ge 2500 ]; then echo "swap:1G"
    else echo "skip:low_disk"
    fi
  elif [ "$ram" -le 4500 ]; then
    if [ "${avail:-0}" -ge 4096 ]; then echo "swap:2G"
    elif zram_supported; then echo "zram"
    else echo "skip:low_disk"
    fi
  else
    echo "skip:enough_ram"
  fi
}

memory_plan_label() {
  case "$1" in
    zram)            printf 'ZRAM（zstd，内存的一半）' ;;
    swap:1G)         printf '1G SWAP（内核没有 zram 模块）' ;;
    swap:2G)         printf '2G SWAP' ;;
    skip:active)     printf '已有 %s，跳过' "$(short_swap_status)" ;;
    skip:container)  printf '容器虚拟化，跳过' ;;
    skip:enough_ram) printf '内存充足，跳过' ;;
    skip:low_disk)   printf '磁盘余量不足，跳过' ;;
    *)               printf '%s' "$1" ;;
  esac
}

# ── 系统软件源识别（只认官方和已知镜像主机 + 本机代号，内嵌公钥的源一律当第三方） ──
os_release_get() { ( . /etc/os-release 2>/dev/null; printf '%s' "${!1:-}" ); }

FX_APT_AWK='
function host_ok(h) {
  return (h ~ /^(deb|security|archive|cdn-fastly\.deb|cdn-aws\.deb|ftp\.[a-z0-9-]+)\.debian\.org$/ \
    || h ~ /^([a-z0-9-]+\.)*(archive|security|ports)\.ubuntu\.com$/ \
    || h ~ /^(mirrors?|repo|deb)\.(aliyun\.com|aliyuncs\.com|cloud\.aliyuncs\.com|tuna\.tsinghua\.edu\.cn|ustc\.edu\.cn|cloud\.tencent\.com|tencentyun\.com|huaweicloud\.com|myhuaweicloud\.com|163\.com|bfsu\.edu\.cn|sjtu\.edu\.cn|zju\.edu\.cn|nju\.edu\.cn|volces\.com|jdcloud\.com|ucloud\.cn|ksyun\.com|hetzner\.com|hetzner\.de|digitalocean\.com|linode\.com|vultr\.com|ovh\.net|leaseweb\.net|xtom\.com)$/)
}
function is_distro(u,   h, p) {
  u = tolower(u); sub(/^[a-z0-9+]+:\/\//, "", u)
  h = u; sub(/[\/:].*$/, "", h)
  p = "/"; if (index(u, "/")) p = substr(u, index(u, "/"))
  return host_ok(h) && (p ~ /^(\/pub|\/mirror|\/mirrors|\/os)?\/(debian|debian-security|ubuntu|ubuntu-ports)(\/|$)/)
}
function suite_ok(s) { return (s == CODE || index(s, CODE "-") == 1) }
function reset() { nb = 0; buf = ""; uris = ""; suites = ""; embedded = 0; enabled = 1; inkey = 0 }
function flush(   n, a, i, d) {
  if (nb == 0) return
  d = (uris != "" && !embedded && enabled)
  if (d) { n = split(uris, a, " "); for (i = 1; i <= n; i++) if (!is_distro(a[i])) d = 0 }
  if (d) { n = split(suites, a, " "); ok = 0; for (i = 1; i <= n; i++) if (suite_ok(a[i])) ok = 1; d = ok }
  if (MODE == "classify") { if (d) nd++; else if (uris != "") nn++ }
  else if (MODE == "uris") { if (d) print uris }
  else if (MODE == "keep" && !d) { if (kept++) print ""; printf "%s", buf }
  reset()
}
BEGIN { CODE = ENVIRON["FX_CODE"]; MODE = ENVIRON["FX_MODE"]; reset() }
FILENAME ~ /\.sources$/ {
  line = $0; sub(/\r$/, "", line)
  if (line ~ /^[ \t]*$/) { flush(); next }
  nb++; buf = buf line "\n"
  if (line ~ /^[ \t]/) { if (inkey && line ~ /BEGIN PGP/) embedded = 1; next }
  inkey = 0
  low = tolower(line)
  if (low ~ /^uris:/) { sub(/^[^:]*:[ \t]*/, "", line); uris = line }
  else if (low ~ /^suites:/) { sub(/^[^:]*:[ \t]*/, "", line); suites = line }
  else if (low ~ /^enabled:[ \t]*no/) enabled = 0
  else if (low ~ /^signed-by:/) { inkey = 1; if (low ~ /begin pgp/) embedded = 1 }
  next
}
{
  line = $0; sub(/\r$/, "", line); t = line; sub(/^[ \t]+/, "", t)
  n = split(t, a, /[ \t]+/); d = -1
  if (a[1] == "deb" || a[1] == "deb-src") {
    i = 2
    if (substr(a[2], 1, 1) == "[") { while (i <= n && a[i] !~ /\]$/) i++; i++ }
    d = (is_distro(a[i]) && suite_ok(a[i + 1])) ? 1 : 0
  }
  if (MODE == "classify") { if (d == 1) nd++; else if (d == 0) nn++ }
  else if (MODE == "uris") { if (d == 1) print a[i] }
  else if (MODE == "keep") { if (d == 1) print "# [Foxvps mirror] " line; else print line }
}
END {
  flush()
  if (MODE == "classify") print (nd > 0 ? (nn > 0 ? "some" : "all") : "none")
}'

# fx_apt_scan 模式 文件：classify 输出 all/some/none；uris 输出官方源地址；keep 输出要保留的内容
fx_apt_scan() {
  local code; code="$(os_release_get VERSION_CODENAME)"
  LC_ALL=C FX_CODE="$code" FX_MODE="$1" awk "$FX_APT_AWK" "$2" 2>/dev/null
}

fx_distro_files() {
  local f
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    case "$(fx_apt_scan classify "$f")" in all|some) printf '%s\n' "$f" ;; esac
  done
}

apt_mirror_summary() {
  local f hosts=""
  while IFS= read -r f; do
    hosts+="$(fx_apt_scan uris "$f" | tr ' ' '\n')"$'\n'
  done < <(fx_distro_files)
  hosts="$(printf '%s' "$hosts" | LC_ALL=C sed -nE 's|^[A-Za-z+]+://([^/:]+).*|\1|p' | LC_ALL=C tr 'A-Z' 'a-z' | sort -u | paste -sd, - | sed 's/,/, /g')"
  printf '%s' "${hosts:-未检测到}"
}

detect_docker_region() {
  case "$(apt_mirror_summary)" in
    *aliyun*|*tsinghua*|*ustc*|*tencent*|*huaweicloud*|*163.com*|*volces*|*jdcloud*|*ksyun*|*.edu.cn*) echo cn ;;
    *) echo global ;;
  esac
}

# ── IP 协议栈 ─────────────────────────────────────────────────────────────
# 排除 docker0、网桥、veth 等虚拟网卡；IPv6 只认非 ULA（fc00::/7）、未弃用的全局地址
ipv4_global_addr() {
  LC_ALL=C ip -4 -o addr show scope global 2>/dev/null \
    | awk '$2 !~ /^(docker|br-|veth|virbr|lxcbr|cni|flannel)/ {split($4, a, "/"); print a[1]; exit}'
}
ipv6_global_addr() {
  LC_ALL=C ip -6 -o addr show scope global -deprecated 2>/dev/null \
    | LC_ALL=C awk '$2 !~ /^(docker|br-|veth|virbr|lxcbr|cni|flannel)/ {split($4, a, "/"); x = tolower(a[1]); if (x !~ /^f[cd]/) {print a[1]; exit}}'
}
has_v4_route() { [ -n "$(LC_ALL=C ip -4 route show default 2>/dev/null)" ]; }
has_v6_route() { [ -n "$(LC_ALL=C ip -6 route show default 2>/dev/null)" ]; }

# 第一层：只看本机地址和路由，不发包。输出 dual / v4only / v6only / none
ip_stack_offline() {
  local v4=0 v6=0
  [ -n "$(ipv4_global_addr)" ] && has_v4_route && v4=1
  { [ -n "$(ipv6_global_addr)" ] || has_v6_route; } && v6=1
  if [ "$v4" -eq 1 ] && [ "$v6" -eq 1 ]; then echo dual
  elif [ "$v4" -eq 1 ]; then echo v4only
  elif [ "$v6" -eq 1 ]; then echo v6only
  else echo none
  fi
}

# bash /dev/tcp 探测，IPv6 地址裸写（加方括号会被当成域名）
tcp_probe() { timeout 2 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" >/dev/null 2>&1; }

probe_v4() {
  local h
  for h in 1.1.1.1 223.5.5.5 9.9.9.9; do tcp_probe "$h" 443 && return 0; done
  command -v curl >/dev/null 2>&1 && curl -4 -sk -o /dev/null --connect-timeout 3 --max-time 6 https://223.5.5.5/ && return 0
  return 1
}
probe_v6() {
  local h
  for h in 2606:4700:4700::1111 2400:3200::1; do tcp_probe "$h" 443 && return 0; done
  return 1
}

# 第二层：有 IPv4 才探测。输出 dual / v6broken / v4only / v6only / none
ip_stack_full() {
  local off; off="$(ip_stack_offline)"
  case "$off" in
    v6only|none) echo "$off"; return ;;
  esac
  if ! probe_v4; then
    if [ "$off" = "dual" ] && probe_v6; then echo v6only; else echo none; fi
    return
  fi
  [ "$off" = "v4only" ] && { echo v4only; return; }
  if [ -n "$(ipv6_global_addr)" ] && probe_v6; then echo dual; else echo v6broken; fi
}

has_nat64() { getent ahostsv6 ipv4only.arpa 2>/dev/null | LC_ALL=C grep -qi '^64:ff9b:'; }

stack_label() {
  case "$1" in
    dual)     printf '双栈' ;;
    v6broken) printf '双栈（IPv6 连不通）' ;;
    v4only)   printf '仅 IPv4' ;;
    v6only)   if has_nat64; then printf '仅 IPv6（NAT64）'; else printf '仅 IPv6'; fi ;;
    *)        printf '未检测到出口' ;;
  esac
}

# gai.conf 状态：foxvps（Foxvps 标记段）/ custom（用户自己写了 precedence）/ default
gai_outside_block() {
  [ -f "$GAI_CONF" ] || return 0
  awk -v b="$GAI_BEGIN" -v e="$GAI_END" '$0==b{s=1;next} $0==e{s=0;next} !s' "$GAI_CONF"
}
gai_block_present() { [ -f "$GAI_CONF" ] && grep -qxF "$GAI_BEGIN" "$GAI_CONF" && grep -qxF "$GAI_END" "$GAI_CONF"; }
gai_user_rules()    { gai_outside_block | grep -E '^[[:space:]]*precedence[[:space:]]'; }
gai_state() {
  if gai_block_present; then echo foxvps
  elif [ -n "$(gai_user_rules)" ]; then echo custom
  else echo default
  fi
}
gai_first_result() {
  local h r
  for h in deb.debian.org archive.ubuntu.com www.cloudflare.com; do
    r="$(getent ahosts "$h" 2>/dev/null | awk 'NR==1{print $1}')"
    [ -n "$r" ] && { printf '%s %s' "$h" "$r"; return 0; }
  done
  return 1
}

# ── 统一机器画像：菜单顶栏、status、auto 共用一次采集 ─────────────────────
fx_probe() {
  FX_ROOT=0; [ "$(id -u)" -eq 0 ] && FX_ROOT=1
  FX_PRETTY="$(os_release_get PRETTY_NAME)"
  FX_OS_SHORT="$(os_release_get NAME | sed 's| GNU/Linux||') $(os_release_get VERSION_ID)"
  FX_KERNEL="$(uname -r 2>/dev/null)"; FX_KERNEL_SHORT="${FX_KERNEL%%-*}"
  FX_VIRT="$(detect_virt)"
  FX_CPUS="$(nproc 2>/dev/null || echo '?')"
  FX_RAM_MB="$(detect_ram_mb)"
  FX_RAM_TOTAL="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {print $2}')"
  FX_RAM_AVAIL="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {print $7}')"
  FX_DISK_GB="$(detect_root_total_gb)"
  FX_DISK_TOTAL="$(LC_ALL=C df -Ph / 2>/dev/null | awk 'NR==2 {print $2}')"
  FX_DISK_AVAIL="$(LC_ALL=C df -Ph / 2>/dev/null | awk 'NR==2 {print $4}')"
  FX_ROOT_FS="$(detect_root_fstype)"
  FX_TMP_FS="$(LC_ALL=C df -PT /tmp 2>/dev/null | awk 'NR==2 {print $2}')"
  FX_TMP_SIZE="$(LC_ALL=C df -Ph /tmp 2>/dev/null | awk 'NR==2 {print $2}')"
  FX_IFACE="$(detect_default_iface)"
  FX_QDISC="$(detect_root_qdisc "$FX_IFACE")"
  FX_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
  FX_DEFQ="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?')"
  FX_STACK="$(ip_stack_offline)"
  FX_V4ADDR="$(ipv4_global_addr)"; FX_V6ADDR="$(ipv6_global_addr)"
  FX_GAI="$(gai_state)"
  FX_SSH_PORTS="$(detect_ssh_ports)"
  if ssh_uses_socket; then FX_SSH_MODE="ssh.socket"; else FX_SSH_MODE="ssh.service"; fi
  if [ "$FX_ROOT" -eq 1 ]; then
    if ssh_password_auth_enabled; then FX_PW="开"; else FX_PW="关"; fi
  else
    FX_PW="需 root"
  fi
  if ! command -v ufw >/dev/null 2>&1; then FX_UFW="未装"
  elif [ "$FX_ROOT" -eq 0 ]; then FX_UFW="需 root"
  elif ufw_is_active; then FX_UFW="开"
  else FX_UFW="关"
  fi
  if ! command -v fail2ban-client >/dev/null 2>&1; then FX_F2B="未装"
  elif systemctl is-active --quiet fail2ban 2>/dev/null; then FX_F2B="运行"
  else FX_F2B="未启动"
  fi
  if ! command -v docker >/dev/null 2>&1; then FX_DOCKER="未安装"
  elif systemctl is-active --quiet docker 2>/dev/null; then FX_DOCKER="运行"
  else FX_DOCKER="未启动"
  fi
  FX_SWAP="$(short_swap_status)"
  FX_TZ="$(detect_timezone)"
  FX_NTP="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo '?')"
}

# 状态词上色：正常森绿、需要注意琥珀、未装灰
st_w() {
  case "$1" in
    开|运行|已同步|bbr*) ok_w "$1" ;;
    关|未启动|需\ root) warn_w "$1" ;;
    *) dim_w "$1" ;;
  esac
}
pw_w() { if [ "$1" = "开" ]; then warn_w "开"; elif [ "$1" = "关" ]; then ok_w "关"; else dim_w "$1"; fi; }

net_summary() {
  local s; s="$(stack_label "$FX_STACK")"
  case "$FX_GAI" in
    foxvps) s+=" ${G_DOT} IPv4 优先" ;;
    custom) s+=" ${G_DOT} 自定义优先级" ;;
  esac
  printf '%s %s %s+%s' "$s" "$G_DOT" "$FX_CC" "$FX_QDISC"
}

# 菜单顶部的本机卡片
fx_header_card() {
  local d="$G_DOT"
  box_top "本机"
  box_line "$(cell "$C_DIM" "系统" 6)$(cell "" "${FX_OS_SHORT:-?} $d ${FX_KERNEL_SHORT:-?} $d ${FX_VIRT}" 30)$(cell "$C_DIM" "内存" 6)${FX_RAM_TOTAL:-?} $d 可用 ${FX_RAM_AVAIL:-?}"
  box_line "$(cell "$C_DIM" "网络" 6)$(cell "" "$(net_summary)" 30)$(cell "$C_DIM" "硬盘" 6)${FX_DISK_TOTAL:-?} $d 可用 ${FX_DISK_AVAIL:-?}"
  box_line "$(cell "$C_DIM" "安全" 6)UFW $(st_w "$FX_UFW") $d SSH ${FX_SSH_PORTS} $d 密码登录 $(pw_w "$FX_PW") $d Fail2ban $(st_w "$FX_F2B") $d $(dim_w "$FX_SWAP")"
  box_bot
}

# ── status / detect ───────────────────────────────────────────────────────
addr_w() { if [ -n "$1" ]; then printf '%s %s' "$(ok_w "$G_YES")" "$1"; else dim_w "$G_NO"; fi; }

gai_label() {
  case "$FX_GAI" in
    foxvps) printf '%s %s Foxvps 管理 %s %s' "$(ok_w 'IPv4 优先')" "$G_DOT" "$G_DOT" "$GAI_CONF" ;;
    custom) printf '自定义 precedence %s %s' "$G_DOT" "$GAI_CONF" ;;
    *)      dim_w "系统默认" ;;
  esac
}

ufw_allowed_summary() {
  LC_ALL=C ufw status 2>/dev/null | awk '/ALLOW|LIMIT/ && $0 !~ /\(v6\)/ {if (!seen[$1]++) s = s (s ? "、" : "") $1} END{print s}'
}

f2b_banned_summary() {
  [ "$FX_F2B" = "运行" ] && [ "$FX_ROOT" -eq 1 ] || return 0
  local n
  n="$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/ {gsub(/[[:space:]]/, "", $2); print $2}')"
  [ -n "$n" ] && printf ' %s sshd 当前封禁 %s 个 IP' "$G_DOT" "$n"
}

managed_label() {
  case "$1" in
    bbr) printf 'bbr' ;; zram) printf 'zram' ;; mem) printf '内存参数' ;; swapfile) printf '/swapfile' ;;
    journal) printf 'journald' ;; f2b) printf 'fail2ban' ;; ufw) printf 'ufw' ;; gai) printf 'gai.conf' ;;
    ssh-port) printf 'SSH 端口' ;; ssh-auth) printf '密钥登录' ;; apt) printf '软件源' ;; tz) printf '时区' ;;
    *) return 1 ;;
  esac
}

managed_summary() {
  local n out=""
  for n in $(fx_managed_list); do
    managed_label "$n" >/dev/null || continue
    out+="${out:+ ${G_DOT} }$(managed_label "$n")"
  done
  printf '%s' "${out:-无}"
}

cmd_status() {
  [ $# -eq 0 ] || die "未知参数: $1"
  fx_probe
  local d="$G_DOT" first sw
  sw="$(sysctl -n vm.swappiness 2>/dev/null || echo '?')"
  printf '\n'
  box_top "系统"
  kv "版本" "${FX_PRETTY:-?} $d 内核 ${FX_KERNEL} $d ${FX_VIRT} $d ${FX_CPUS} 核"
  kv "内存" "${FX_RAM_TOTAL:-?} $d 可用 ${FX_RAM_AVAIL:-?} $d ${FX_SWAP} $d swappiness ${sw}"
  kv "硬盘" "/ ${FX_ROOT_FS} ${FX_DISK_TOTAL}，可用 ${FX_DISK_AVAIL} $d /tmp ${FX_TMP_FS} ${FX_TMP_SIZE}"
  if [ "$FX_NTP" = "yes" ]; then kv "时间" "${FX_TZ:-?} $d NTP $(ok_w 已同步)"; else kv "时间" "${FX_TZ:-?} $d NTP $(warn_w 未同步)"; fi
  box_mid "网络"
  if [ "$FX_CC" = "bbr" ]; then kv "网卡" "${FX_IFACE:-?} $d $(ok_w "bbr + ${FX_QDISC}")"; else kv "网卡" "${FX_IFACE:-?} $d ${FX_CC} + ${FX_QDISC}"; fi
  kv "出口" "IPv4 $(addr_w "$FX_V4ADDR")   IPv6 $(addr_w "$FX_V6ADDR")"
  kv "优先级" "$(gai_label)"
  if first="$(gai_first_result)"; then
    case "${first##* }" in
      *:*) kv "解析" "${first% *} ${G_TO} ${first##* }（IPv6 在前）" ;;
      *)   kv "解析" "${first% *} ${G_TO} ${first##* }（IPv4 在前）" ;;
    esac
  fi
  if fx_owned apt; then kv "软件源" "$(apt_mirror_summary)（Foxvps 已换源）"; else kv "软件源" "$(apt_mirror_summary)"; fi
  box_mid "安全"
  if [ "$FX_UFW" = "开" ]; then kv "UFW" "$(st_w 开) $d 放行 $(ufw_allowed_summary)"; else kv "UFW" "$(st_w "$FX_UFW")"; fi
  kv "SSH" "${FX_SSH_PORTS} $d ${FX_SSH_MODE} $d 密码登录 $(pw_w "$FX_PW")"
  kv "Fail2ban" "$(st_w "$FX_F2B")$(f2b_banned_summary)"
  kv "Docker" "$(st_w "$FX_DOCKER")"
  box_mid "Foxvps"
  if [ -f "$SNAPSHOT" ]; then
    kv "快照" "${SNAPSHOT}（$(snap_get CREATED_AT | cut -c1-16 | tr T ' ')）"
  else
    kv "快照" "$(dim_w 无)"
  fi
  kv "已托管" "$(managed_summary)"
  kv "撤销" "foxvps rollback   $(dim_w '（默认保留 SSH 设置和 Swap 文件）')"
  box_bot
  is_container_virt && warn "容器虚拟化（${FX_VIRT}）通常不能自建 Swap / ZRAM，也改不了 BBR"
  [ "$FX_TMP_FS" = "tmpfs" ] && [ "${FX_RAM_MB:-0}" -le 2048 ] && info "/tmp 在内存里（tmpfs），小内存机别往 /tmp 放大文件"
  [ "$FX_PW" = "开" ] && warn "密码登录还开着。配好密钥后可以在菜单 2 → 4 关闭"
  [ "$FX_ROOT" -eq 0 ] && info "当前不是 root，SSH 认证和 UFW 状态要用 sudo foxvps status 才看得准"
  return 0
}

# ── ipv4-first：双栈机解析域名时优先 IPv4 ─────────────────────────────────
gai_write() {
  local kind="created"
  mkdir -p "$MANAGED_DIR" || return 1
  if [ -e "$GAI_CONF" ]; then
    kind="appended"
    cp -p "$GAI_CONF" "${MANAGED_DIR}/gai.orig" || return 1
  fi
  printf '%s\n%s\n' "$GAI_CONF" "$kind" > "${MANAGED_DIR}/gai.owned" || return 1
  {
    [ -s "$GAI_CONF" ] && awk 1 "$GAI_CONF"
    printf '%s\n' "$GAI_BEGIN" \
      "# 复制 glibc 默认表，只把 IPv4 映射地址 ::ffff:0:0/96 从 10 提到 100" \
      "precedence  ::1/128        50" \
      "precedence  ::/0           40" \
      "precedence  2002::/16      30" \
      "precedence  ::/96          20" \
      "precedence  ::ffff:0:0/96  100" \
      "$GAI_END"
  } | fx_write_atomic "$GAI_CONF" 644
}

# 只删标记段，保留用户在段外的内容；文件是 Foxvps 新建且段外没有内容时直接删文件
gai_remove() {
  local kind rest
  if ! fx_owned gai && ! gai_block_present; then
    info "没有 Foxvps 写入的 IPv4 优先设置"
    return 0
  fi
  if [ -f "$GAI_CONF" ] && ! gai_block_present && grep -qF 'foxvps-ipv4-first' "$GAI_CONF"; then
    warn "${GAI_CONF} 里的 Foxvps 标记段不完整，未自动处理（原文件备份在 ${MANAGED_DIR}/gai.orig）"
    return 1
  fi
  kind="$(sed -n 2p "${MANAGED_DIR}/gai.owned" 2>/dev/null)"
  if [ -f "$GAI_CONF" ]; then
    rest="$(gai_outside_block)"
    if [ "$kind" = "created" ] && ! printf '%s' "$rest" | grep -q '[^[:space:]]'; then
      rm -f "$GAI_CONF" || return 1
    else
      printf '%s\n' "$rest" | fx_write_atomic "$GAI_CONF" 644 || return 1
    fi
  fi
  fx_unmark gai
  cleanup_snapshot_if_idle
  ok "已撤销 IPv4 优先，恢复系统默认的地址排序"
}

# 自检：测试域名解析的第一条结果是 IPv4 才算生效；全都解析失败时保留设置
gai_verify() {
  local r
  if ! r="$(gai_first_result)"; then
    warn "测试域名都解析失败，暂时无法验证（设置已写入）"
    return 0
  fi
  case "${r##* }" in
    *:*) return 1 ;;
    *)   ok "IPv4 优先已生效：${r% *} ${G_TO} ${r##* }" ;;
  esac
}

ipv4_first_apply() {
  local stack="$1" yes="${2:-0}"
  case "$stack" in
    dual|v6broken) ;;
    v4only) skip "只有 IPv4，不需要调整地址优先级"; return 0 ;;
    v6only)
      skip "只有 IPv6（或 NAT64），不改 ${GAI_CONF}，避免断网"
      if fx_owned gai || gai_block_present; then gai_remove; fi
      return 0 ;;
    *) skip "没检测到可用的 IPv4 出口，不改 ${GAI_CONF}"; return 0 ;;
  esac
  if gai_block_present; then ok "已是 IPv4 优先（Foxvps 管理）"; return 0; fi
  if [ -n "$(gai_user_rules)" ]; then
    warn "${GAI_CONF} 已有自定义 precedence 规则，保持不动："
    gai_user_rules | sed 's/^/        /' >&2
    return 0
  fi
  require_confirm "让系统解析域名时优先使用 IPv4（改 ${GAI_CONF}，可用 --off 撤销）？" y "$yes"
  take_snapshot
  gai_write || die "写入 ${GAI_CONF} 失败"
  if ! gai_verify; then
    gai_remove >/dev/null
    die "写入后解析结果仍是 IPv6 在前，已撤销"
  fi
  info "已经在跑的服务要重启后才会按新顺序解析，新启动的程序立即生效"
}

cmd_ipv4_first() {
  local off=0 yes=0 show=0 stack r
  while [ $# -gt 0 ]; do
    case "$1" in
      status) show=1; shift ;;
      --off) off=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1（用法: foxvps ipv4-first [status|--off] [--yes]）" ;;
    esac
  done
  if [ "$show" -eq 1 ]; then
    FX_GAI="$(gai_state)"
    info "检测网络（会连一下 1.1.1.1、223.5.5.5 等地址的 443 端口，只看通不通）..."
    stack="$(ip_stack_full)"
    box_top "IPv4 优先"
    kv "网络" "$(stack_label "$stack")"
    kv "IPv4" "$(addr_w "$(ipv4_global_addr)")"
    kv "IPv6" "$(addr_w "$(ipv6_global_addr)")"
    kv "优先级" "$(gai_label)"
    r="$(gai_first_result)" && kv "解析" "${r% *} ${G_TO} ${r##* }"
    box_bot
    return 0
  fi
  need_root; take_lock
  if [ "$off" -eq 1 ]; then gai_remove; return; fi
  info "检测网络（会连一下 1.1.1.1、223.5.5.5 等地址的 443 端口，只看通不通）..."
  ipv4_first_apply "$(ip_stack_full)" "$yes"
}

# ── auto：检测 → 列计划 → 确认一次 → 按顺序跑完 ───────────────────────────
plan_item() {
  # plan_item on|skip 序号 名称 说明 [标签]
  local mark c
  if [ "$1" = "on" ]; then mark="$G_YES"; c="$C_OK"; else mark="$G_NO"; c="$C_DIM"; fi
  printf '  %s%s%s %s%s%s  %s' "$c" "$mark" "$C_R" "$C_FOX" "$2" "$C_R" "$(cell "$C_B" "$3" 12)"
  if [ "$1" = "on" ]; then printf '%s' "$4"; else dim_w "$4"; fi
  [ -n "${5:-}" ] && printf '  %s' "$(fox_w "$5")"
  printf '\n'
}

step_head() { printf '\n  %s[%s/7]%s %s%s%s\n' "$C_DIM" "$1" "$C_R" "$C_B" "$2" "$C_R"; }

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
  info "正在检测本机（网络探测最多需要十几秒）..."
  fx_probe
  local stack mem_plan first d="$G_DOT" warns=0
  local do_ip=0 do_journal=0 do_f2b=0 do_bbr=0 mem_first=0 is_ctr=0
  stack="$(ip_stack_full)"
  mem_plan="$(recommend_memory_plan)"
  is_container_virt && is_ctr=1
  [ "${FX_DISK_GB:-99}" -le 10 ] && do_journal=1
  [ "$FX_PW" = "开" ] && do_f2b=1
  case "$stack" in
    dual|v6broken) [ "$FX_GAI" = "default" ] && do_ip=1 ;;
    v6only) [ "$FX_GAI" = "foxvps" ] && do_ip=1 ;;
  esac
  if [ "$is_ctr" -eq 0 ] && { [ "$FX_CC" != "bbr" ] || [ "$FX_DEFQ" != "fq" ] \
     || { [ -n "$FX_IFACE" ] && ! iface_uses_fq "$FX_IFACE" && ! iface_has_custom_shaper "$FX_IFACE"; }; }; then
    do_bbr=1
  fi
  if [ "${FX_RAM_MB:-0}" -le 1200 ] && [ "$skip_upgrade" -eq 0 ]; then
    case "$mem_plan" in zram|swap:*) mem_first=1 ;; esac
  fi

  printf '\n'
  box_top "检测结果"
  kv "系统" "${FX_PRETTY:-?} $d ${FX_KERNEL_SHORT} $d ${FX_VIRT} $d ${FX_CPUS} 核"
  kv "内存/硬盘" "${FX_RAM_TOTAL}（可用 ${FX_RAM_AVAIL}）$d ${FX_DISK_TOTAL}（可用 ${FX_DISK_AVAIL}）$d ${FX_SWAP}"
  kv "网络" "$(stack_label "$stack") $d IPv4 $(addr_w "$FX_V4ADDR") $d IPv6 $(addr_w "$FX_V6ADDR")"
  if first="$(gai_first_result)"; then
    case "${first##* }" in
      *:*) kv "解析顺序" "${first% *} ${G_TO} $(warn_w 'IPv6 在前')" ;;
      *)   kv "解析顺序" "${first% *} ${G_TO} $(ok_w 'IPv4 在前')" ;;
    esac
  fi
  kv "SSH" "${FX_SSH_PORTS} $d ${FX_SSH_MODE} $d 密码登录 $(pw_w "$FX_PW")"
  kv "网络加速" "${FX_CC} + ${FX_QDISC}"
  box_bot
  printf '\n  %s本次计划%s\n\n' "$C_B" "$C_R"
  if [ "$do_ip" -eq 1 ] && [ "$stack" = "v6only" ]; then
    plan_item on 1 "网络优先级" "只有 IPv6，撤销之前写的 IPv4 优先"
  elif [ "$do_ip" -eq 1 ]; then
    plan_item on 1 "网络优先级" "$(stack_label "$stack")，改为优先 IPv4（${GAI_CONF}）" "新增"
  else
    case "$stack:$FX_GAI" in
      *:foxvps) plan_item skip 1 "网络优先级" "已是 IPv4 优先" ;;
      *:custom) plan_item skip 1 "网络优先级" "${GAI_CONF} 已有自定义规则，保持不动" ;;
      v4only:*) plan_item skip 1 "网络优先级" "只有 IPv4，无需调整" ;;
      v6only:*) plan_item skip 1 "网络优先级" "只有 IPv6，不改，避免断网" ;;
      *)        plan_item skip 1 "网络优先级" "没检测到可用的 IPv4 出口" ;;
    esac
  fi
  if [ "$skip_upgrade" -eq 1 ]; then
    plan_item on 2 "基础环境" "刷新源 $d 常用工具 $d 上海时区（跳过 upgrade）"
  else
    plan_item on 2 "基础环境" "apt update/upgrade $d 常用工具 $d 上海时区"
  fi
  if [ "$do_journal" -eq 1 ]; then plan_item on 3 "系统日志" "硬盘 ${FX_DISK_GB}G，journald 限制为 200M"
  else plan_item skip 3 "系统日志" "硬盘 ${FX_DISK_GB}G，保留系统默认"; fi
  plan_item on 4 "防火墙" "先放行 SSH ${FX_SSH_PORTS}，再启用 UFW"
  if [ "$do_f2b" -eq 1 ]; then plan_item on 5 "Fail2ban" "密码登录开着，启用 sshd 防爆破"
  else plan_item skip 5 "Fail2ban" "密码登录已关闭，省点内存"; fi
  case "$mem_plan" in
    skip:*) plan_item skip 6 "内存" "$(memory_plan_label "$mem_plan")" ;;
    *)      plan_item on 6 "内存" "${FX_RAM_TOTAL} 内存 ${G_TO} $(memory_plan_label "$mem_plan")" ;;
  esac
  if [ "$is_ctr" -eq 1 ]; then plan_item skip 7 "BBR" "容器虚拟化改不了内核参数"
  elif [ "$do_bbr" -eq 1 ]; then plan_item on 7 "BBR" "原生 bbr + fq，不换内核"
  else plan_item skip 7 "BBR" "已是 ${FX_CC} + ${FX_QDISC}"; fi
  printf '\n'
  [ "$mem_first" -eq 1 ] && info "小内存机：先开内存优化，再跑 apt upgrade"
  info "改 SSH 端口、配密钥、装 Docker 在主菜单里单独做"
  info "改动前自动存快照，撤销用 foxvps rollback"
  printf '\n'
  require_confirm "按上面的方案执行？" y "$yes"
  take_snapshot

  auto_mem() {
    local avail need sz
    case "$mem_plan" in
      zram)
        (cmd_zram) && return 0
        avail="$(detect_root_avail_mb)"
        if [ "${avail:-0}" -ge 2048 ]; then
          warn "ZRAM 启用失败，改为创建 1G SWAP"
          (cmd_swap --size 1G) && return 0
        fi
        return 1 ;;
      swap:*)
        sz="${mem_plan#swap:}"; need=$(( ${sz%G} * 1024 + 1024 ))
        avail="$(detect_root_avail_mb)"
        if [ "${avail:-0}" -lt "$need" ]; then
          apt-get clean 9>&- 2>/dev/null || true
          avail="$(detect_root_avail_mb)"
        fi
        [ "${avail:-0}" -ge "$need" ] || { warn "磁盘可用 ${avail}MB，不够安全创建 ${sz} SWAP，已跳过"; return 1; }
        (cmd_swap --size "$sz") ;;
    esac
  }

  step_head 1 "网络优先级"
  if [ "$do_ip" -eq 1 ]; then
    (ipv4_first_apply "$stack" 1) || { warn "IPv4 优先未完成，继续后面的步骤"; warns=$(( warns + 1 )); }
  else
    skip "不需要调整"
  fi
  if [ "$mem_first" -eq 1 ]; then
    step_head 6 "内存（提前）"
    apt_update_once
    auto_mem || warns=$(( warns + 1 ))
  fi
  step_head 2 "基础环境"
  if [ "$skip_upgrade" -eq 1 ]; then (cmd_init --skip-upgrade) || die "基础环境初始化失败，已停止"
  else (cmd_init) || die "基础环境初始化失败，已停止"; fi
  APT_UPDATED=1
  step_head 3 "系统日志"
  if [ "$do_journal" -eq 1 ]; then (cmd_journal) || { warn "日志上限没配好，继续"; warns=$(( warns + 1 )); }
  else skip "保留系统默认"; fi
  step_head 4 "防火墙"
  if ! (cmd_ufw --yes); then
    [ "$is_ctr" -eq 1 ] || die "UFW 没有启用成功，已停止后续步骤（上面有原因）"
    warn "容器里启用 UFW 失败（可能缺 NET_ADMIN 权限），继续"
    warns=$(( warns + 1 ))
  fi
  step_head 5 "Fail2ban"
  if [ "$do_f2b" -eq 1 ]; then (cmd_fail2ban) || { warn "Fail2ban 没有马上就绪，稍后用 fail2ban-client status sshd 看看"; warns=$(( warns + 1 )); }
  else skip "密码登录已关闭"; fi
  if [ "$mem_first" -eq 0 ]; then
    step_head 6 "内存"
    case "$mem_plan" in
      skip:*) skip "$(memory_plan_label "$mem_plan")" ;;
      *) auto_mem || warns=$(( warns + 1 )) ;;
    esac
  fi
  step_head 7 "BBR"
  if [ "$do_bbr" -eq 1 ]; then (cmd_bbr) || { warn "BBR 没有启用，检查内核是否支持"; warns=$(( warns + 1 )); }
  else skip "不需要调整"; fi
  unset -f auto_mem

  fx_probe
  printf '\n'
  if [ "$warns" -gt 0 ]; then
    warn "一键初始化已完成，有 ${warns} 项警告，见上方输出"
  else
    ok "一键初始化完成"
  fi
  info "UFW $(st_w "$FX_UFW") $d SSH ${FX_SSH_PORTS} $d ${FX_SWAP} $d ${FX_CC}+${FX_QDISC} $d $(stack_label "$FX_STACK")$( [ "$FX_GAI" = foxvps ] && printf ' %s IPv4 优先' "$d")"
  info "要撤销：foxvps rollback（默认保留 SSH 设置和 Swap 文件）"
}

# ── init：更新系统、常用工具、时区、hosts ────────────────────────────────
set_timezone() {
  if command -v timedatectl >/dev/null 2>&1 && timedatectl set-timezone -- "$1" 2>/dev/null; then
    :
  else
    ln -sf "/usr/share/zoneinfo/$1" /etc/localtime || return 1
  fi
  [ -e /etc/timezone ] && printf '%s\n' "$1" > /etc/timezone
  return 0
}

cmd_init() {
  need_root; need_apt; take_lock
  local tz="Asia/Shanghai" skip_upgrade=0 hn
  while [ $# -gt 0 ]; do
    case "$1" in
      --tz) opt_val "$1" $#; tz="$2"; shift 2 ;;
      --skip-upgrade) skip_upgrade=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  valid_tz "$tz" || die "时区无效: ${tz}"
  apt_update_once
  if [ "$skip_upgrade" -eq 1 ]; then
    skip "apt-get upgrade"
  else
    info "升级已安装的软件包..."
    LC_ALL=C DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1 NEEDRESTART_MODE=a \
      apt-get "${APT_NET_OPTS[@]}" -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y 9>&- \
      || die "apt-get upgrade 失败"
  fi
  apt_install "${BASE_TOOLS[@]}"
  take_snapshot
  if [ "$(detect_timezone)" = "$tz" ]; then
    info "时区已是 ${tz}"
  elif set_timezone "$tz"; then
    fx_owned tz || fx_mark tz
    ok "时区已设为 ${tz}"
  else
    warn "设置时区失败: ${tz}"
  fi
  hn="$(hostname 2>/dev/null || true)"
  if [[ "$hn" =~ ^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)*$ ]] && [ "${#hn}" -le 253 ] \
    && ! HN="$hn" awk '{sub(/#.*/, ""); for (i = 2; i <= NF; i++) if ($i == ENVIRON["HN"]) f = 1} END{exit !f}' /etc/hosts 2>/dev/null; then
    if append_line /etc/hosts "127.0.0.1 ${hn} ${HOSTS_MARK}" 2>/dev/null; then
      ok "已在 /etc/hosts 补上主机名 ${hn}"
    else
      warn "写入 /etc/hosts 失败，已跳过"
    fi
  fi
  ok "基础环境初始化完成"
}

# ── journal：小硬盘限制系统日志 ───────────────────────────────────────────
cmd_journal() {
  need_root; take_lock
  case "${1:-}" in
    --off)
      fx_owned journal || { info "没有 Foxvps 写入的日志上限"; return 0; }
      fx_managed_revert journal || die "还原 ${JOURNAL_CONF} 失败"
      systemctl restart systemd-journald 9>&- || warn "重启 systemd-journald 失败"
      cleanup_snapshot_if_idle
      ok "已取消日志上限"
      return 0 ;;
    "") ;;
    *) die "未知参数: $1（用法: foxvps journal [--off]）" ;;
  esac
  take_snapshot
  printf '[Journal]\nSystemMaxUse=200M\nSystemMaxFileSize=50M\n' | fx_managed_write journal "$JOURNAL_CONF" 644 \
    || die "写入 ${JOURNAL_CONF} 失败"
  systemctl restart systemd-journald 9>&- || die "重启 systemd-journald 失败"
  journalctl --vacuum-size=200M >/dev/null 2>&1 || true
  ok "系统日志已限制为总计 200M、单文件 50M"
}

# ── UFW：先看用户规则，有冲突就停手 ──────────────────────────────────────
# 读 ufw show added（UFW 未启用时也能读），对 SSH 端口 P 逐条判断（只看入站、TCP 或不限协议的规则）：
#   没有规则涉及 P → RESULT 0（需要放行）；有不限来源、不限目的地址的 allow/limit → RESULT 2（已放行）
#   P 上有 deny/reject、限定来源/目的地址/网卡的 allow（白名单）、不限来源的整机 deny → CONFLICT，RESULT 1
UFW_GUARD_AWK='
function covers(spec, p,   n, a, i, r) {
  sub(/\/.*$/, "", spec)
  if (spec == "") return 0
  if (tolower(spec) ~ /ssh/) return (p == 22)
  n = split(spec, a, ",")
  for (i = 1; i <= n; i++) {
    if (index(a[i], ":")) { split(a[i], r, ":"); if (p >= r[1] + 0 && p <= r[2] + 0) return 1 }
    else if (a[i] ~ /^[0-9]+$/ && a[i] + 0 == p) return 1
  }
  return 0
}
BEGIN { P = ENVIRON["FXP"] + 0; res = 0 }
/^ufw / {
  line = $0; ci = index(line, " comment "); if (ci) line = substr(line, 1, ci - 1)
  n = split(line, t, /[ \t]+/)
  if (t[2] == "route") next
  act = t[2]
  if (act !~ /^(allow|deny|reject|limit)$/) next
  dir = "in"; iface = ""; src = "any"; dst = "any"; dport = ""; app = ""; simple = ""; proto = ""; full = 0; sport = 0; last = ""
  for (i = 3; i <= n; i++) {
    w = t[i]
    if (w == "in" || w == "out") { dir = w; continue }
    if (w == "log" || w == "log-all") continue
    if (w == "on") { iface = t[++i]; full = 1; continue }
    if (w == "from") { src = t[++i]; full = 1; last = "from"; continue }
    if (w == "to") { dst = t[++i]; full = 1; last = "to"; continue }
    if (w == "port") { if (last == "from") sport = 1; else dport = t[i + 1]; i++; continue }
    if (w == "app") { if (last == "from") sport = 1; else app = t[i + 1]; i++; continue }
    if (w == "proto") { proto = t[++i]; continue }
    if (!full && simple == "") simple = w
  }
  if (dir == "out") next
  spec = dport; if (spec == "") spec = app; if (spec == "") spec = simple
  if (proto == "" && index(spec, "/")) { proto = spec; sub(/^[^\/]*\//, "", proto) }
  proto = tolower(proto)
  if (proto != "" && proto != "tcp" && proto != "any") next
  allports = (spec == "")
  anysrc = (src == "any" || src == "0.0.0.0/0" || src == "::/0")
  anydst = (dst == "any" || dst == "0.0.0.0/0" || dst == "::/0")
  if (!allports && !covers(spec, P)) next
  if (act == "allow" || act == "limit") {
    if (allports) next
    if (anysrc && anydst && iface == "" && !sport) { if (res == 0) res = 2; next }
    print "CONFLICT " $0; res = 1; next
  }
  if (!allports || anysrc) { print "CONFLICT " $0; res = 1; next }
  print "NOTE " $0
}
END { print "RESULT " res }'

ufw_guard() {
  local port="$1" line res=0 notes=0
  while IFS= read -r line; do
    case "$line" in
      "CONFLICT "*) warn "与 SSH 端口 ${port} 冲突的规则: ${line#CONFLICT }" ;;
      "NOTE "*)     notes=$(( notes + 1 )) ;;
      "RESULT "*)   res="${line#RESULT }" ;;
    esac
  done < <(LC_ALL=C ufw show added 2>/dev/null | LC_ALL=C FXP="$port" awk "$UFW_GUARD_AWK")
  [ "$notes" -gt 0 ] && [ "$res" -ne 1 ] && info "UFW 里有 ${notes} 条只封个别 IP 的规则（多半是 Fail2ban 加的），不影响 SSH 放行"
  return "$res"
}

ufw_restore() {
  local stage="$1" was="$2"
  [ "$was" -eq 0 ] && ufw --force disable >/dev/null 2>&1
  [ -f "${stage}/user.rules" ] && cp -a "${stage}/user.rules" /etc/ufw/user.rules
  [ -f "${stage}/user6.rules" ] && cp -a "${stage}/user6.rules" /etc/ufw/user6.rules
  fx_managed_revert ufw-default || true
  [ "$was" -eq 1 ] && ufw reload >/dev/null 2>&1
  rm -rf "$stage"
}

cmd_ufw() {
  need_root; need_apt; take_lock
  local extra="" yes=0 ports p rc was=0 conflict=0 stage spec
  local -a todo=() plist=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --ports) opt_val "$1" $#; extra="$2"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  command -v ufw >/dev/null 2>&1 || apt_install ufw
  ufw_is_active && was=1
  ports="$(detect_ssh_ports)"
  p="$(current_conn_port)"
  if [ -n "$p" ]; then case " $ports " in *" $p "*) ;; *) ports="$ports $p" ;; esac; fi
  for p in $ports; do
    ufw_guard "$p"; rc=$?
    case "$rc" in
      0) todo+=("$p") ;;
      2) info "SSH 端口 ${p} 已有放行规则" ;;
      *) conflict=1 ;;
    esac
  done
  [ "$conflict" -eq 0 ] || die "现有 UFW 规则限制了 SSH 端口，为防锁死已停手。请用 ufw status numbered 核对后再启用"
  require_confirm "先放行 SSH 端口（${ports}）再启用 UFW？" y "$yes"
  take_snapshot
  stage="$(mktemp -d)" || die "创建临时目录失败"
  cp -a /etc/ufw/user.rules /etc/ufw/user6.rules "$stage/" 2>/dev/null || true
  if [ ! -d /proc/sys/net/ipv6 ] && grep -q '^IPV6=yes' "$UFW_DEFAULT_CONF" 2>/dev/null; then
    sed 's/^IPV6=yes/IPV6=no/' "$UFW_DEFAULT_CONF" | fx_managed_write ufw-default "$UFW_DEFAULT_CONF" 644 \
      && info "内核已禁用 IPv6，已把 ${UFW_DEFAULT_CONF} 改为 IPV6=no"
  fi
  for p in ${todo[@]+"${todo[@]}"}; do
    ufw allow "${p}/tcp" comment 'Foxvps SSH' >/dev/null || { ufw_restore "$stage" "$was"; die "放行 ${p}/tcp 失败，已还原"; }
  done
  if [ "$was" -eq 0 ]; then
    { ufw default deny incoming >/dev/null && ufw default allow outgoing >/dev/null; } \
      || { ufw_restore "$stage" "$was"; die "设置 UFW 默认策略失败，已还原"; }
  fi
  if [ -n "$extra" ]; then
    IFS=',' read -r -a plist <<< "$extra"
    for p in "${plist[@]}"; do
      p="${p//[[:space:]]/}"
      [ -n "$p" ] || continue
      if is_valid_port "$p"; then spec="$(( 10#$p ))/tcp"
      elif [[ "$p" =~ ^([0-9]+)/(tcp|udp)$ ]] && is_valid_port "${BASH_REMATCH[1]}"; then spec="$p"
      else warn "跳过无效端口: ${p}"; continue
      fi
      ufw allow "$spec" comment 'Foxvps Custom' >/dev/null || warn "放行 ${spec} 失败"
    done
  fi
  if [ "$was" -eq 0 ]; then
    ufw --force enable >/dev/null || { ufw_restore "$stage" "$was"; die "UFW 启用失败，已还原"; }
    fx_mark ufw
  fi
  rm -rf "$stage"
  for p in $ports; do
    LC_ALL=C ufw status 2>/dev/null | grep -qE "^(${p}(/tcp)?|OpenSSH)[[:space:]]" || warn "ufw status 里没看到 ${p}/tcp，请手动核对"
  done
  ok "UFW 已启用，SSH 端口 ${ports} 已放行（云后台安全组要同步放行）"
  ufw status
}

# ── 120 秒限时回退：改 SSH 前存下当前文件，生成不依赖 foxvps 的还原脚本 ─────
REVERT_ID=""; REVERT_SH=""; REVERT_DIR=""; REVERT_MODE=""; REVERT_PID=""; REVERT_SOCK=0; REVERT_DONE=0

revert_prepare() {
  local f i=0
  REVERT_ID="$$"
  REVERT_DIR="/run/foxvps-revert-${REVERT_ID}.d"
  REVERT_SH="/run/foxvps-revert-${REVERT_ID}.sh"
  REVERT_MODE=""; REVERT_DONE=0; REVERT_SOCK=0
  ssh_uses_socket && REVERT_SOCK=1
  rm -rf "$REVERT_DIR"
  mkdir -p "$REVERT_DIR" && chmod 700 "$REVERT_DIR" || return 1
  {
    printf '#!/bin/sh\n# Foxvps 限时回退：%s 秒内没有确认就还原 SSH 配置\n' "$REVERT_SECS"
    for f in "$@"; do
      i=$(( i + 1 ))
      if [ -e "$f" ] || [ -L "$f" ]; then
        cp -a "$f" "${REVERT_DIR}/${i}" || return 1
        printf "cp -a '%s/%s' '%s'\n" "$REVERT_DIR" "$i" "$f"
      else
        printf "rm -f '%s'\n" "$f"
      fi
    done
  } > "$REVERT_SH" && chmod 700 "$REVERT_SH"
}

# revert_unmark_if_new 名称：这次操作才接管的文件，还原时一并清掉托管标记
revert_unmark_if_new() {
  fx_owned "$1" && return 0
  printf "rm -f '%s/%s.owned' '%s/%s.orig' '%s/%s.absent'\n" "$MANAGED_DIR" "$1" "$MANAGED_DIR" "$1" "$MANAGED_DIR" "$1" >> "$REVERT_SH"
}
revert_extra() { printf '%s\n' "$1" >> "$REVERT_SH"; }

revert_finish_script() {
  [ "$REVERT_DONE" -eq 1 ] && return 0
  {
    printf 'systemctl daemon-reload\n'
    if [ "$REVERT_SOCK" -eq 1 ]; then
      printf 'systemctl stop ssh.service 2>/dev/null\nsystemctl restart ssh.socket\n'
    else
      printf 'systemctl restart ssh 2>/dev/null || systemctl restart sshd\n'
    fi
    printf "rm -rf '%s' '%s'\n" "$REVERT_DIR" "$REVERT_SH"
  } >> "$REVERT_SH"
  REVERT_DONE=1
}

revert_arm() {
  local unit="foxvps-revert-${REVERT_ID}"
  revert_finish_script
  systemctl reset-failed "${unit}.timer" "${unit}.service" 9>&- >/dev/null 2>&1 || true
  if command -v systemd-run >/dev/null 2>&1 \
    && systemd-run --quiet --unit="$unit" --on-active="$REVERT_SECS" --timer-property=AccuracySec=1s /bin/sh "$REVERT_SH" 9>&- >/dev/null 2>&1; then
    REVERT_MODE="systemd"
  else
    setsid sh -c "sleep ${REVERT_SECS}; /bin/sh '${REVERT_SH}'" </dev/null >/dev/null 2>&1 9>&- &
    REVERT_PID=$!
    REVERT_MODE="sleep"
  fi
  trap 'revert_now; exit 130' INT
  trap 'revert_now; exit 129' HUP
  trap 'revert_now; exit 143' TERM
}

revert_stop_timer() {
  local unit="foxvps-revert-${REVERT_ID}"
  case "$REVERT_MODE" in
    systemd)
      systemctl stop "${unit}.timer" 9>&- >/dev/null 2>&1 || true
      systemctl reset-failed "${unit}.timer" "${unit}.service" 9>&- >/dev/null 2>&1 || true ;;
    sleep) kill "$REVERT_PID" 2>/dev/null || true ;;
  esac
  REVERT_MODE=""
}

revert_disarm() {
  trap - INT HUP TERM
  revert_stop_timer
  rm -rf "$REVERT_DIR" "$REVERT_SH"
}

revert_now() {
  trap - INT HUP TERM
  [ -f "$REVERT_SH" ] || return 0
  revert_stop_timer
  revert_finish_script
  /bin/sh "$REVERT_SH" 9>&- >/dev/null 2>&1 || true
  rm -rf "$REVERT_DIR" "$REVERT_SH"
  warn "已还原到改动前的 SSH 配置"
}

revert_confirm() {
  local ans=""
  printf '\n'
  warn "请保持当前窗口，另开一个窗口测试：$1"
  info "${REVERT_SECS} 秒内不确认会自动还原；这段时间不要重启 VPS"
  if read -r -t $(( REVERT_SECS - 10 )) -p "  测通后输入 yes 确认（其他输入或超时都会还原）: " ans && [ "$ans" = "yes" ]; then
    revert_disarm
    return 0
  fi
  printf '\n'
  revert_now
  return 1
}

restart_ssh_daemon() {
  systemctl daemon-reload 9>&-
  if ssh_uses_socket; then
    systemctl stop ssh.service 9>&- 2>/dev/null || true
    systemctl restart ssh.socket 9>&-
  else
    systemctl restart ssh 9>&- 2>/dev/null || systemctl restart sshd 9>&-
  fi
}

reload_ssh_daemon() {
  if ssh_uses_socket; then
    systemctl reload ssh 9>&- 2>/dev/null || { systemctl stop ssh.service 9>&- 2>/dev/null; systemctl restart ssh.socket 9>&-; }
  else
    systemctl reload ssh 9>&- 2>/dev/null || systemctl reload sshd 9>&-
  fi
}

sshd_check() {
  local err
  mkdir -p /run/sshd 2>/dev/null || true
  err="$(sshd -t 2>&1)" && return 0
  printf '%s\n' "$err" | sed 's/^/        /' >&2
  return 1
}

# ── ssh-port ──────────────────────────────────────────────────────────────
cmd_ssh_port() {
  need_root; take_lock
  local port="" yes=0 cur rc need_allow=0 other listen i f2b_file=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      *) [ -z "$port" ] || die "未知参数: $1"; port="$1"; shift ;;
    esac
  done
  command -v sshd >/dev/null 2>&1 || die "未找到 sshd"
  warn "云服务器（阿里云、腾讯云、AWS、甲骨文等）要先在网页后台安全组放行新端口；NAT 共享 IPv4 的机器不要改 SSH 端口"
  if [ -z "$port" ]; then
    [ -t 0 ] || die "用法: foxvps ssh-port <端口> [--yes]"
    read -r -p "  新的 SSH 端口（22 或 1024-65535，回车取消）: " port || die "已取消"
    [ -n "$port" ] || die "已取消"
  fi
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || die "端口必须是整数"
  port=$(( 10#$port ))
  { [ "$port" -eq 22 ] || { [ "$port" -ge 1024 ] && [ "$port" -le 65535 ]; }; } || die "端口范围应为 22 或 1024-65535"
  cur="$(detect_ssh_ports)"
  [ "$cur" = "$port" ] && { info "SSH 已经在用端口 ${port}"; return 0; }
  if ufw_is_active; then
    ufw_guard "$port"; rc=$?
    [ "$rc" -eq 1 ] && die "UFW 里有限制端口 ${port} 的规则，为防锁死已停手"
    [ "$rc" -eq 0 ] && need_allow=1
  fi
  other="$(LC_ALL=C grep -rlE '^[[:space:]]*Port[[:space:]]' /etc/ssh/sshd_config /etc/ssh/sshd_config.d 2>/dev/null | grep -vxF "$SSH_PORT_CONF" | tr '\n' ' ')"
  [ -n "$other" ] && warn "这些文件里也写了 Port，SSH 可能同时监听多个端口: ${other}"
  if ssh_uses_socket; then
    listen="$(LC_ALL=C systemctl show -p Listen --value ssh.socket 2>/dev/null | awk '{print $1}')"
    if printf '%s\n' "$listen" | grep -vE '^((\[::\]|0\.0\.0\.0):)?[0-9]+$' | grep -q .; then
      die "ssh.socket 绑定了具体 IP（${listen//$'\n'/ }），为避免改坏监听地址已停手，请手动修改"
    fi
  fi
  require_confirm "把 SSH 端口改为 ${port}？" n "$yes"
  take_snapshot
  fx_owned f2b && [ -f "$F2B_CONF" ] && f2b_file="$F2B_CONF"
  revert_prepare "$SSH_PORT_CONF" "$SSH_SOCKET_DROPIN" "$SSH_SOCKET_DROPIN_LEGACY" ${f2b_file:+"$f2b_file"} || die "保存当前 SSH 配置失败"
  [ -n "$f2b_file" ] && revert_extra "systemctl reload fail2ban >/dev/null 2>&1 || systemctl restart fail2ban >/dev/null 2>&1"
  revert_unmark_if_new ssh-port
  printf 'Port %s\n' "$port" | fx_managed_write ssh-port "$SSH_PORT_CONF" 644 || { revert_now; die "写入 ${SSH_PORT_CONF} 失败"; }
  if [ "$REVERT_SOCK" -eq 1 ]; then
    revert_unmark_if_new ssh-socket
    if [ -d /proc/sys/net/ipv6 ]; then
      printf '[Socket]\nBindIPv6Only=both\nListenStream=\nListenStream=%s\n' "$port"
    else
      printf '[Socket]\nListenStream=\nListenStream=0.0.0.0:%s\n' "$port"
    fi | fx_managed_write ssh-socket "$SSH_SOCKET_DROPIN" 644 || { revert_now; die "写入 ${SSH_SOCKET_DROPIN} 失败"; }
    rm -f "$SSH_SOCKET_DROPIN_LEGACY"
  fi
  sshd_check || { revert_now; die "sshd -t 校验失败，SSH 端口没改"; }
  if [ "$need_allow" -eq 1 ]; then
    ufw allow "${port}/tcp" comment 'Foxvps SSH' >/dev/null || { revert_now; die "UFW 放行 ${port}/tcp 失败，SSH 端口没改"; }
    revert_extra "ufw --force delete allow ${port}/tcp >/dev/null 2>&1"
  fi
  if [ "$yes" -eq 1 ]; then revert_finish_script; else revert_arm; fi
  restart_ssh_daemon || { revert_now; die "重启 SSH 失败，已还原"; }
  for i in 1 2 3 4 5; do
    LC_ALL=C ss -Htln "sport = :${port}" 2>/dev/null | grep -q . && break
    sleep 1
  done
  if ! LC_ALL=C ss -Htln "sport = :${port}" 2>/dev/null | grep -q .; then
    revert_now; f2b_sync_ports; die "新端口 ${port} 没有在监听，已还原"
  fi
  f2b_sync_ports
  if [ "$yes" -eq 1 ]; then
    rm -rf "$REVERT_DIR" "$REVERT_SH"
  elif ! revert_confirm "ssh -p ${port} root@<服务器IP>"; then
    f2b_sync_ports
    die "没有确认，SSH 端口保持原样"
  fi
  ok "SSH 端口已改为 ${port}"
  info "旧端口的放行规则确认不用后可以删掉，例如: ufw delete allow 22/tcp"
}

# ── ssh-key：导入公钥 / 关闭密码登录 ──────────────────────────────────────
ak_has_cloudinit_stub() {
  [ -f "$1" ] && [ ! -L "$1" ] && LC_ALL=C grep -qiE 'command="[^"]*(Please login as the user|exit 142)' "$1" 2>/dev/null
}

KEY_TYPES_RE='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)$'

# 用户的 authorized_keys 路径（按 sshd -T 展开 %h %u %%）
ak_files_for() {
  local user="$1" home="$2" tok
  for tok in $(sshd_remote_cfg "$user" | awk '$1=="authorizedkeysfile"{for(i=2;i<=NF;i++) print $i}'); do
    [ "$tok" = "none" ] && continue
    tok="${tok//%h/$home}"; tok="${tok//%u/$user}"; tok="${tok//%%/%}"
    case "$tok" in /*) printf '%s\n' "$tok" ;; *) printf '%s/%s\n' "$home" "$tok" ;; esac
  done
}

# 至少一行不带选项、能通过 ssh-keygen 校验的公钥才算能用
has_usable_key() {
  local f="$1" line
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  while IFS= read -r line; do
    printf '%s\n' "$line" | ssh-keygen -l -f - >/dev/null 2>&1 && return 0
  done < <(LC_ALL=C FXRE="$KEY_TYPES_RE" awk '{sub(/\r$/, "")} $1 ~ ENVIRON["FXRE"] && NF >= 2' "$f")
  return 1
}

write_pubkey() {
  local user="$1" home="$2" key="$3" rc=0
  runuser -u "$user" -- sh -c '
    set -eu; umask 077; d="$1/.ssh"; f="$d/authorized_keys"
    [ ! -L "$d" ] && [ ! -L "$f" ] || exit 2
    mkdir -p "$d"; chmod 700 "$d"; [ -f "$f" ] || : > "$f"; chmod 600 "$f"
    grep -qxF "$2" "$f" && exit 10
    if [ -s "$f" ] && [ "$(tail -c 1 "$f" | wc -l)" -eq 0 ]; then printf "\n" >> "$f"; fi
    printf "%s\n" "$2" >> "$f"
  ' _ "$home" "$key" 9>&- || rc=$?
  case "$rc" in
    0)  ok "已写入公钥到 ${home}/.ssh/authorized_keys" ;;
    10) info "这把公钥已经在 ${home}/.ssh/authorized_keys 里" ;;
    *)  die "写入公钥失败（目录或文件可能是符号链接，或权限异常）" ;;
  esac
}

cmd_ssh_key() {
  need_root; take_lock
  local user="root" explicit=0 pubkey="" disable=0 yes=0 permit home f usable="" ctx c
  while [ $# -gt 0 ]; do
    case "$1" in
      --user) opt_val "$1" $#; user="$2"; explicit=1; shift 2 ;;
      --pubkey) opt_val "$1" $#; pubkey="$2"; shift 2 ;;
      --disable-password) disable=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  [ -n "$pubkey" ] || [ "$disable" -eq 1 ] || die "用法: foxvps ssh-key [--user 用户] [--pubkey \"公钥\"] [--disable-password] [--yes]"
  command -v ssh-keygen >/dev/null 2>&1 || die "未找到 ssh-keygen"
  permit="$(sshd_dump_config | cfg_val permitrootlogin)"
  if [ "$explicit" -eq 0 ] && { [ "$permit" = "no" ] || [ "$permit" = "forced-commands-only" ] || ak_has_cloudinit_stub /root/.ssh/authorized_keys; }; then
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
      user="$SUDO_USER"
      info "root 不能直接登录（PermitRootLogin=${permit:-?} 或 cloud-init 占位），目标用户改为 ${user}"
    else
      die "root 不能直接登录（PermitRootLogin=${permit:-?} 或 cloud-init 占位），请用 --user 指定能登录的用户"
    fi
  fi
  home="$(getent passwd "$user" | cut -d: -f6)"
  [ -n "$home" ] && [ -d "$home" ] && [ ! -L "$home" ] || die "用户不存在或主目录无效: ${user}"

  if [ -n "$pubkey" ]; then
    case "$pubkey" in *$'\n'*|*$'\r'*|-*) die "公钥格式无效，应为 .pub 文件里的整行内容" ;; esac
    printf '%s\n' "$pubkey" | ssh-keygen -l -f - >/dev/null 2>&1 || die "公钥校验失败（ssh-keygen 不认），请粘贴 .pub 文件里的整行"
    write_pubkey "$user" "$home" "$pubkey"
  fi
  [ "$disable" -eq 1 ] || return 0

  if [ "$user" = "root" ]; then
    case "$permit" in no|forced-commands-only) die "PermitRootLogin=${permit}，root 无法用密钥登录，已拒绝关闭密码登录" ;; esac
  fi
  [ "$(sshd_remote_cfg "$user" | cfg_val pubkeyauthentication)" = "no" ] && die "sshd 关闭了公钥登录（PubkeyAuthentication no），已拒绝关闭密码登录"
  if [ -d "${home}/.ssh" ] && [ ! -L "${home}/.ssh" ]; then
    chmod go-w "$home" 2>/dev/null || true
    chmod 700 "${home}/.ssh" && chown "$user" "${home}/.ssh" 2>/dev/null || true
  fi
  while IFS= read -r f; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    chmod 600 "$f" 2>/dev/null || true
    [ "$(stat -c %U "$f" 2>/dev/null)" = "root" ] || chown "$user" "$f" 2>/dev/null || true
    has_usable_key "$f" && { usable="$f"; break; }
  done < <(ak_files_for "$user" "$home")
  [ -n "$usable" ] || die "没找到 ${user} 能用的公钥（要求不带 from= / command= 等选项、能通过 ssh-keygen 校验），已拒绝关闭密码登录"
  info "找到可用公钥: ${usable}"
  warn "关闭前请确认已经能用密钥登录 ${user}"
  require_confirm "关闭 SSH 密码登录（含键盘交互认证）？" n "$yes"
  take_snapshot
  revert_prepare "$SSH_AUTH_CONF" || die "保存当前 SSH 配置失败"
  revert_unmark_if_new ssh-auth
  printf 'PubkeyAuthentication yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' \
    | fx_managed_write ssh-auth "$SSH_AUTH_CONF" 644 || { revert_now; die "写入 ${SSH_AUTH_CONF} 失败"; }
  sshd_check || { revert_now; die "sshd -t 校验失败，密码登录没改"; }
  if [ "$yes" -eq 1 ]; then revert_finish_script; else revert_arm; fi
  reload_ssh_daemon || { revert_now; die "重载 SSH 失败，已还原"; }
  for ctx in "$user" nobody; do
    c="$(sshd_remote_cfg "$ctx")"
    if [ "$(printf '%s\n' "$c" | cfg_val passwordauthentication)" != "no" ] \
      || [ "$(printf '%s\n' "$c" | cfg_val kbdinteractiveauthentication)" = "yes" ]; then
      revert_now
      die "有更早生效的配置把密码登录又打开了（常见于其他 drop-in 或 Match 段），已还原。可用 grep -ri PasswordAuthentication /etc/ssh/ 查找"
    fi
  done
  if [ "$yes" -eq 1 ]; then
    rm -rf "$REVERT_DIR" "$REVERT_SH"
  else
    revert_confirm "ssh ${user}@<服务器IP>（用密钥登录）" || die "没有确认，密码登录保持开启"
  fi
  ok "已关闭 SSH 密码登录，只能用密钥登录 ${user}"
}

# ── fail2ban ──────────────────────────────────────────────────────────────
f2b_sync_ports() {
  fx_owned f2b && [ -f "$F2B_CONF" ] || return 0
  FXP="$(detect_ssh_ports | tr ' ' ',')" awk '/^[[:space:]]*port[[:space:]]*=/ {print "port = " ENVIRON["FXP"]; next} {print}' "$F2B_CONF" \
    | fx_write_atomic "$F2B_CONF" 644 || return 1
  if systemctl is-active --quiet fail2ban 2>/dev/null; then
    systemctl reload fail2ban 9>&- >/dev/null 2>&1 || systemctl restart fail2ban 9>&- >/dev/null 2>&1 || true
  fi
  return 0
}

cmd_fail2ban() {
  need_root; need_apt; take_lock
  local port_arg="auto" ports="" p banact banall i
  local -a pkgs=() plist=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --port) opt_val "$1" $#; port_arg="$2"; shift 2 ;;
      *) die "未知参数: $1" ;;
    esac
  done
  if [ "$port_arg" = "auto" ]; then
    ports="$(detect_ssh_ports | tr ' ' ',')"
  else
    IFS=',' read -r -a plist <<< "$port_arg"
    for p in "${plist[@]}"; do
      p="${p//[[:space:]]/}"
      is_valid_port "$p" || die "--port 包含无效端口: ${p}"
      ports+="${ports:+,}$(( 10#$p ))"
    done
    [ -n "$ports" ] || die "--port 格式无效（示例: auto、22 或 22,2222）"
  fi
  command -v fail2ban-client >/dev/null 2>&1 || pkgs+=(fail2ban)
  python3 -c 'import systemd.journal' >/dev/null 2>&1 || pkgs+=(python3-systemd)
  if ufw_is_active; then
    banact="ufw"; banall="ufw"
  else
    banact="nftables"; banall="nftables[type=allports]"
    command -v nft >/dev/null 2>&1 || pkgs+=(nftables)
  fi
  take_snapshot
  [ "${#pkgs[@]}" -gt 0 ] && apt_install "${pkgs[@]}"
  printf '[sshd]\nenabled = true\nbackend = systemd\nbanaction = %s\nbanaction_allports = %s\nport = %s\nmaxretry = 3\nfindtime = 10m\nbantime = 24h\n' \
    "$banact" "$banall" "$ports" | fx_managed_write f2b "$F2B_CONF" 644 || die "写入 ${F2B_CONF} 失败"
  systemctl enable fail2ban 9>&- >/dev/null 2>&1 || true
  systemctl restart fail2ban 9>&- || die "启动 fail2ban 失败，请运行 journalctl -u fail2ban -n 30 排查"
  for i in 1 2 3 4 5 6 7 8; do
    fail2ban-client status sshd >/dev/null 2>&1 && { ok "Fail2ban 已启动（systemd 后端，封禁走 ${banact}，端口 ${ports}）"; return 0; }
    sleep 1
  done
  warn "fail2ban 已启动，但 sshd 监狱 8 秒内没就绪，请用 fail2ban-client status sshd 查看"
  return 1
}

# ── zram / swap ───────────────────────────────────────────────────────────
reapply_managed_sysctls() {
  local f
  for f in "$SYSCTL_BBR" "$SYSCTL_TCP" "$SYSCTL_MEM"; do
    [ -f "$f" ] && sysctl -p "$f" >/dev/null 2>&1
  done
  return 0
}

restore_vm_sysctl() {
  local sw pc
  sysctl --system >/dev/null 2>&1 || true
  sw="$(snap_get SYSCTL_vm_swappiness)"; pc="$(snap_get SYSCTL_vm_page_cluster)"
  [ -n "$sw" ] && sysctl -qw "vm.swappiness=${sw}" 2>/dev/null
  [ -n "$pc" ] && sysctl -qw "vm.page-cluster=${pc}" 2>/dev/null
  reapply_managed_sysctls
}

sysctl_conf_warn() {
  local k hits=""
  [ -f /etc/sysctl.conf ] || return 0
  for k in "$@"; do
    grep -qE "^[[:space:]]*${k//./\\.}[[:space:]]*=" /etc/sysctl.conf 2>/dev/null && hits+=" $k"
  done
  [ -n "$hits" ] && warn "/etc/sysctl.conf 里也设置了${hits}，重启后可能覆盖 Foxvps 的值，建议删掉那几行"
  return 0
}

restart_zram_units() {
  systemctl daemon-reload 9>&-
  systemctl restart systemd-zram-setup@zram0.service 9>&- >/dev/null 2>&1 || true
  swapon --show=NAME --noheadings 2>/dev/null | grep -qx /dev/zram0 || systemctl start dev-zram0.swap 9>&- >/dev/null 2>&1 || true
}

zram_stop() {
  systemctl stop dev-zram0.swap 9>&- >/dev/null 2>&1 || true
  systemctl stop systemd-zram-setup@zram0.service 9>&- >/dev/null 2>&1 || true
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx /dev/zram0; then
    swapoff /dev/zram0 || return 1
  fi
  [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null
  return 0
}

zram_off() {
  fx_owned zram || { info "没有 Foxvps 配置的 ZRAM"; return 0; }
  zram_stop || die "swapoff /dev/zram0 失败（可能物理内存不够），配置保持不变"
  fx_managed_revert zram || die "还原 ${ZRAM_CONF} 失败"
  if grep -q 'foxvps-zram' "$SYSCTL_MEM" 2>/dev/null; then fx_managed_revert mem || warn "还原 ${SYSCTL_MEM} 失败"; fi
  systemctl daemon-reload 9>&-
  [ -f "$ZRAM_CONF" ] && restart_zram_units
  restore_vm_sysctl
  cleanup_snapshot_if_idle
  ok "ZRAM 已关闭，内存参数已恢复"
}

cmd_zram() {
  need_root; take_lock
  case "${1:-}" in
    --off) zram_off; return ;;
    "") ;;
    *) die "未知参数: $1（用法: foxvps zram [--off]）" ;;
  esac
  is_container_virt && die "容器虚拟化（$(detect_virt)）不能自建 ZRAM"
  [ -z "$(active_non_zram_swap)" ] || die "已有磁盘 Swap（$(active_non_zram_swap | tr '\n' ' ')），不建议再叠 ZRAM，请先关闭磁盘 Swap"
  zram_supported || die "内核没有 zram 模块，请改用 foxvps swap"
  need_apt
  pkg_installed systemd-zram-generator || apt_install systemd-zram-generator
  local algo="zstd" avail
  modprobe zram 2>/dev/null || true
  avail="$(tr -d '[]' 2>/dev/null < /sys/block/zram0/comp_algorithm)"
  if [ -n "$avail" ] && ! printf ' %s ' "$avail" | grep -q ' zstd '; then
    algo="lz4"
    warn "内核不支持 zstd 压缩，改用 lz4"
  fi
  take_snapshot
  zram_stop || die "无法关闭现有的 /dev/zram0（可能内存不够），已中止"
  printf '[zram0]\nzram-size = ram / 2\ncompression-algorithm = %s\nswap-priority = 100\nfs-type = swap\n' "$algo" \
    | fx_managed_write zram "$ZRAM_CONF" 644 || die "写入 ${ZRAM_CONF} 失败"
  printf '# foxvps-zram\nvm.swappiness = 100\nvm.page-cluster = 0\n' | fx_managed_write mem "$SYSCTL_MEM" 644 \
    || { fx_managed_revert zram; die "写入 ${SYSCTL_MEM} 失败"; }
  restart_zram_units
  if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx /dev/zram0; then
    fx_managed_revert zram; fx_managed_revert mem
    systemctl daemon-reload 9>&-
    [ -f "$ZRAM_CONF" ] && restart_zram_units
    restore_vm_sysctl
    cleanup_snapshot_if_idle
    die "ZRAM 启用失败，已还原配置，可以改用 foxvps swap --size 2G"
  fi
  sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || true
  sysctl_conf_warn vm.swappiness vm.page-cluster
  ok "ZRAM 已启用（${algo}，内存的一半，swappiness=100）"
}

parse_size_mb() {
  local v="$1"
  case "$v" in
    *[Mm]) v="${v%[Mm]}"; [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$(( 10#$v ))" ;;
    *[Gg]) v="${v%[Gg]}"; [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$(( 10#$v * 1024 ))" ;;
    *)     [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$(( 10#$v * 1024 ))" ;;
  esac
}

swap_create() {
  local mb="$1" fs
  fs="$(detect_root_fstype)"
  if [ "$fs" = "btrfs" ] && command -v btrfs >/dev/null 2>&1 \
    && btrfs filesystem mkswapfile --size "${mb}m" "$SWAPFILE" >/dev/null 2>&1; then
    :
  else
    rm -f "$SWAPFILE"
    install -m 600 /dev/null "$SWAPFILE" || return 1
    if [ "$fs" = "btrfs" ]; then
      chattr +C "$SWAPFILE" 2>/dev/null || warn "btrfs 上没能执行 chattr +C"
      dd if=/dev/zero of="$SWAPFILE" bs=1M count="$mb" status=none || return 1
    else
      fallocate -l "${mb}M" "$SWAPFILE" 2>/dev/null || dd if=/dev/zero of="$SWAPFILE" bs=1M count="$mb" status=none || return 1
    fi
  fi
  chmod 600 "$SWAPFILE" && mkswap "$SWAPFILE" >/dev/null 2>&1 && swapon "$SWAPFILE"
}

swap_off() {
  fx_owned swapfile || die "没有 Foxvps 创建 Swap 的记录，为防误删已停止"
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
    swapoff "$SWAPFILE" || die "swapoff ${SWAPFILE} 失败（可能内存紧张）"
  fi
  if grep -qE '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
    awk '!/^\/swapfile[[:space:]]/' /etc/fstab | fx_write_atomic /etc/fstab 644 || die "更新 /etc/fstab 失败，没有删除 ${SWAPFILE}"
  fi
  rm -f "$SWAPFILE" || die "删除 ${SWAPFILE} 失败"
  if grep -q 'foxvps-swap' "$SYSCTL_MEM" 2>/dev/null; then fx_managed_revert mem || warn "还原 ${SYSCTL_MEM} 失败"; fi
  fx_unmark swapfile
  restore_vm_sysctl
  cleanup_snapshot_if_idle
  ok "已关闭并删除 Foxvps 创建的 ${SWAPFILE}"
}

cmd_swap() {
  need_root; take_lock
  local size="2G" off=0 mb avail
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) opt_val "$1" $#; size="$2"; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  if [ "$off" -eq 1 ]; then swap_off; return; fi
  is_container_virt && die "容器虚拟化（$(detect_virt)）通常无权挂载 Swap"
  [ -z "$(active_zram_swap)" ] || die "ZRAM 正在运行，不建议再叠磁盘 Swap，请先运行 foxvps zram --off"
  mb="$(parse_size_mb "$size")"
  [ -n "$mb" ] || die "--size 格式无效，示例: 512M、1G、2G"
  { [ "$mb" -ge 256 ] && [ "$mb" -le 16384 ]; } || die "Swap 大小限制在 256M 到 16G 之间"
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
    fx_owned swapfile && { info "${SWAPFILE} 已启用（Foxvps 创建），跳过"; return 0; }
    die "${SWAPFILE} 已存在且不是 Foxvps 创建的，不覆盖"
  fi
  { [ -e "$SWAPFILE" ] || [ -L "$SWAPFILE" ]; } && die "${SWAPFILE} 已存在但没有启用，请先确认它的用途"
  avail="$(detect_root_avail_mb)"
  [ "${avail:-0}" -ge $(( mb + 1024 )) ] || die "根分区只剩 ${avail}MB，创建 ${mb}MB Swap 后余量不足 1GB"
  take_snapshot
  fx_mark swapfile "$SWAPFILE" || die "写入托管标记失败"
  info "创建 ${mb}MB Swap 文件 ${SWAPFILE}..."
  if ! swap_create "$mb"; then
    swapoff "$SWAPFILE" 2>/dev/null; rm -f "$SWAPFILE"; fx_unmark swapfile; cleanup_snapshot_if_idle
    die "创建 Swap 失败，已清理"
  fi
  grep -qE '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null || append_line /etc/fstab '/swapfile none swap sw 0 0' \
    || warn "写入 /etc/fstab 失败，重启后需要手动 swapon ${SWAPFILE}"
  printf '# foxvps-swap\nvm.swappiness = 10\n' | fx_managed_write mem "$SYSCTL_MEM" 644 || warn "写入 ${SYSCTL_MEM} 失败"
  sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || true
  sysctl_conf_warn vm.swappiness
  ok "Swap 已启用（${mb}MB，swappiness=10）"
}

# ── bbr：原生 BBR + fq，不换内核 ──────────────────────────────────────────
apply_fq() {
  local iface="$1" cur h
  [ -n "$iface" ] && command -v tc >/dev/null 2>&1 || { warn "没检测到出口网卡或 tc，重启后按 default_qdisc=fq 生效"; return 1; }
  iface_uses_fq "$iface" && return 0
  iface_has_custom_shaper "$iface" && { warn "网卡 ${iface} 上有自定义限速队列，只写入 default_qdisc=fq，不动现有队列"; return 1; }
  cur="$(detect_root_qdisc "$iface")"
  if [ "$cur" = "mq" ]; then
    tc qdisc replace dev "$iface" root mq 2>/dev/null || true
    if ! iface_uses_fq "$iface"; then
      for h in $(LC_ALL=C tc qdisc show dev "$iface" 2>/dev/null | awk '$1=="qdisc" && $2!="ingress" && $2!="clsact" && $0 !~ / root / {for(i=1;i<NF;i++) if($i=="parent") print $(i+1)}'); do
        tc qdisc replace dev "$iface" parent "$h" fq 2>/dev/null || true
      done
    fi
    iface_uses_fq "$iface" && { ok "网卡 ${iface} 保留 mq 多队列，子队列已切换为 fq"; return 0; }
    warn "多队列网卡 ${iface} 没能即时全部切到 fq，重启后生效"
    return 1
  fi
  tc qdisc replace dev "$iface" root fq 2>/dev/null && { ok "网卡 ${iface} 队列已从 ${cur} 切换为 fq"; return 0; }
  warn "没能即时切换网卡 ${iface} 的队列，重启后生效"
  return 1
}

cmd_bbr() {
  need_root; take_lock
  [ $# -eq 0 ] || die "未知参数: $1（撤销请用 foxvps rollback）"
  is_container_virt && die "容器虚拟化（$(detect_virt)）改不了内核 BBR 参数"
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr || die "内核不支持原生 BBR（需要 Linux 4.9 以上）"
  take_snapshot
  printf '# foxvps-bbr（原生 BBRv1 + fq，不换内核）\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n' \
    | fx_managed_write bbr "$SYSCTL_BBR" 644 || die "写入 ${SYSCTL_BBR} 失败"
  sysctl -p "$SYSCTL_BBR" >/dev/null 2>&1 || true
  if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" != "bbr" ]; then
    fx_managed_revert bbr
    sysctl_restore_net
    cleanup_snapshot_if_idle
    die "启用 BBR 失败（可能受容器或内核权限限制），已还原"
  fi
  sysctl_conf_warn net.core.default_qdisc net.ipv4.tcp_congestion_control
  if [ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" != "fq" ]; then
    warn "default_qdisc 没有生效为 fq（可能缺少 sch_fq 模块），BBR 已启用"
    return 1
  fi
  apply_fq "$(detect_default_iface)"
  ok "原生 BBR + fq 已启用"
}

# 按快照恢复拥塞控制和 default_qdisc（手动 TCP 调优文件设置了同名项时跳过）
sysctl_restore_net() {
  local v
  sysctl --system >/dev/null 2>&1 || true
  if ! grep -qs 'tcp_congestion_control' "$SYSCTL_TCP"; then
    v="$(snap_get SYSCTL_net_ipv4_tcp_congestion_control)"; [ -n "$v" ] && sysctl -qw "net.ipv4.tcp_congestion_control=${v}" 2>/dev/null
  fi
  if ! grep -qs 'default_qdisc' "$SYSCTL_TCP"; then
    v="$(snap_get SYSCTL_net_core_default_qdisc)"; [ -n "$v" ] && sysctl -qw "net.core.default_qdisc=${v}" 2>/dev/null
  fi
  reapply_managed_sysctls
}

# 按快照恢复网卡根队列（有自定义整形时不动）
qdisc_restore() {
  local iface q
  iface="$(snap_get DEFAULT_IFACE)"; q="$(snap_get ROOT_QDISC)"
  [ -n "$iface" ] && [ -n "$q" ] && command -v tc >/dev/null 2>&1 || return 0
  grep -qs 'default_qdisc' "$SYSCTL_TCP" && return 0
  if [ "$(snap_get QDISC_HAS_CUSTOM_SHAPER)" = "1" ] || iface_has_custom_shaper "$iface"; then
    warn "网卡 ${iface} 有自定义限速队列，不自动重置 qdisc"
    return 0
  fi
  case "$q" in
    mq) tc qdisc replace dev "$iface" root mq 2>/dev/null && tc qdisc del dev "$iface" root 2>/dev/null ;;
    pfifo_fast|noqueue|unknown) tc qdisc del dev "$iface" root 2>/dev/null ;;
    fq|fq_codel|codel|sfq|pfifo|bfifo|pie|fq_pie) tc qdisc replace dev "$iface" root "$q" 2>/dev/null ;;
    *) warn "原来的网卡队列是 ${q}，无法自动还原，重启后恢复" ;;
  esac
  return 0
}

# ── docker / tools：调用上游脚本 ──────────────────────────────────────────
cmd_docker() {
  need_root; take_lock
  local region="auto" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --region) opt_val "$1" $#; region="$2"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  case "$region" in auto|global|cn) ;; *) die "--region 只支持 auto / global / cn" ;; esac
  if command -v docker >/dev/null 2>&1; then
    info "已安装 Docker: $(docker --version 2>/dev/null)"
    [ "$yes" -eq 1 ] && { info "已跳过重装"; return 0; }
    warn "重跑安装脚本可能会重启 Docker，运行中的容器会受影响"
    confirm "仍要重新安装吗？" n || { info "已取消"; return 0; }
  fi
  if [ "$region" = "auto" ]; then
    region="$(detect_docker_region)"
    if [ "$region" = "cn" ]; then info "按软件源判断在大陆，使用 LinuxMirrors"; else info "按软件源判断在海外，使用 get.docker.com"; fi
  fi
  if [ "$region" = "cn" ]; then
    require_confirm "从 https://linuxmirrors.cn/docker.sh 下载并以 root 执行 Docker 安装脚本？" n "$yes"
    if [ "$yes" -eq 1 ]; then
      fx_run_remote bash https://linuxmirrors.cn/docker.sh -- --source mirrors.aliyun.com/docker-ce \
        --source-registry registry.hub.docker.com --protocol https --use-intranet-source false \
        --install-latest true --close-firewall false --ignore-backup-tips || die "LinuxMirrors 安装 Docker 失败"
    else
      fx_run_remote bash https://linuxmirrors.cn/docker.sh -- --protocol https --close-firewall false || die "LinuxMirrors 安装 Docker 失败"
    fi
  else
    require_confirm "从 https://get.docker.com 下载并以 root 执行 Docker 官方安装脚本？" n "$yes"
    fx_run_remote sh https://get.docker.com || die "Docker 安装失败（大陆机器可以改用 --region cn）"
  fi
  systemctl enable docker --now 9>&- >/dev/null 2>&1 || true
  docker compose version 2>/dev/null || true
  warn "Docker 映射的端口会绕过 UFW。内部服务请绑定 127.0.0.1，例如 -p 127.0.0.1:5432:5432"
}

cmd_tools() {
  local name="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      -*) die "未知参数: $1" ;;
      *) [ -z "$name" ] || die "未知参数: $1"; name="$1"; shift ;;
    esac
  done
  case "$name" in
    bench)
      require_confirm "下载并执行 bench.sh（github.com/teddysun/across，1-3 分钟）？" n "$yes"
      fx_run_remote bash https://raw.githubusercontent.com/teddysun/across/master/bench.sh ;;
    nexttrace)
      need_root; take_lock
      require_confirm "下载并以 root 执行 NextTrace 安装脚本（github.com/nxtrace/NTrace-core）？" n "$yes"
      fx_run_remote sh https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh https://nxtrace.org/nt \
        || { warn "NextTrace 没装好（大陆拉取 GitHub 较慢，可以稍后重试）"; return 1; }
      info "查三网回程: nexttrace 101.227.255.45 | nexttrace 202.106.0.20 | nexttrace 211.136.192.6" ;;
    nodequality)
      need_root; take_lock
      require_confirm "下载并以 root 执行 NodeQuality 综合测试（run.NodeQuality.com，15-20 分钟）？" n "$yes"
      fx_run_remote bash https://run.NodeQuality.com || info "NodeQuality 已结束（上游脚本收尾时常返回 1，跑完了可以忽略）"
      info "公开测试结果前记得遮挡 IP 和主机名" ;;
    *) die "可用工具: bench / nexttrace / nodequality" ;;
  esac
}

# ── mirror：切换 / 还原系统软件源 ─────────────────────────────────────────
mirror_label() {
  case "$1" in
    official) printf '官方源' ;; aliyun) printf '阿里云' ;; tuna) printf '清华 TUNA' ;;
    ustc) printf '中科大 USTC' ;; tencent) printf '腾讯云' ;; *) printf '%s' "$1" ;;
  esac
}

# 备份会被换源改动的文件：清单每行“备份名<TAB>原路径”，原来不存在的记 .absent
apt_save_state() {
  local dir="$1" f i=0
  rm -rf "$dir"
  mkdir -p "$dir" && : > "${dir}/.manifest" || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    i=$(( i + 1 ))
    if [ -e "$f" ] || [ -L "$f" ]; then cp -a "$f" "${dir}/f${i}" || return 1
    else : > "${dir}/f${i}.absent" || return 1
    fi
    printf 'f%s\t%s\n' "$i" "$f" >> "${dir}/.manifest" || return 1
  done < <({ printf '%s\n' /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/ubuntu.sources; fx_distro_files; } | awk '!seen[$0]++')
}

apt_restore_state() {
  local dir="$1" b f rc=0
  [ -s "${dir}/.manifest" ] || return 1
  while IFS=$'\t' read -r b f; do
    [ -n "$b" ] && [ -n "$f" ] || continue
    if [ -e "${dir}/${b}" ] || [ -L "${dir}/${b}" ]; then fx_restore_file "${dir}/${b}" "$f" || rc=1
    elif [ -f "${dir}/${b}.absent" ]; then rm -f "$f" || rc=1
    fi
  done < "${dir}/.manifest"
  return "$rc"
}

mirror_write() {
  local os="$1" code="$2" arch="$3" key="$4" host="" main sec comps keyring target path types="deb" keep okeep f
  local -a others=()
  case "$key" in
    aliyun) host="mirrors.aliyun.com" ;; tuna) host="mirrors.tuna.tsinghua.edu.cn" ;;
    ustc) host="mirrors.ustc.edu.cn" ;; tencent) host="mirrors.cloud.tencent.com" ;;
  esac
  if [ "$os" = "debian" ]; then
    [ "$key" = "official" ] && host="deb.debian.org"
    main="https://${host}/debian"; sec="https://${host}/debian-security"
    comps="main contrib non-free non-free-firmware"
    keyring="/usr/share/keyrings/debian-archive-keyring.gpg"
    [ -f /usr/share/keyrings/debian-archive-keyring.pgp ] && keyring="/usr/share/keyrings/debian-archive-keyring.pgp"
    target="/etc/apt/sources.list.d/debian.sources"
  else
    path="ubuntu"; case "$arch" in amd64|i386) ;; *) path="ubuntu-ports" ;; esac
    if [ "$key" != "official" ]; then main="https://${host}/${path}"; sec="$main"
    elif [ "$path" = "ubuntu" ]; then main="https://archive.ubuntu.com/ubuntu"; sec="https://security.ubuntu.com/ubuntu"
    else main="https://ports.ubuntu.com/ubuntu-ports"; sec="$main"
    fi
    comps="main restricted universe multiverse"
    keyring="/usr/share/keyrings/ubuntu-archive-keyring.gpg"
    target="/etc/apt/sources.list.d/ubuntu.sources"
  fi
  while IFS= read -r f; do
    grep -qsE '^[[:space:]]*deb-src[[:space:]]|^Types:.*deb-src' "$f" && types="deb deb-src"
    [ "$f" = "$target" ] || others+=("$f")
  done < <(fx_distro_files)
  keep=""; [ -f "$target" ] && keep="$(fx_apt_scan keep "$target")"
  {
    printf '# Managed by Foxvps mirror (%s)\n' "$key"
    printf 'Types: %s\nURIs: %s\nSuites: %s %s-updates %s-backports\nComponents: %s\n' "$types" "$main" "$code" "$code" "$code" "$comps"
    if [ -f "$keyring" ]; then printf 'Signed-By: %s\n' "$keyring"; fi
    printf '\nTypes: %s\nURIs: %s\nSuites: %s-security\nComponents: %s\n' "$types" "$sec" "$code" "$comps"
    if [ -f "$keyring" ]; then printf 'Signed-By: %s\n' "$keyring"; fi
    if [ -n "$keep" ]; then printf '\n%s\n' "$keep"; fi
  } | fx_write_atomic "$target" 644 || return 1
  [ -n "$keep" ] && info "已保留 ${target} 里的注释和第三方源段"
  for f in ${others[@]+"${others[@]}"}; do
    okeep="$(fx_apt_scan keep "$f")"
    printf '%s\n' "${okeep:-# Disabled by Foxvps mirror (original backed up)}" | fx_write_atomic "$f" 644 || return 1
  done
  return 0
}

cmd_mirror() {
  local target="" yes=0 os code arch c tmp first=0
  while [ $# -gt 0 ]; do
    case "$1" in
      official|aliyun|tuna|ustc|tencent|restore|status) [ -z "$target" ] || die "重复参数: $1"; target="$1"; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1（可选: official / aliyun / tuna / ustc / tencent / restore / status）" ;;
    esac
  done
  os="$(os_release_get ID)"; code="$(os_release_get VERSION_CODENAME)"
  arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
  if [ -z "$target" ]; then
    if [ -t 0 ] && [ "$(id -u)" -eq 0 ]; then
      printf '\n'
      box_top "切换系统软件源"
      kv "系统" "${os} ${code} ${G_DOT} ${arch}"
      kv "当前源" "$(apt_mirror_summary)"
      box_bot
      printf '\n'
      menu_item 1 "阿里云" "mirrors.aliyun.com"
      menu_item 2 "清华 TUNA" "mirrors.tuna.tsinghua.edu.cn"
      menu_item 3 "中科大 USTC" "mirrors.ustc.edu.cn"
      menu_item 4 "腾讯云" "mirrors.cloud.tencent.com"
      menu_item 5 "官方源" "deb.debian.org / archive.ubuntu.com"
      menu_item 6 "还原" "恢复换源前的软件源"
      menu_item 0 "返回" ""
      c="$(menu_read)" || return 0
      case "$c" in
        1) target="aliyun" ;; 2) target="tuna" ;; 3) target="ustc" ;; 4) target="tencent" ;;
        5) target="official" ;; 6) target="restore" ;; *) return 0 ;;
      esac
    else
      target="status"
    fi
  fi
  if [ "$target" = "status" ]; then
    box_top "系统软件源"
    kv "系统" "${os:-?} ${code:-?} ${G_DOT} ${arch}"
    kv "当前源" "$(apt_mirror_summary)"
    if fx_owned apt; then kv "备份" "有（foxvps mirror restore 可还原）"; else kv "备份" "$(dim_w '无（还没换过源）')"; fi
    box_bot
    return 0
  fi
  need_root; need_apt; take_lock
  if [ "$target" = "restore" ]; then
    fx_owned apt && [ -d "${MANAGED_DIR}/apt" ] || die "没有 Foxvps 换源前的备份"
    apt_restore_state "${MANAGED_DIR}/apt" || die "还原软件源失败（备份保留在 ${MANAGED_DIR}/apt）"
    rm -rf "${MANAGED_DIR}/apt"; fx_unmark apt
    APT_UPDATED=0
    (apt_update_once) || warn "已还原原始软件源，但 apt-get update 失败（可能原来的源本身有问题）"
    cleanup_snapshot_if_idle
    ok "已还原原始系统软件源"
    return 0
  fi
  case "$os" in debian|ubuntu) ;; *) die "只支持 Debian / Ubuntu 换源（当前: ${os:-unknown}）" ;; esac
  [ -n "$code" ] || die "无法从 /etc/os-release 识别系统代号"
  [ -s /etc/ssl/certs/ca-certificates.crt ] || die "缺少 HTTPS 根证书，请先运行 apt install -y ca-certificates"
  require_confirm "把系统软件源切换为 $(mirror_label "$target")（HTTPS，第三方源保持不动）？" y "$yes"
  take_snapshot
  tmp="$(mktemp -d)" || die "创建临时目录失败"
  apt_save_state "$tmp" || { rm -rf "$tmp"; die "备份当前软件源失败，没有做任何改动"; }
  if ! fx_owned apt; then
    first=1
    apt_save_state "${MANAGED_DIR}/apt" && fx_mark apt || { rm -rf "$tmp"; die "保存原始软件源备份失败"; }
  fi
  if ! mirror_write "$os" "$code" "$arch" "$target"; then
    apt_restore_state "$tmp"; rm -rf "$tmp"
    die "写入软件源失败，已还原"
  fi
  info "用新源校验 apt-get update..."
  if LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" update -qq 9>&-; then
    rm -rf "$tmp"
    APT_UPDATED=1
    ok "已切换为 $(mirror_label "$target")，apt-get update 校验通过"
    return 0
  fi
  if ! apt_restore_state "$tmp"; then
    die "切换后 apt-get update 失败，还原也出错了。当前备份在 ${tmp}，最初的备份在 ${MANAGED_DIR}/apt"
  fi
  rm -rf "$tmp"
  if [ "$first" -eq 1 ]; then rm -rf "${MANAGED_DIR}/apt"; fx_unmark apt; cleanup_snapshot_if_idle; fi
  die "切换为 $(mirror_label "$target") 后 apt-get update 失败，已还原原来的软件源"
}

# ── rollback ──────────────────────────────────────────────────────────────
f2b_restore_service() {
  local was_on was_en
  was_on="$(snap_get F2B_WAS_ACTIVE)"; was_en="$(snap_get F2B_WAS_ENABLED)"
  if [ "$was_on" = "0" ]; then
    systemctl stop fail2ban 9>&- >/dev/null 2>&1 || true
    [ "$was_en" = "0" ] && systemctl disable fail2ban 9>&- >/dev/null 2>&1
    info "已停止由 Foxvps 启用的 fail2ban"
  elif systemctl is-active --quiet fail2ban 2>/dev/null; then
    if fail2ban-client -t >/dev/null 2>&1; then
      systemctl restart fail2ban 9>&- >/dev/null 2>&1 || warn "重启 fail2ban 失败"
    else
      systemctl stop fail2ban 9>&- >/dev/null 2>&1 || true
      warn "还原后的 fail2ban 配置校验不通过，已停止 fail2ban"
    fi
  fi
  return 0
}

# 撤销 SSH 改动也走 120 秒限时回退；托管标记一起暂存，没确认就连标记一起还原
rollback_ssh() {
  local n p rc ports f2b_file=""
  fx_owned ssh-port || fx_owned ssh-auth || fx_owned ssh-socket || { info "没有 Foxvps 记录的 SSH 改动"; return 0; }
  fx_owned f2b && [ -f "$F2B_CONF" ] && f2b_file="$F2B_CONF"
  revert_prepare "$SSH_PORT_CONF" "$SSH_AUTH_CONF" "$SSH_SOCKET_DROPIN" ${f2b_file:+"$f2b_file"} \
    "${MANAGED_DIR}/ssh-port.owned" "${MANAGED_DIR}/ssh-port.orig" "${MANAGED_DIR}/ssh-port.absent" \
    "${MANAGED_DIR}/ssh-auth.owned" "${MANAGED_DIR}/ssh-auth.orig" "${MANAGED_DIR}/ssh-auth.absent" \
    "${MANAGED_DIR}/ssh-socket.owned" "${MANAGED_DIR}/ssh-socket.orig" "${MANAGED_DIR}/ssh-socket.absent" \
    || { warn "保存当前 SSH 配置失败，跳过 SSH 回滚"; return 1; }
  [ -n "$f2b_file" ] && revert_extra "systemctl reload fail2ban >/dev/null 2>&1 || systemctl restart fail2ban >/dev/null 2>&1"
  for n in ssh-port ssh-auth ssh-socket; do
    fx_managed_revert "$n" || { revert_now; return 1; }
  done
  sshd_check || { revert_now; warn "还原后 sshd -t 校验失败，SSH 设置保持不变"; return 1; }
  ports="$(sshd_dump_config | awk '$1=="port"{print $2}' | sort -nu | tr '\n' ' ')"
  if ufw_is_active; then
    for p in $ports; do
      ufw_guard "$p"; rc=$?
      if [ "$rc" -eq 0 ]; then
        ufw allow "${p}/tcp" comment 'Foxvps SSH' >/dev/null && revert_extra "ufw --force delete allow ${p}/tcp >/dev/null 2>&1"
      elif [ "$rc" -eq 1 ]; then
        revert_now; warn "UFW 规则限制了端口 ${p}，SSH 设置保持不变"; return 1
      fi
    done
  fi
  if [ "$ROLLBACK_YES" -eq 1 ]; then revert_finish_script; else revert_arm; fi
  restart_ssh_daemon || { revert_now; return 1; }
  sleep 1
  for p in $ports; do
    LC_ALL=C ss -Htln "sport = :${p}" 2>/dev/null | grep -q . || { revert_now; warn "端口 ${p} 没有在监听，SSH 设置保持不变"; return 1; }
  done
  f2b_sync_ports
  if [ "$ROLLBACK_YES" -eq 1 ]; then
    rm -rf "$REVERT_DIR" "$REVERT_SH"
  elif ! revert_confirm "ssh -p ${ports%% *} root@<服务器IP>"; then
    f2b_sync_ports
    return 1
  fi
  ok "SSH 设置已还原（端口 ${ports% }）"
}

ROLLBACK_YES=0
cmd_rollback() {
  need_root; take_lock
  local purge=0 inc_ssh=0 warns=0 bbr_done=0 mem_done=0 was tz
  while [ $# -gt 0 ]; do
    case "$1" in
      --purge-swap) purge=1; shift ;;
      --include-ssh) inc_ssh=1; shift ;;
      --yes|-y) ROLLBACK_YES=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  if [ "$ROLLBACK_YES" -eq 0 ]; then
    [ -t 0 ] || die "非交互模式执行回滚请加 --yes"
    warn "将撤销 Foxvps 的改动：BBR、ZRAM、日志、Fail2ban、IPv4 优先、软件源、时区，并关闭由 Foxvps 开启的 UFW"
    info "默认保留 SSH 设置和 /swapfile；要一起撤销请加 --include-ssh / --purge-swap"
    confirm "确认回滚？" n || die "已取消"
  fi

  if fx_owned bbr; then fx_managed_revert bbr && bbr_done=1 || warns=$(( warns + 1 )); fi
  [ -f "$SYSCTL_TCP" ] && info "发现手动 TCP 调优文件 ${SYSCTL_TCP}，不自动删除（回滚方法见 docs/tcp-tuning.md）"
  if fx_owned zram; then (zram_off) && mem_done=1 || warns=$(( warns + 1 )); fi
  if fx_owned swapfile; then
    if [ "$purge" -eq 1 ]; then (swap_off) && mem_done=1 || warns=$(( warns + 1 ))
    else info "保留 Foxvps 创建的 /swapfile（要一起删除请加 --purge-swap）"
    fi
  fi
  if fx_owned mem && ! fx_owned swapfile && ! fx_owned zram; then fx_managed_revert mem && mem_done=1 || warns=$(( warns + 1 )); fi
  if fx_owned journal; then
    if fx_managed_revert journal; then systemctl restart systemd-journald 9>&- >/dev/null 2>&1 || true; else warns=$(( warns + 1 )); fi
  fi
  if fx_owned f2b; then
    if fx_managed_revert f2b; then f2b_restore_service; else warns=$(( warns + 1 )); fi
  fi
  if fx_owned gai || gai_block_present; then gai_remove || warns=$(( warns + 1 )); fi
  if fx_owned apt; then
    if apt_restore_state "${MANAGED_DIR}/apt"; then
      rm -rf "${MANAGED_DIR}/apt"; fx_unmark apt; info "已还原原始软件源"
    else
      warn "还原软件源失败（备份保留在 ${MANAGED_DIR}/apt）"; warns=$(( warns + 1 ))
    fi
  fi
  if grep -qE "^127\.0\.0\.1 [A-Za-z0-9._-]+ ${HOSTS_MARK}\$" /etc/hosts 2>/dev/null; then
    if grep -vE "^127\.0\.0\.1 [A-Za-z0-9._-]+ ${HOSTS_MARK}\$" /etc/hosts | fx_write_atomic /etc/hosts 644; then
      info "已清理 Foxvps 追加的 /etc/hosts 条目"
    else
      warn "清理 /etc/hosts 失败"; warns=$(( warns + 1 ))
    fi
  fi
  if fx_owned ufw; then
    was="$(snap_get UFW_WAS_ACTIVE)"
    if [ "$was" = "1" ]; then
      fx_unmark ufw; info "UFW 原本就开着，保持运行"
    elif [ -z "$was" ]; then
      warn "找不到基线快照，不自动关闭 UFW"; warns=$(( warns + 1 ))
    elif ! command -v ufw >/dev/null 2>&1 || ufw --force disable >/dev/null 2>&1; then
      fx_unmark ufw; info "已关闭由 Foxvps 开启的 UFW"
    else
      warn "关闭 UFW 失败"; warns=$(( warns + 1 ))
    fi
  fi
  fx_owned ufw-default && { fx_managed_revert ufw-default || warns=$(( warns + 1 )); }
  if [ "$inc_ssh" -eq 1 ]; then
    rollback_ssh || warns=$(( warns + 1 ))
  elif fx_owned ssh-port || fx_owned ssh-auth; then
    info "保留 SSH 设置（要一起撤销请加 --include-ssh）"
  fi
  if [ "$bbr_done" -eq 1 ]; then sysctl_restore_net; qdisc_restore; fi
  [ "$mem_done" -eq 1 ] && restore_vm_sysctl
  reapply_managed_sysctls
  if fx_owned tz; then
    tz="$(snap_get TIMEZONE)"
    if [ -n "$tz" ] && valid_tz "$tz"; then
      if set_timezone "$tz"; then fx_unmark tz; info "已恢复时区为 ${tz}"; else warn "恢复时区失败"; warns=$(( warns + 1 )); fi
    else
      fx_unmark tz
    fi
  fi
  cleanup_snapshot_if_idle
  if [ "$warns" -gt 0 ]; then
    warn "回滚已执行，但有 ${warns} 项没完成，相关备份已保留，按上面的提示处理后可以再跑一次"
    return 1
  fi
  ok "回滚完成"
}

# ── install / uninstall ───────────────────────────────────────────────────
is_local_script() {
  local src="${1:-}"
  [ -n "$src" ] && [ -f "$src" ] && [ -r "$src" ] || return 1
  case "$src" in /dev/fd/*|/proc/*|/dev/stdin) return 1 ;; esac
  grep -qx "VERSION=\"${VERSION}\"" "$src" 2>/dev/null
}

install_from() {
  local src="$1" tmp
  mkdir -p "$(dirname "$INSTALL_BIN")" || return 1
  tmp="$(mktemp "$(dirname "$INSTALL_BIN")/.foxvps.XXXXXX")" || return 1
  if cp -f "$src" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$INSTALL_BIN"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# 以 root 运行本地脚本时顺手装好全局命令（已装了更新的版本就不覆盖）
self_install_quiet() {
  [ "$(id -u)" -eq 0 ] || return 0
  local src="${BASH_SOURCE[0]:-}" inst
  if is_local_script "$src"; then
    [ -f "$INSTALL_BIN" ] && cmp -s "$src" "$INSTALL_BIN" && return 0
    inst="$(grep -m1 '^VERSION=' "$INSTALL_BIN" 2>/dev/null | cut -d'"' -f2)"
    if [ -n "$inst" ] && [ "$inst" != "$VERSION" ] && [ "$(printf '%s\n%s\n' "$VERSION" "$inst" | sort -V | tail -n1)" = "$inst" ]; then
      return 0
    fi
    install_from "$src" && ok "已安装全局命令 ${INSTALL_BIN}，以后直接输入 foxvps 即可"
  elif [ ! -s "$INSTALL_BIN" ]; then
    info "当前是流式运行，没有安装全局命令。需要的话运行: foxvps install（或先下载到本地再运行）"
  fi
}

cmd_install() {
  need_root
  local yes=0 src="${BASH_SOURCE[0]:-}" tmp
  [ "${1:-}" = "--yes" ] || [ "${1:-}" = "-y" ] && yes=1
  if is_local_script "$src"; then
    install_from "$src" || die "安装 ${INSTALL_BIN} 失败"
  else
    require_confirm "从 ${REPO_TAG_URL} 下载 v${VERSION} 并安装到 ${INSTALL_BIN}？" y "$yes"
    tmp="$(mktemp)" || die "创建临时文件失败"
    if ! curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 2 --connect-timeout 15 --max-time 120 "$REPO_TAG_URL" -o "$tmp" \
      || ! bash -n "$tmp" 2>/dev/null || ! grep -qx "VERSION=\"${VERSION}\"" "$tmp"; then
      rm -f "$tmp"
      die "下载或校验失败: ${REPO_TAG_URL}"
    fi
    install_from "$tmp" || { rm -f "$tmp"; die "安装 ${INSTALL_BIN} 失败"; }
    rm -f "$tmp"
  fi
  ok "已安装 ${INSTALL_BIN}（v${VERSION}）"
}

cmd_uninstall() {
  need_root
  local yes=0
  [ "${1:-}" = "--yes" ] || [ "${1:-}" = "-y" ] && yes=1
  [ -f "$INSTALL_BIN" ] || { info "没有安装全局命令 ${INSTALL_BIN}"; return 0; }
  require_confirm "删除全局命令 ${INSTALL_BIN}？（已做的配置不受影响）" n "$yes"
  rm -f "$INSTALL_BIN" || die "删除 ${INSTALL_BIN} 失败"
  ok "已删除 ${INSTALL_BIN}"
  [ -d "$STATE_DIR" ] && info "快照和备份还在 ${STATE_DIR}，要撤销改动请先用 bash foxvps.sh rollback"
  return 0
}

# ── 菜单 ──────────────────────────────────────────────────────────────────
menu_item() {
  if [ -z "$3" ]; then
    printf '  %s%s%s%s  %s%s%s\n' "$C_FOX" "$C_B" "$1" "$C_R" "$C_B" "$2" "$C_R"
  else
    printf '  %s%s%s%s  %s%s\n' "$C_FOX" "$C_B" "$1" "$C_R" "$(cell "$C_B" "$2" 12)" "$(dim_w "$3")"
  fi
}

menu_read() {
  local c
  printf '\n'
  read -r -p "  ${C_FOX}foxvps ${G_ARROW}${C_R} " c || return 1
  printf '%s' "$c"
}

pause_key() { printf '\n'; read -r -p "  按回车返回..." _ || true; }

submenu_head() { printf '\n'; box_top "$1"; [ -n "${2:-}" ] && box_line "$2"; box_bot; printf '\n'; }

fx_main_screen() {
  local d="$G_DOT"
  fx_probe
  printf '\n'
  fx_banner
  fx_header_card
  printf '\n'
  menu_item 1 "一键初始化" "检测后按推荐方案跑完，只确认一次"
  menu_item 2 "安全与 SSH" "UFW $d SSH 端口 $d Fail2ban $d 密钥"
  menu_item 3 "内存与网络" "ZRAM / SWAP $d BBR $d IPv4 优先"
  menu_item 4 "Docker" "按国内 / 海外自动选源"
  menu_item 5 "测速与验机" "Bench $d NextTrace $d NodeQuality"
  menu_item 6 "状态与回滚" "完整画像 $d 换源 $d 日志 $d 回滚 $d 卸载"
  printf '  %s%s%s\n' "$C_DIM" "$(rep "$G_H" 20)" "$C_R"
  menu_item 0 "退出" ""
}

menu_security() {
  local c ep pk u
  while true; do
    submenu_head "安全与 SSH" "SSH 端口 $(detect_ssh_ports) ${G_DOT} 密码登录 $(pw_w "$FX_PW")"
    menu_item 1 "开启 UFW" "先放行 SSH 端口，再启用防火墙"
    menu_item 2 "改 SSH 端口" "带 120 秒限时回退；NAT 机不要改"
    menu_item 3 "Fail2ban" "sshd 防爆破，端口自动跟随"
    menu_item 4 "密钥登录" "导入公钥 / 关闭密码登录"
    menu_item 0 "返回" ""
    c="$(menu_read)" || return 0
    case "$c" in
      1) read -r -p "  额外放行的 TCP 端口（如 80,443；回车只放行 SSH）: " ep || continue
         if [ -n "$ep" ]; then (cmd_ufw --ports "$ep"); else (cmd_ufw); fi; pause_key ;;
      2) (cmd_ssh_port); pause_key ;;
      3) (cmd_fail2ban); pause_key ;;
      4) read -r -p "  目标 SSH 用户（回车默认 root）: " u || continue
         read -r -p "  粘贴公钥整行（回车跳过导入）: " pk || continue
         if [ -n "$pk" ]; then
           if confirm "导入后同时关闭密码登录？" n; then (cmd_ssh_key --user "${u:-root}" --pubkey "$pk" --disable-password)
           else (cmd_ssh_key --user "${u:-root}" --pubkey "$pk"); fi
         elif confirm "直接关闭密码登录（需要 ${u:-root} 已有可用公钥）？" n; then
           (cmd_ssh_key --user "${u:-root}" --disable-password)
         fi
         pause_key ;;
      0|q|Q|"") return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
    fx_probe
  done
}

menu_tuning() {
  local c plan sz
  while true; do
    plan="$(recommend_memory_plan)"
    submenu_head "内存与网络" "内存 ${FX_RAM_TOTAL} ${G_DOT} ${FX_SWAP} ${G_DOT} 推荐 $(memory_plan_label "$plan") ${G_DOT} $(net_summary)"
    menu_item 1 "按推荐配置内存" "$(memory_plan_label "$plan")"
    menu_item 2 "开启 ZRAM" "zstd，内存的一半"
    menu_item 3 "创建 SWAP" "默认 2G"
    menu_item 4 "关闭 ZRAM / SWAP" "只处理 Foxvps 创建的"
    menu_item 5 "开启 BBR" "原生 bbr + fq，不换内核"
    menu_item 6 "IPv4 优先" "双栈机解析域名时优先 IPv4 / 撤销"
    menu_item 0 "返回" ""
    c="$(menu_read)" || return 0
    case "$c" in
      1) case "$plan" in
           zram) (cmd_zram) ;; swap:*) (cmd_swap --size "${plan#swap:}") ;;
           *) info "不需要或不能自动配置：$(memory_plan_label "$plan")" ;;
         esac; pause_key ;;
      2) (cmd_zram); pause_key ;;
      3) read -r -p "  SWAP 大小（默认 2G，可填 512M / 1G / 2G / 4G）: " sz || continue
         (cmd_swap --size "${sz:-2G}"); pause_key ;;
      4) fx_owned zram && (cmd_zram --off)
         fx_owned swapfile && (cmd_swap --off)
         fx_owned zram || fx_owned swapfile || info "没有 Foxvps 创建的 ZRAM 或 SWAP"
         pause_key ;;
      5) (cmd_bbr); pause_key ;;
      6) if gai_block_present; then
           confirm "当前已是 IPv4 优先，要撤销吗？" n && (cmd_ipv4_first --off)
         else
           (cmd_ipv4_first)
         fi; pause_key ;;
      0|q|Q|"") return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
    fx_probe
  done
}

menu_tools() {
  local c
  while true; do
    submenu_head "测速与验机" "调用上游脚本，执行前会确认"
    menu_item 1 "Bench.sh" "硬件、磁盘和多地测速，1-3 分钟"
    menu_item 2 "NextTrace" "安装后查三网回程"
    menu_item 3 "NodeQuality" "综合体检，15-20 分钟"
    menu_item 0 "返回" ""
    c="$(menu_read)" || return 0
    case "$c" in
      1) (cmd_tools bench); pause_key ;;
      2) (cmd_tools nexttrace); pause_key ;;
      3) (cmd_tools nodequality); pause_key ;;
      0|q|Q|"") return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

menu_manage() {
  local c
  while true; do
    submenu_head "状态与回滚" "托管: $(managed_summary)"
    menu_item 1 "完整画像" "系统、网络、安全和托管文件"
    menu_item 2 "切换软件源" "阿里云 / 清华 / 中科大 / 腾讯 / 官方 / 还原"
    menu_item 3 "系统日志上限" "限制为 200M / 取消"
    menu_item 4 "回滚" "撤销改动（默认保留 SSH 和 Swap）"
    menu_item 5 "卸载命令" "删除 ${INSTALL_BIN}"
    menu_item 0 "返回" ""
    c="$(menu_read)" || return 0
    case "$c" in
      1) cmd_status; pause_key ;;
      2) (cmd_mirror); pause_key ;;
      3) if fx_owned journal; then confirm "已限制日志，要取消吗？" n && (cmd_journal --off); else (cmd_journal); fi; pause_key ;;
      4) (cmd_rollback); pause_key ;;
      5) (cmd_uninstall); [ -f "$INSTALL_BIN" ] || exit 0; pause_key ;;
      0|q|Q|"") return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

menu_loop() {
  local c
  need_root
  self_install_quiet
  while true; do
    fx_main_screen
    c="$(menu_read)" || { printf '\n'; exit 0; }
    case "$c" in
      1) (cmd_auto); pause_key ;;
      2) menu_security ;;
      3) menu_tuning ;;
      4) (cmd_docker); pause_key ;;
      5) menu_tools ;;
      6) menu_manage ;;
      0|q|Q) exit 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

usage() {
  cat << EOF
Foxvps v${VERSION} — Debian / Ubuntu VPS 一键初始化与加固
适用系统: Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS

用法:
  foxvps                                  打开菜单（本地以 root 运行时顺手安装全局命令）
  foxvps auto [--skip-upgrade] [--yes]    检测后一键初始化，只确认一次
  foxvps status                           机器画像与托管文件（detect 是它的别名）
  foxvps ipv4-first [status|--off] [--yes]
                                          双栈机优先 IPv4 / 查看 / 撤销
  foxvps init [--tz Asia/Shanghai] [--skip-upgrade]
  foxvps journal [--off]                  系统日志限制为 200M / 取消
  foxvps ufw [--ports 80,443] [--yes]
  foxvps ssh-port <端口> [--yes]           改 SSH 端口（带 ${REVERT_SECS} 秒限时回退）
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

环境变量: NO_COLOR=1 关闭颜色；FOXVPS_ASCII=1 改用 ASCII 框线和符号
EOF
}

main() {
  local cmd="${1:-}"
  [ $# -gt 0 ] && shift
  case "$cmd" in
    "")            if [ -t 0 ]; then menu_loop; else usage; fi ;;
    auto)          cmd_auto "$@" ;;
    status|detect) cmd_status "$@" ;;
    ipv4-first)    cmd_ipv4_first "$@" ;;
    init)          cmd_init "$@" ;;
    journal)       cmd_journal "$@" ;;
    ufw)           cmd_ufw "$@" ;;
    ssh-port)      cmd_ssh_port "$@" ;;
    ssh-key)       cmd_ssh_key "$@" ;;
    fail2ban)      cmd_fail2ban "$@" ;;
    zram)          cmd_zram "$@" ;;
    swap)          cmd_swap "$@" ;;
    bbr)           cmd_bbr "$@" ;;
    mirror)        cmd_mirror "$@" ;;
    docker)        cmd_docker "$@" ;;
    tools)         cmd_tools "$@" ;;
    rollback)      cmd_rollback "$@" ;;
    install)       cmd_install "$@" ;;
    uninstall)     cmd_uninstall "$@" ;;
    help|-h|--help) usage ;;
    --version|-v)  printf 'foxvps %s\n' "$VERSION" ;;
    *) die "未知子命令: ${cmd}（运行 foxvps help 查看用法）" ;;
  esac
}

# FOXVPS_SOURCE_ONLY=1 时只加载函数不执行，便于测试和渲染界面
if [ "${FOXVPS_SOURCE_ONLY:-0}" != "1" ]; then
  main "$@"
fi

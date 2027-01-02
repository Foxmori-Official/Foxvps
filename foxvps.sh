#!/usr/bin/env bash
# Foxvps v2.5.46 — 2027 Linux VPS 自动检测与一键配置脚本
# 适用系统：Debian 12 / 13、Ubuntu 24.04 / 26.04 LTS
# 仓库地址：https://github.com/Foxmori-Official/Foxvps
#
# 本机配置只调用系统自带工具，不依赖第三方脚本源。
# 多数配置写入 *.d/ 独立文件（另涉及 zram-generator.conf、/swapfile、/etc/fstab、/etc/hosts、时区与 APT 源），首次改动前自动保存基线快照，支持 rollback 回滚。

set -uo pipefail
umask 022
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"
if [ -n "${LC_ALL:-}" ]; then
  export LC_CTYPE="${LC_CTYPE:-$LC_ALL}"
  unset LC_ALL
fi
export LC_MESSAGES=C
export LC_COLLATE=C

VERSION="2.5.46"
APT_NET_OPTS=(-o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 -o Acquire::Retries=1)
CURL_HTTPS_OPTS=(--proto '=https' --proto-redir '=https' --tlsv1.2)
REPO_RAW_URL="https://raw.githubusercontent.com/Foxmori-Official/Foxvps/main/foxvps.sh"
REPO_TAG_URL="https://raw.githubusercontent.com/Foxmori-Official/Foxvps/refs/tags/v${VERSION}/foxvps.sh"
INSTALL_BIN="/usr/local/bin/foxvps"

STATE_DIR="/var/lib/foxvps"
BACKUP_DIR="${STATE_DIR}/backups"
SNAPSHOT="${STATE_DIR}/baseline.snapshot"
LOCK_FILE="/run/foxvps.lock"
LOCK_HELD=0
_UFW_ALLOW_STAGE_DIR=""
_UFW_ALLOW_MUTATED=0

# 托管配置文件路径（99-zz- 晚于 Debian 12 的 99-sysctl.conf；00- 早于 50-cloud-init.conf；zz- 晚于 addresses.conf/override.conf）
SYSCTL_BBR="/etc/sysctl.d/99-zz-foxvps-bbr.conf"
SYSCTL_BBR_BACKUP="${BACKUP_DIR}/99-zz-foxvps-bbr.orig"
SYSCTL_TCP="/etc/sysctl.d/99-zz-foxvps-tcp.conf"
SYSCTL_MEM="/etc/sysctl.d/99-zz-foxvps-memory.conf"
SYSCTL_MEM_BACKUP="${BACKUP_DIR}/99-zz-foxvps-memory.orig"
ZRAM_CONF="/etc/systemd/zram-generator.conf"
ZRAM_BACKUP="${BACKUP_DIR}/zram-generator.conf.orig"
JOURNAL_CONF="/etc/systemd/journald.conf.d/99-foxvps.conf"
SSH_PORT_CONF="/etc/ssh/sshd_config.d/00-foxvps-port.conf"
SSH_AUTH_CONF="/etc/ssh/sshd_config.d/00-foxvps-auth.conf"
SSH_SOCKET_DROPIN="/etc/systemd/system/ssh.socket.d/zz-foxvps-port.conf"
SSH_SOCKET_DROPIN_LEGACY="/etc/systemd/system/ssh.socket.d/99-foxvps-port.conf"
SSH_PORT_BACKUP="${BACKUP_DIR}/00-foxvps-port.orig"
SSH_AUTH_BACKUP="${BACKUP_DIR}/00-foxvps-auth.orig"
SSH_SOCKET_BACKUP="${BACKUP_DIR}/ssh-socket-port.orig"
F2B_CONF="/etc/fail2ban/jail.d/99-foxvps.local"
UFW_CONF_DIR="/etc/ufw"
UFW_DEFAULT_CONF="/etc/default/ufw"
SWAPFILE="/swapfile"
INIT_OWNED="${STATE_DIR}/init.owned"
BBR_OWNED="${STATE_DIR}/bbr.owned"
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

_apt_split_security_sources() {
  local sec_dir="$1" nonsec_dir="$2" main_list="${3:-/etc/apt/sources.list}" parts_dir="${4:-/etc/apt/sources.list.d}"
  command -v python3 >/dev/null 2>&1 || return 1
  mkdir -p "$sec_dir" "$nonsec_dir" || return 1
  python3 - "$sec_dir" "$nonsec_dir" "$main_list" "$parts_dir" << 'PY' 2>/dev/null
import glob, os, re, sys

sec_dir, nonsec_dir, main_list, parts_dir = sys.argv[1:5]
SEC_RE = re.compile(r"(-security(?:/|$)|security\.(?:debian\.org|ubuntu\.com)\.?(?::[0-9]+)?(?:/|$))", re.I)
DISABLED_RE = re.compile(r"^(no|false|off|disable|without|0)$", re.I)

def is_sec_token(s):
    return bool(SEC_RE.search(s))

def mirrorfile_has_sec(uri):
    ul = uri.lower()
    if ul.startswith("mirror://") or (ul.startswith("mirror+") and not ul.startswith("mirror+file:")):
        sys.exit(1)
    if not ul.startswith("mirror+file:"):
        return is_sec_token(uri)
    mf = re.sub(r"^/+", "/", uri[len("mirror+file:"):])
    if not os.path.isfile(mf) or not os.access(mf, os.R_OK):
        sys.exit(1)
    with open(mf, "r", encoding="utf-8", errors="replace") as fh:
        for raw in fh:
            line = raw.split("#", 1)[0].strip()
            if not line:
                continue
            tok = line.split()[0]
            if is_sec_token(tok):
                return True
    return False

sec_list_lines = []
nonsec_list_lines = []
wrote_any = False

list_files = []
if os.path.isfile(main_list):
    list_files.append(main_list)
if os.path.isdir(parts_dir):
    list_files.extend(sorted(glob.glob(os.path.join(parts_dir, "*.list"))))

for path in list_files:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        sys.exit(1)
    for raw in lines:
        stripped = raw.split("#", 1)[0].strip()
        if not stripped:
            continue
        m = re.match(r"^deb(?:-src)?\s+(.+)$", stripped, re.I)
        if not m:
            sys.exit(1)
        rest = m.group(1)
        if rest.startswith("["):
            end_b = rest.find("]")
            if end_b < 0:
                sys.exit(1)
            rest = rest[end_b + 1 :].strip()
        toks = rest.split()
        if len(toks) < 2:
            sys.exit(1)
        uri, suite = toks[0], toks[1]
        if mirrorfile_has_sec(uri) or is_sec_token(suite):
            sec_list_lines.append(raw if raw.endswith("\n") else raw + "\n")
        else:
            nonsec_list_lines.append(raw if raw.endswith("\n") else raw + "\n")

if sec_list_lines:
    with open(os.path.join(sec_dir, "sec.list"), "w", encoding="utf-8") as fh:
        fh.writelines(sec_list_lines)
    wrote_any = True
if nonsec_list_lines:
    with open(os.path.join(nonsec_dir, "nonsec.list"), "w", encoding="utf-8") as fh:
        fh.writelines(nonsec_list_lines)
    wrote_any = True

src_files = sorted(glob.glob(os.path.join(parts_dir, "*.sources"))) if os.path.isdir(parts_dir) else []
for idx, path in enumerate(src_files):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        sys.exit(1)
    stanzas = []
    cur = []
    for raw in lines:
        if raw.strip() == "":
            if cur:
                stanzas.append(cur)
                cur = []
        else:
            cur.append(raw)
    if cur:
        stanzas.append(cur)
    sec_stanzas = []
    nonsec_stanzas = []
    for st in stanzas:
        fields = []
        last_field_idx = None
        for raw in st:
            if raw.lstrip().startswith("#"):
                fields.append((None, [raw]))
            elif raw[:1] in (" ", "\t"):
                if last_field_idx is None:
                    sys.exit(1)
                fields[last_field_idx][1].append(raw)
            else:
                m = re.match(r"^([A-Za-z][A-Za-z0-9-]*):(.*)$", raw.rstrip("\r\n"))
                if not m:
                    sys.exit(1)
                last_field_idx = len(fields)
                fields.append((m.group(1).lower(), [raw]))
        if not any(k is not None for k, _ in fields):
            continue
        def get_vals(name):
            vals = []
            for k, rlines in fields:
                if k == name:
                    first = rlines[0].split(":", 1)[1]
                    vals.extend(first.split())
                    for cl in rlines[1:]:
                        vals.extend(cl.split())
            return vals
        en_vals = get_vals("enabled")
        if any(DISABLED_RE.match(v) for v in en_vals):
            continue
        uris = get_vals("uris")
        suites = get_vals("suites")
        if not uris:
            continue
        if any(mirrorfile_has_sec(u) for u in uris):
            sec_stanzas.append("".join(raw if raw.endswith("\n") else raw + "\n" for raw in st))
            continue
        sec_suites = [s for s in suites if is_sec_token(s)]
        nonsec_suites = [s for s in suites if not is_sec_token(s)]
        if sec_suites and nonsec_suites:
            def rebuild(target_suites):
                out = []
                replaced = False
                for k, rlines in fields:
                    if k == "suites":
                        if not replaced:
                            out.append("Suites: " + " ".join(target_suites) + "\n")
                            replaced = True
                    else:
                        out.extend(raw if raw.endswith("\n") else raw + "\n" for raw in rlines)
                return "".join(out)
            sec_stanzas.append(rebuild(sec_suites))
            nonsec_stanzas.append(rebuild(nonsec_suites))
        elif sec_suites:
            sec_stanzas.append("".join(raw if raw.endswith("\n") else raw + "\n" for raw in st))
        else:
            nonsec_stanzas.append("".join(raw if raw.endswith("\n") else raw + "\n" for raw in st))
    if sec_stanzas:
        with open(os.path.join(sec_dir, f"{idx:03d}.sources"), "w", encoding="utf-8") as fh:
            fh.write("\n".join(sec_stanzas))
        wrote_any = True
    if nonsec_stanzas:
        with open(os.path.join(nonsec_dir, f"{idx:03d}.sources"), "w", encoding="utf-8") as fh:
            fh.write("\n".join(nonsec_stanzas))
        wrote_any = True

sys.exit(0 if wrote_any else 1)
PY
}

apt_update_once() {
  if [ "${APT_UPDATED:-0}" -eq 1 ]; then
    return 0
  fi
  info "刷新软件包清单..."
  local apt_err=""
  if apt_err="$(LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" -o APT::Update::Error-Mode=any update -qq 2>&1 9>&-)"; then
    APT_UPDATED=1
    return 0
  fi
  [ -n "$apt_err" ] && printf '%s\n' "$apt_err" >&2
  local err_has_future=0 err_has_exp=0
  LC_ALL=C awk '/^E:[[:space:]]+Release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]+ is not valid yet \(invalid for another [^)]+\)\. Updates for this repository will not be applied\.$/ {hit=1} END{exit !hit}' <<< "$apt_err" && err_has_future=1
  LC_ALL=C awk '/^E:[[:space:]]+Release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]+ is expired \(invalid since [^)]+\)\. Updates for this repository will not be applied\.$/ {hit=1} END{exit !hit}' <<< "$apt_err" && err_has_exp=1
  if [ "$err_has_future" -eq 1 ] || [ "$err_has_exp" -eq 1 ]; then
    if LC_ALL=C awk '/^E:/ && $0 !~ /^E:[[:space:]]+Release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]+ is (expired \(invalid since [^)]+\)|not valid yet \(invalid for another [^)]+\))\. Updates for this repository will not be applied\.$/ {bad=1} END{exit !bad}' <<< "$apt_err"; then
      die "apt-get update 失败"
    fi
    if LC_ALL=C awk '{l=tolower($0); if (l ~ /^e:[[:space:]]+release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]*((-security\/)|security\.(debian\.org|ubuntu\.com)\.?(:[0-9]+)?\/)[^[:space:]]* is (expired \(invalid since |not valid yet \(invalid for another )/) hit=1} END{exit !hit}' <<< "$apt_err"; then
      die "检测到安全更新仓库 (-security) 的 Release 文件已过期或尚未生效，为防安全更新校验被放宽已拒绝继续（请核对系统时间 timedatectl set-ntp true 或运行 foxvps mirror 换源）"
    fi
    local -a retry_opts=()
    if [ "$err_has_future" -eq 1 ]; then
      warn "检测到系统时钟落后于镜像站 Release 文件时间戳（is not valid yet），请尽快核对 NTP 对时（如 timedatectl set-ntp true）"
      retry_opts+=(-o Acquire::Max-FutureTime=86400)
    fi
    if [ "$err_has_exp" -eq 1 ]; then
      warn "检测到非 security 仓库 Release 文件已过期（常见于镜像站同步延迟），将保持 GPG 校验并仅对非 security 源临时将最小有效窗口设为自 Release Date 起 10 天（Acquire::Min-ValidTime=864000；若仓库原 Valid-Until 已超过 10 天或过期过久仍会拒绝，建议尽快换源）"
      retry_opts+=(-o Acquire::Min-ValidTime=864000)
    fi
    warn "将拆分 -security 与非 security 仓库：仅对非 security 源启用有界时间戳窗口（Max-FutureTime=86400 / Min-ValidTime=864000），-security 始终保持严格新鲜度校验..."
    local retry_rc=0
    (
      local tmp_apt_retry=""
      trap 'rm -rf "${tmp_apt_retry:-}"' EXIT
      trap 'rm -rf "${tmp_apt_retry:-}"; exit 130' INT
      trap 'rm -rf "${tmp_apt_retry:-}"; exit 143' TERM
      tmp_apt_retry="$(mktemp -d)" || exit 1
      _apt_split_security_sources "${tmp_apt_retry}/sec.d" "${tmp_apt_retry}/nonsec.d" || exit 1
      if [ -n "$(compgen -G "${tmp_apt_retry}/sec.d/*" 2>/dev/null || true)" ]; then
        LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" -o APT::Update::Error-Mode=any \
          -o Dir::Etc::sourcelist=/dev/null \
          -o Dir::Etc::sourceparts="${tmp_apt_retry}/sec.d" \
          -o APT::Get::List-Cleanup=0 \
          update -qq 9>&- || exit $?
      fi
      if [ -n "$(compgen -G "${tmp_apt_retry}/nonsec.d/*" 2>/dev/null || true)" ]; then
        LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" -o APT::Update::Error-Mode=any "${retry_opts[@]}" \
          -o Dir::Etc::sourcelist=/dev/null \
          -o Dir::Etc::sourceparts="${tmp_apt_retry}/nonsec.d" \
          -o APT::Get::List-Cleanup=0 \
          update -qq 9>&- || exit $?
      fi
    ) || retry_rc=$?
    if [ "$retry_rc" -eq 130 ] || [ "$retry_rc" -eq 143 ]; then
      exit "$retry_rc"
    elif [ "$retry_rc" -ne 0 ]; then
      die "apt-get update 仍然失败（可能缺少 python3 无法隔离 -security 源，或安全更新源校验未通过），请核对系统时间（timedatectl set-ntp true）或运行 foxvps mirror 换源"
    fi
    APT_UPDATED=1
    return 0
  fi
  die "apt-get update 失败"
}

apt_install() {
  apt_update_once
  LC_ALL=C DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1 NEEDRESTART_MODE=a \
    apt-get -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
    install -y --no-install-recommends "$@" 9>&- || die "安装软件包失败: $*"
}

take_lock() {
  [ "$LOCK_HELD" -eq 1 ] && return 0
  command -v flock >/dev/null 2>&1 || return 0
  local lock_dir
  lock_dir="$(dirname "$LOCK_FILE")"
  if [ ! -d "$lock_dir" ] || [ ! -w "$lock_dir" ]; then
    LOCK_FILE="${STATE_DIR}/foxvps.lock"
    mkdir -p "$STATE_DIR" 2>/dev/null || { warn "无法创建锁目录 ${STATE_DIR}，跳过加锁"; return 0; }
  fi
  if ! exec 9>"$LOCK_FILE"; then
    warn "无法打开锁文件 ${LOCK_FILE}，跳过加锁"
    return 0
  fi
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

require_confirm() {
  local prompt="$1" default="${2:-n}" yes_flag="${3:-0}"
  [ "$yes_flag" -eq 1 ] && return 0
  [ -t 0 ] || die "非交互模式执行此操作请显式传入 --yes"
  confirm "$prompt" "$default" || die "已取消"
}

append_line_safe() {
  local file="$1" line="$2"
  [ ! -L "$file" ] || return 1
  mkdir -p "$(dirname "$file")" || return 1
  if [ -s "$file" ] && [ "$(tail -c 1 "$file" 2>/dev/null | wc -l | tr -d ' ')" -eq 0 ]; then
    printf '\n%s\n' "$line" >> "$file"
  else
    printf '%s\n' "$line" >> "$file"
  fi
}

ascii_lower() {
  LC_ALL=C tr 'A-Z' 'a-z' <<< "$1"
}

normalize_client_ip() {
  local raw="${1:-}" base="" zone="" out=""
  [ -n "$raw" ] || return 0
  if [[ "$raw" == *%* ]]; then
    base="${raw%%\%*}"
    zone="${raw#*\%}"
    if [[ "$base" != *:* ]] || [[ ! "$zone" =~ ^[A-Za-z0-9._-]+$ ]]; then
      printf '%s' "$raw"
      return 0
    fi
  else
    base="$raw"
  fi
  if [[ "$base" =~ ^::[fF]{4}:([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi
  if [[ "$base" == *:* ]]; then
    if command -v python3 >/dev/null 2>&1; then
      out="$(python3 -c '
import ipaddress, sys
try:
    a = ipaddress.ip_address(sys.argv[1])
    print(str(a.ipv4_mapped or a))
except Exception:
    print(sys.argv[1])
' "$base" 2>/dev/null || printf '%s' "$base")"
      if [ -n "$zone" ] && [[ "$out" == *:* ]]; then
        printf '%s%%%s' "$out" "$zone"
      else
        printf '%s' "$out"
      fi
      return 0
    fi
    local words="" w1 w2 w3 w4 w5 w6 w7 w8
    if words="$(_ipv6_expand_words_awk "$base")"; then
      read -r w1 w2 w3 w4 w5 w6 w7 w8 <<< "$words"
      if [ "$w1" = "0" ] && [ "$w2" = "0" ] && [ "$w3" = "0" ] && [ "$w4" = "0" ] && [ "$w5" = "0" ] && [ "$w6" = "65535" ]; then
        printf '%d.%d.%d.%d' "$(( w7 / 256 ))" "$(( w7 % 256 ))" "$(( w8 / 256 ))" "$(( w8 % 256 ))"
        return 0
      fi
    fi
  fi
  printf '%s' "$raw"
}

_ipv6_expand_words_awk() {
  local ip="${1:-}"
  [ -n "$ip" ] || return 1
  LC_ALL=C IP="$ip" awk '
    function hex2int(s,    i, c, v) {
      s = tolower(s)
      v = 0
      for (i = 1; i <= length(s); i++) {
        c = index("0123456789abcdef", substr(s, i, 1)) - 1
        if (c < 0) return -1
        v = v * 16 + c
      }
      return v
    }
    function is_h16(s) {
      return (s ~ /^[0-9a-fA-F]+$/ && length(s) >= 1 && length(s) <= 4)
    }
    function is_v4(s,    o, k) {
      if (split(s, o, ".") != 4) return 0
      for (k = 1; k <= 4; k++) {
        if (o[k] !~ /^[0-9]+$/ || length(o[k]) < 1 || length(o[k]) > 3) return 0
        if (o[k] != "0" && o[k] ~ /^0/) return 0
        if ((o[k] + 0) > 255) return 0
      }
      return 1
    }
    BEGIN {
      ip = ENVIRON["IP"]
      if (ip !~ /^[0-9a-fA-F:.]+$/) exit 1
      if (ip ~ /:::/) exit 1
      if (ip == ":") exit 1
      if (ip ~ /^:[^:]/) exit 1
      if (ip ~ /[^:]:$/) exit 1
      p = index(ip, "::")
      if (p > 0) {
        left = substr(ip, 1, p - 1)
        right = substr(ip, p + 2)
        if (index(right, "::") > 0) exit 1
        if (index(left, ".") > 0) exit 1
        nl = 0
        if (left != "") {
          nl = split(left, la, ":")
          for (i = 1; i <= nl; i++) {
            if (!is_h16(la[i])) exit 1
            lw[i] = hex2int(la[i])
          }
        }
        nr_words = 0
        if (right != "") {
          nr = split(right, ra, ":")
          for (i = 1; i <= nr; i++) {
            if (i == nr && index(ra[i], ".") > 0) {
              if (!is_v4(ra[i])) exit 1
              split(ra[i], vo, ".")
              nr_words++
              rw[nr_words] = (vo[1] + 0) * 256 + (vo[2] + 0)
              nr_words++
              rw[nr_words] = (vo[3] + 0) * 256 + (vo[4] + 0)
            } else {
              if (!is_h16(ra[i])) exit 1
              nr_words++
              rw[nr_words] = hex2int(ra[i])
            }
          }
        }
        if (nl + nr_words > 7) exit 1
        missing = 8 - nl - nr_words
        idx = 0
        for (i = 1; i <= nl; i++) { idx++; w[idx] = lw[i] }
        for (i = 1; i <= missing; i++) { idx++; w[idx] = 0 }
        for (i = 1; i <= nr_words; i++) { idx++; w[idx] = rw[i] }
      } else {
        n = split(ip, parts, ":")
        idx = 0
        for (i = 1; i <= n; i++) {
          if (i == n && index(parts[i], ".") > 0) {
            if (n != 7) exit 1
            if (!is_v4(parts[i])) exit 1
            split(parts[i], vo, ".")
            idx++
            w[idx] = (vo[1] + 0) * 256 + (vo[2] + 0)
            idx++
            w[idx] = (vo[3] + 0) * 256 + (vo[4] + 0)
          } else {
            if (!is_h16(parts[i])) exit 1
            idx++
            w[idx] = hex2int(parts[i])
          }
        }
        if (idx != 8) exit 1
      }
      print w[1], w[2], w[3], w[4], w[5], w[6], w[7], w[8]
      exit 0
    }
  '
}

is_valid_ip() {
  local ip="${1:-}" base="" zone=""
  [ -n "$ip" ] || return 1
  if [[ "$ip" == *%* ]]; then
    base="${ip%%\%*}"
    zone="${ip#*\%}"
    [[ "$base" == *:* ]] && [[ "$zone" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    ip="$base"
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import ipaddress, sys; ipaddress.ip_address(sys.argv[1])' "$ip" >/dev/null 2>&1
    return $?
  fi
  if [[ "$ip" =~ ^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$ ]]; then
    return 0
  fi
  if [[ "$ip" == *:* ]]; then
    _ipv6_expand_words_awk "$ip" >/dev/null
    return $?
  fi
  return 1
}

is_loopback_ip() {
  local norm words w1 w2 w3 w4 w5 w6 w7 w8
  norm="$(normalize_client_ip "${1:-}")"
  is_valid_ip "$norm" || return 1
  norm="${norm%%\%*}"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import ipaddress, sys
a = ipaddress.ip_address(sys.argv[1])
a = getattr(a, "ipv4_mapped", None) or a
sys.exit(0 if a.is_loopback else 1)
' "$norm" >/dev/null 2>&1
    return $?
  fi
  norm="$(ascii_lower "$norm")"
  [[ "$norm" =~ ^127\. ]] && return 0
  if [[ "$norm" == *:* ]]; then
    words="$(_ipv6_expand_words_awk "$norm")" || return 1
    read -r w1 w2 w3 w4 w5 w6 w7 w8 <<< "$words"
    if [ "$w1" -eq 0 ] && [ "$w2" -eq 0 ] && [ "$w3" -eq 0 ] && [ "$w4" -eq 0 ] && [ "$w5" -eq 0 ] && [ "$w6" -eq 0 ] && [ "$w7" -eq 0 ] && [ "$w8" -eq 1 ]; then
      return 0
    fi
    if [ "$w1" -eq 0 ] && [ "$w2" -eq 0 ] && [ "$w3" -eq 0 ] && [ "$w4" -eq 0 ] && [ "$w5" -eq 0 ] && [ "$w6" -eq 65535 ] && [ $(( w7 / 256 )) -eq 127 ]; then
      return 0
    fi
  fi
  return 1
}

detect_ssh_client_ip() {
  local cand norm
  local -a cands=()
  [ -n "${SSH_CONNECTION:-}" ] && cands+=("${SSH_CONNECTION%% *}")
  [ -n "${SSH_CLIENT:-}" ] && cands+=("${SSH_CLIENT%% *}")
  if command -v who >/dev/null 2>&1; then
    local who_ip
    who_ip="$(who -m 2>/dev/null | sed -n 's/.*(\([^()]*\))[[:space:]]*$/\1/p' | head -n 1 || true)"
    [ -n "$who_ip" ] && cands+=("$who_ip")
  fi
  for cand in "${cands[@]}"; do
    norm="$(normalize_client_ip "$cand")"
    if is_valid_ip "$norm"; then
      printf '%s' "$norm"
      return 0
    fi
  done
  return 0
}

replace_file_atomic() (
  local target="$1" src_tmp="$2" dir stage="" staged=0
  trap 'rm -f "${stage:-}"' EXIT
  trap 'rm -f "${stage:-}"; exit 130' INT
  trap 'rm -f "${stage:-}"; exit 143' TERM
  [ ! -L "$target" ] || return 1
  dir="$(dirname "$target")"
  if stage="$(mktemp "${dir}/.$(basename "$target").foxvps.XXXXXX" 2>/dev/null)"; then
    if cp -f "$src_tmp" "$stage" 2>/dev/null; then
      staged=1
      chmod --reference="$target" "$stage" 2>/dev/null || chmod 644 "$stage" 2>/dev/null || true
      chown --reference="$target" "$stage" 2>/dev/null || true
      if mv -f "$stage" "$target" 2>/dev/null; then
        stage=""
        return 0
      fi
    fi
  fi
  if [ ! -L "$target" ] && [ -f "$target" ] && command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$target" 2>/dev/null; then
    if [ "$staged" -eq 1 ]; then
      if cat "$stage" > "$target" 2>/dev/null; then
        rm -f "$stage"
        stage=""
        return 0
      fi
    elif [ -z "$stage" ] && [ -f "$src_tmp" ] && [ -r "$src_tmp" ]; then
      if cat "$src_tmp" > "$target" 2>/dev/null; then
        return 0
      fi
    fi
  fi
  rm -f "${stage:-}"
  stage=""
  return 1
)

write_file_atomic() (
  local target="$1" mode="${2:-644}" dir tmp="" staged=0
  trap 'rm -f "${tmp:-}"' EXIT
  trap 'rm -f "${tmp:-}"; exit 130' INT
  trap 'rm -f "${tmp:-}"; exit 143' TERM
  dir="$(dirname "$target")"
  mkdir -p "$dir" || return 1
  if tmp="$(mktemp "${dir}/.$(basename "$target").foxvps.XXXXXX" 2>/dev/null)"; then
    if cat > "$tmp" 2>/dev/null && chmod "$mode" "$tmp" 2>/dev/null; then
      staged=1
      if mv -f "$tmp" "$target" 2>/dev/null; then
        tmp=""
        return 0
      fi
    fi
  fi
  if [ ! -L "$target" ] && [ -f "$target" ] && command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$target" 2>/dev/null; then
    if [ "$staged" -eq 1 ]; then
      if cat "$tmp" > "$target" 2>/dev/null; then
        rm -f "$tmp"
        tmp=""
        return 0
      fi
    elif [ -z "$tmp" ]; then
      # 父目录只读导致 mktemp 失败但目标为可写单文件 bind mount，stdin 尚未消费
      if cat > "$target" 2>/dev/null; then
        return 0
      fi
    fi
  fi
  rm -f "${tmp:-}"
  tmp=""
  return 1
)

restore_file_atomic() (
  local src="$1" target="$2" dir tmp="" tmpdir="" staged=0
  trap 'rm -rf "${tmp:-}" "${tmpdir:-}"' EXIT
  trap 'rm -rf "${tmp:-}" "${tmpdir:-}"; exit 130' INT
  trap 'rm -rf "${tmp:-}" "${tmpdir:-}"; exit 143' TERM
  [ -e "$src" ] || [ -L "$src" ] || return 1
  dir="$(dirname "$target")"
  mkdir -p "$dir" || return 1
  if [ -L "$src" ]; then
    tmpdir="$(mktemp -d "${dir}/.foxvps-restore.XXXXXX" 2>/dev/null)" || return 1
    if ln -s "$(readlink "$src")" "${tmpdir}/link" 2>/dev/null && mv -f "${tmpdir}/link" "$target" 2>/dev/null; then
      rm -rf "$tmpdir"
      tmpdir=""
      return 0
    fi
    rm -rf "$tmpdir"
    tmpdir=""
    return 1
  fi
  if tmp="$(mktemp "${dir}/.$(basename "$target").foxvps.XXXXXX" 2>/dev/null)"; then
    if cp -a "$src" "$tmp" 2>/dev/null; then
      staged=1
      if mv -f "$tmp" "$target" 2>/dev/null; then
        tmp=""
        return 0
      fi
    fi
  fi
  if [ ! -L "$target" ] && [ -f "$target" ] && command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$target" 2>/dev/null; then
    if [ "$staged" -eq 1 ]; then
      if cat "$tmp" > "$target" 2>/dev/null; then
        rm -f "$tmp"
        tmp=""
        return 0
      fi
    elif [ -z "$tmp" ] && [ -f "$src" ] && [ -r "$src" ]; then
      if cat "$src" > "$target" 2>/dev/null; then
        return 0
      fi
    fi
  fi
  rm -f "${tmp:-}"
  tmp=""
  return 1
)

backup_file_atomic() (
  local src="$1" dst="$2" dir tmp="" tmpdir=""
  trap 'rm -rf "${tmp:-}" "${tmpdir:-}"' EXIT
  trap 'rm -rf "${tmp:-}" "${tmpdir:-}"; exit 130' INT
  trap 'rm -rf "${tmp:-}" "${tmpdir:-}"; exit 143' TERM
  [ -e "$src" ] || [ -L "$src" ] || return 1
  dir="$(dirname "$dst")"
  mkdir -p "$dir" || return 1
  if [ -L "$src" ]; then
    tmpdir="$(mktemp -d "${dir}/.foxvps-bak.XXXXXX" 2>/dev/null)" || return 1
    if ln -s "$(readlink "$src")" "${tmpdir}/link" 2>/dev/null && mv -f "${tmpdir}/link" "$dst" 2>/dev/null; then
      rm -rf "$tmpdir"
      tmpdir=""
      return 0
    fi
    rm -rf "$tmpdir"
    tmpdir=""
    return 1
  fi
  tmp="$(mktemp "${dir}/.$(basename "$dst").foxvps.XXXXXX" 2>/dev/null)" || return 1
  if cp -a "$src" "$tmp" 2>/dev/null && mv -f "$tmp" "$dst" 2>/dev/null; then
    tmp=""
    return 0
  fi
  rm -f "$tmp"
  tmp=""
  return 1
)

is_uint() {
  [[ "${1:-}" =~ ^[0-9]+$ ]]
}

is_valid_port() {
  local v="${1:-}"
  [[ "$v" =~ ^[0-9]{1,6}$ ]] || return 1
  local n=$(( 10#$v ))
  [ "$n" -ge 1 ] && [ "$n" -le 65535 ]
}

# ── 自动检测 ────────────────────────────────────────────────────────────────
detect_virt() {
  local v=""
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    v="$(systemd-detect-virt 2>/dev/null || true)"
  fi
  if [ -z "$v" ] || [ "$v" = "none" ] || [ "$v" = "unknown" ]; then
    if [ -f /proc/user_beancounters ]; then
      v="openvz"
    elif [ -f /.dockerenv ]; then
      v="docker"
    elif [ -f /run/.containerenv ]; then
      v="podman"
    fi
  fi
  echo "${v:-unknown}"
}

is_container_virt() {
  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
    return 0
  fi
  case "$(detect_virt)" in
    openvz|lxc|lxc-libvirt|docker|podman|systemd-nspawn|container-other|wsl) return 0 ;;
    *) return 1 ;;
  esac
}

detect_default_iface() {
  local iface=""
  iface="$(LC_ALL=C ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  if [ -z "$iface" ]; then
    iface="$(LC_ALL=C ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  fi
  printf '%s' "$iface"
}

detect_root_qdisc() {
  local iface="$1" q=""
  [ -n "$iface" ] && command -v tc >/dev/null 2>&1 || { echo "unknown"; return; }
  q="$(LC_ALL=C tc qdisc show dev "$iface" 2>/dev/null | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}')"
  echo "${q:-unknown}"
}

iface_uses_fq() {
  local iface="$1" root_q children non_fq
  [ -n "$iface" ] && command -v tc >/dev/null 2>&1 || return 1
  root_q="$(detect_root_qdisc "$iface")"
  [ "$root_q" = "fq" ] && return 0
  if [ "$root_q" = "mq" ]; then
    children="$(LC_ALL=C tc qdisc show dev "$iface" 2>/dev/null | awk '
      $1=="qdisc" && $0 !~ /(^|[[:space:]])root([[:space:]]|$)/ && $2!="ingress" && $2!="clsact" && $0 !~ /parent ffff:/ {print $2}
    ')"
    [ -n "$children" ] || return 1
    non_fq="$(printf '%s\n' "$children" | grep -vx 'fq' || true)"
    [ -z "$non_fq" ] && return 0
  fi
  return 1
}

is_custom_shaper_qdisc() {
  case "${1:-}" in
    htb|hfsc|cbq|cake|tbf|netem|prio|drr|qfq|ets|taprio|cbs|mqprio|multiq) return 0 ;;
    *) return 1 ;;
  esac
}

iface_has_custom_shaper() {
  local iface="$1" q
  [ -n "$iface" ] && command -v tc >/dev/null 2>&1 || return 1
  while IFS= read -r q; do
    is_custom_shaper_qdisc "$q" && return 0
  done < <(LC_ALL=C tc qdisc show dev "$iface" 2>/dev/null | awk '
    $1=="qdisc" && $2!="ingress" && $2!="clsact" && $0 !~ /parent ffff:/ {print $2}
  ')
  return 1
}

detect_ram_mb() {
  LC_ALL=C awk '/MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0
}

detect_root_avail_mb() {
  LC_ALL=C df -Pm / 2>/dev/null | awk 'NR==2 {print $4}' || echo 0
}

detect_root_total_gb() {
  LC_ALL=C df -Pm / 2>/dev/null | awk 'NR==2 {printf "%d", ($2 + 512) / 1024}' || echo 0
}

detect_root_fstype() {
  local fs=""
  fs="$(LC_ALL=C df -PT / 2>/dev/null | awk 'NR==2 {print $2}')"
  echo "${fs:-unknown}"
}

_is_valid_timezone() {
  local tz="${1:-}"
  [ -n "$tz" ] && [[ "$tz" =~ ^[A-Za-z0-9_][A-Za-z0-9._+-]*(/[A-Za-z0-9_][A-Za-z0-9._+-]*)*$ ]] && [[ "$tz" != *..* ]] && [ -f "/usr/share/zoneinfo/${tz}" ]
}

detect_timezone() {
  local tz=""
  if command -v timedatectl >/dev/null 2>&1; then
    tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    _is_valid_timezone "$tz" || tz=""
  fi
  if [ -z "$tz" ] && [ -L /etc/localtime ]; then
    tz="$(readlink -f /etc/localtime 2>/dev/null | sed -n 's|^.*/zoneinfo/||p' || true)"
    _is_valid_timezone "$tz" || tz=""
  fi
  if [ -z "$tz" ] && [ -f /etc/timezone ]; then
    tz="$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)"
    _is_valid_timezone "$tz" || tz=""
  fi
  printf '%s' "$tz"
}

sshd_dump_config() {
  mkdir -p /run/sshd 2>/dev/null || true
  command -v sshd >/dev/null 2>&1 || return 0
  LC_ALL=C sshd -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null \
    || LC_ALL=C sshd -T 2>/dev/null \
    || true
}

_ssh_trusted_pids() {
  local pids=" " spid="" suid_line="" pcomm=""
  for spid in \
    "$(systemctl show -p MainPID --value ssh.service 2>/dev/null || true)" \
    "$(systemctl show -p MainPID --value sshd.service 2>/dev/null || true)"; do
    [[ "$spid" =~ ^[1-9][0-9]*$ ]] || continue
    if [ -r "/proc/${spid}/status" ]; then
      suid_line="$(awk '/^Uid:/{print $2, $3; exit}' "/proc/${spid}/status" 2>/dev/null || true)"
      [ "$suid_line" = "0 0" ] || continue
    fi
    [[ "$pids" == *" ${spid} "* ]] || pids+="${spid} "
  done
  if [ -f /run/sshd.pid ] && [ ! -L /run/sshd.pid ] && [ "$(stat -c %u /run/sshd.pid 2>/dev/null || echo -1)" = "0" ]; then
    spid="$(tr -d '[:space:]' < /run/sshd.pid 2>/dev/null || true)"
    if [[ "$spid" =~ ^[1-9][0-9]*$ ]]; then
      pcomm="sshd"
      suid_line="0 0"
      if [ -r "/proc/${spid}/status" ]; then
        suid_line="$(awk '/^Uid:/{print $2, $3; exit}' "/proc/${spid}/status" 2>/dev/null || true)"
      fi
      if [ -r "/proc/${spid}/comm" ]; then
        pcomm="$(tr -d '[:space:]' < "/proc/${spid}/comm" 2>/dev/null || true)"
      fi
      if [ "$suid_line" = "0 0" ] && [ "$pcomm" = "sshd" ]; then
        [[ "$pids" == *" ${spid} "* ]] || pids+="${spid} "
      fi
    fi
  fi
  printf '%s' "$pids"
}

detect_ssh_ports() {
  local include_live="${1:-1}" cfg="" raw="" p sock_active=0 sock_authoritative=0
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    sock_active=1
    local sock_listen
    sock_listen="$(LC_ALL=C systemctl show -p Listen --value ssh.socket 2>/dev/null || true)"
    if [ -n "$sock_listen" ]; then
      sock_authoritative=1
      local -a sock_toks=()
      local sline tok
      while IFS= read -r sline || [ -n "$sline" ]; do
        [ -n "$sline" ] || continue
        read -r -a sock_toks <<< "$sline"
        for tok in "${sock_toks[@]}"; do
          [[ "$tok" == "("* ]] && continue
          local tok_l
          tok_l="$(ascii_lower "$tok")"
          if [[ "$tok_l" =~ ^127\. ]] || [[ "$tok_l" =~ ^\[?::1\]?: ]] || [[ "$tok_l" =~ ^\[?::ffff:127\. ]]; then continue; fi
          if [[ "$tok" =~ :([0-9]+)$ ]]; then
            raw+=$'\n'"${BASH_REMATCH[1]}"
          elif [[ "$tok" =~ ^[0-9]+$ ]]; then
            raw+=$'\n'"$tok"
          fi
        done
      done <<< "$sock_listen"
    fi
  fi
  if [ "$sock_authoritative" -eq 0 ]; then
    cfg="$(sshd_dump_config)"
    if [ -n "$cfg" ]; then
      raw="$(printf '%s\n' "$cfg" | awk '
        $1=="port" && $2~/^[0-9]+$/ { ports[++pc] = $2 }
        $1=="listenaddress" {
          has_la = 1
          if (tolower($2) ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/) next
          n = split($2, a, ":")
          if (n >= 2 && a[n] ~ /^[0-9]+$/) print a[n]
        }
        END {
          if (!has_la) {
            for (i = 1; i <= pc; i++) print ports[i]
          }
        }')"
    fi
  fi
  if [ "$include_live" -eq 1 ] && command -v ss >/dev/null 2>&1; then
    local trusted_pids="" ss_ports=""
    trusted_pids="$(_ssh_trusted_pids)"
    if [ -n "${trusted_pids// /}" ]; then
      ss_ports="$(LC_ALL=C ss -tlnp 2>/dev/null | awk -v tpids="$trusted_pids" '
        {
          addr = $4
          if (tolower(addr) ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/) next
          rest = $0
          hit = 0
          while (match(rest, /"[^"]+",pid=[0-9]+/)) {
            tok = substr(rest, RSTART, RLENGTH)
            rest = substr(rest, RSTART + RLENGTH)
            q2 = index(substr(tok, 2), "\"")
            comm = substr(tok, 2, q2 - 1)
            pid = substr(tok, q2 + 7)
            if (comm == "sshd" && index(tpids, " " pid " ") > 0) hit = 1
          }
          if (!hit) next
          n = split(addr, a, ":"); p = a[n]
          if (p ~ /^[0-9]+$/) print p
        }
      ')"
    fi
    [ -n "$ss_ports" ] && raw+=$'\n'"$ss_ports"
  fi
  local ports=""
  for p in $(printf '%s\n' "$raw" | grep -E '^[0-9]+$' | awk '{print $1 + 0}' | sort -nu || true); do
    is_valid_port "$p" && ports="${ports} ${p}"
  done
  ports="${ports# }"
  [ -n "$ports" ] && echo "$ports" || echo "22"
}

_sshd_split_include_pats() {
  local s="$1" len i=0 ch in_q=0 cur="" has_tok=0
  _SSHD_INC_PATS=()
  len="${#s}"
  while [ "$i" -lt "$len" ]; do
    ch="${s:$i:1}"
    if [ "$in_q" -eq 1 ]; then
      if [ "$ch" = '"' ]; then
        in_q=0
      else
        cur+="$ch"
      fi
    else
      if [ "$ch" = '#' ] && [ "$has_tok" -eq 0 ]; then
        break
      elif [ "$ch" = '"' ]; then
        in_q=1
        has_tok=1
      elif [ "$ch" = ' ' ] || [ "$ch" = $'\t' ]; then
        if [ "$has_tok" -eq 1 ]; then
          [ -n "$cur" ] && _SSHD_INC_PATS+=("$cur")
          cur=""; has_tok=0
        fi
      else
        cur+="$ch"
        has_tok=1
      fi
    fi
    i=$(( i + 1 ))
  done
  if [ "$has_tok" -eq 1 ] && [ -n "$cur" ]; then
    _SSHD_INC_PATS+=("$cur")
  fi
}

_sshd_flatten_config_walk() {
  local file="$1" depth="${2:-0}" ssh_base="${3:-/etc/ssh}" stack="${4:-$'\n'}" canon=""
  [ "$depth" -le 16 ] && [ "${_SSHD_FLAT_STEPS:-0}" -lt 256 ] && [ -f "$file" ] && [ -r "$file" ] || return 0
  canon="$(readlink -f "$file" 2>/dev/null || printf '%s' "$file")"
  case "$stack" in
    *$'\n'"${canon}"$'\n'*) return 0 ;;
  esac
  _SSHD_FLAT_STEPS=$(( ${_SSHD_FLAT_STEPS:-0} + 1 ))
  stack+="${canon}"$'\n'
  local line rest pat m
  local -a pats=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*[Ii][Nn][Cc][Ll][Uu][Dd][Ee]([[:space:]]*=[[:space:]]*|[[:space:]]+)(.+)$ ]]; then
      rest="${BASH_REMATCH[2]}"
      _sshd_split_include_pats "$rest"
      pats=("${_SSHD_INC_PATS[@]}")
      for pat in "${pats[@]}"; do
        [ -n "$pat" ] || continue
        [[ "$pat" == /* ]] || pat="${ssh_base}/${pat}"
        while IFS= read -r m; do
          [ -f "$m" ] && _sshd_flatten_config_walk "$m" "$(( depth + 1 ))" "$ssh_base" "$stack"
        done < <(compgen -G "$pat" 2>/dev/null | LC_ALL=C sort || true)
      done
    else
      printf '%s\n' "$line"
    fi
  done < "$file"
}

_sshd_flatten_config() {
  local _SSHD_FLAT_STEPS=0
  _sshd_flatten_config_walk "${1:-}" "${2:-0}" "${3:-/etc/ssh}" $'\n'
}

_sshd_list_config_files_walk() {
  local file="$1" depth="${2:-0}" ssh_base="${3:-/etc/ssh}" canon=""
  [ "$depth" -le 16 ] && [ -f "$file" ] && [ -r "$file" ] || return 0
  canon="$(readlink -f "$file" 2>/dev/null || printf '%s' "$file")"
  case "${_SSHD_LIST_SEEN:-$'\n'}" in
    *$'\n'"${canon}"$'\n'*) return 0 ;;
  esac
  _SSHD_LIST_SEEN+="${canon}"$'\n'
  printf '%s\n' "$file"
  local line rest pat m
  local -a pats=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*[Ii][Nn][Cc][Ll][Uu][Dd][Ee]([[:space:]]*=[[:space:]]*|[[:space:]]+)(.+)$ ]]; then
      rest="${BASH_REMATCH[2]}"
      _sshd_split_include_pats "$rest"
      pats=("${_SSHD_INC_PATS[@]}")
      for pat in "${pats[@]}"; do
        [ -n "$pat" ] || continue
        [[ "$pat" == /* ]] || pat="${ssh_base}/${pat}"
        while IFS= read -r m; do
          [ -f "$m" ] && _sshd_list_config_files_walk "$m" "$(( depth + 1 ))" "$ssh_base"
        done < <(compgen -G "$pat" 2>/dev/null | LC_ALL=C sort || true)
      done
    fi
  done < "$file"
}

_sshd_list_config_files() {
  local main_cfg="${1:-/etc/ssh/sshd_config}" dropin_dir="${2:-/etc/ssh/sshd_config.d}" ssh_base="${3:-/etc/ssh}"
  local mf _SSHD_LIST_SEEN=$'\n'
  {
    if [ -f "$main_cfg" ]; then
      _sshd_list_config_files_walk "$main_cfg" 0 "$ssh_base"
    elif [ -d "$dropin_dir" ]; then
      for mf in "$dropin_dir"/*.conf; do
        [ -f "$mf" ] && _sshd_list_config_files_walk "$mf" 0 "$ssh_base"
      done
    fi
  } | LC_ALL=C awk '!seen[$0]++'
}

_sshd_has_match_password_yes() {
  local main_cfg="${1:-/etc/ssh/sshd_config}" dropin_dir="${2:-/etc/ssh/sshd_config.d}" ssh_base="${3:-/etc/ssh}"
  local flat="" mf
  if [ -f "$main_cfg" ]; then
    flat="$(_sshd_flatten_config "$main_cfg" 0 "$ssh_base")"
  elif [ -d "$dropin_dir" ]; then
    for mf in "$dropin_dir"/*.conf; do
      [ -f "$mf" ] && flat+="$(_sshd_flatten_config "$mf" 0 "$ssh_base")"$'\n'
    done
  fi
  [ -n "$flat" ] || return 1
  LC_ALL=C awk '
    BEGIN { in_match = 0; hit = 0 }
    {
      line = tolower($0)
      if (line ~ /^[[:space:]]*#/) next
      if (line ~ /^[[:space:]]*match([[:space:]]*=[[:space:]]*|[[:space:]]+|$)/) { in_match = 1; next }
      if (in_match && line ~ /^[[:space:]]*(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)([[:space:]]*=[[:space:]]*|[[:space:]]+)"?yes"?([[:space:]]|#|$)/) hit = 1
    }
    END { exit !hit }
  ' <<< "$flat"
}

_sshd_global_password_enabled() {
  local main_cfg="${1:-/etc/ssh/sshd_config}" dropin_dir="${2:-/etc/ssh/sshd_config.d}" ssh_base="${3:-/etc/ssh}"
  local flat="" mf
  if [ -f "$main_cfg" ]; then
    flat="$(_sshd_flatten_config "$main_cfg" 0 "$ssh_base")"
  elif [ -d "$dropin_dir" ]; then
    for mf in "$dropin_dir"/*.conf; do
      [ -f "$mf" ] && flat+="$(_sshd_flatten_config "$mf" 0 "$ssh_base")"$'\n'
    done
  fi
  [ -n "$flat" ] || return 1
  LC_ALL=C awk '
    BEGIN { pw = ""; kbd = "" }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line == "" || line ~ /^#/) next
      ll = tolower(line)
      if (ll ~ /^match([[:space:]]*=[[:space:]]*|[[:space:]]+|$)/) exit
      if (match(ll, /^(passwordauthentication|kbdinteractiveauthentication|challengeresponseauthentication)([[:space:]]*=[[:space:]]*|[[:space:]]+)/)) {
        kw = substr(ll, 1, RLENGTH)
        sub(/[[:space:]=]+$/, "", kw)
        val = substr(line, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", val)
        if (substr(val, 1, 1) == "\"") {
          sub(/^"/, "", val)
          q = index(val, "\"")
          if (q > 0) val = substr(val, 1, q - 1)
        } else {
          sub(/[[:space:]#].*$/, "", val)
        }
        val = tolower(val)
        if (kw == "passwordauthentication" && pw == "") pw = val
        else if ((kw == "kbdinteractiveauthentication" || kw == "challengeresponseauthentication") && kbd == "") kbd = val
      }
    }
    END { exit !((pw == "yes") || (kbd == "yes")) }
  ' <<< "$flat"
}

ssh_password_auth_enabled() {
  local cfg cfg_ext pw kbd pw_ext kbd_ext
  cfg="$(sshd_dump_config)"
  if [ -n "$cfg" ]; then
    pw="$(printf '%s\n' "$cfg" | awk '$1=="passwordauthentication"{print $2; exit}')"
    kbd="$(printf '%s\n' "$cfg" | awk '$1=="kbdinteractiveauthentication"{print $2; exit}')"
    if [ "$pw" = "no" ] && { [ -z "$kbd" ] || [ "$kbd" = "no" ]; }; then
      # 再用非 root 非回环上下文探测一次，防止 Match User root / Match Address 127.0.0.1 遮蔽全局开启状态
      cfg_ext="$(LC_ALL=C sshd -T -C user=nobody,host=remote.invalid,addr=203.0.113.1 2>/dev/null || true)"
      if [ -n "$cfg_ext" ]; then
        pw_ext="$(printf '%s\n' "$cfg_ext" | awk '$1=="passwordauthentication"{print $2; exit}')"
        kbd_ext="$(printf '%s\n' "$cfg_ext" | awk '$1=="kbdinteractiveauthentication"{print $2; exit}')"
        if [ "$pw_ext" != "no" ] || [ "$kbd_ext" = "yes" ]; then
          return 0
        fi
      fi
      # 检查展开 Include 后首个 Match 之前的全局配置是否已显式开启密码/键盘交互认证
      if _sshd_global_password_enabled; then
        return 0
      fi
      # 展开 Include 顺序后检查 Match 段是否单独开启密码/键盘交互认证（不跨文件重置 in_match）
      if _sshd_has_match_password_yes; then
        return 0
      fi
      return 1
    fi
  fi
  return 0
}

ufw_status_word() {
  command -v ufw >/dev/null 2>&1 || { echo "未安装"; return 0; }
  LC_ALL=C ufw status 2>/dev/null | awk 'NR==1{sub(/^Status: /,""); st=$0} END{print (st ? st : "unknown")}'
}

ufw_is_active() {
  command -v ufw >/dev/null 2>&1 || return 1
  LC_ALL=C ufw status 2>/dev/null | awk 'NR==1{ok=($0~/^Status: active/)} END{exit !ok}'
}

sync_fail2ban_sshd_ports() (
  local ports_csv="$1" tmp=""
  trap 'rm -f "${tmp:-}"' EXIT
  trap 'rm -f "${tmp:-}"; exit 130' INT
  trap 'rm -f "${tmp:-}"; exit 143' TERM
  [ -f "$F2B_CONF" ] || return 0
  [ ! -L "$F2B_CONF" ] || return 1
  tmp="$(mktemp)" || return 1
  if ! awk -v newp="$ports_csv" '
    /^\[/ {
      if (in_sshd && !done) { print "port = " newp; done = 1 }
      in_sshd = ($0 ~ /^\[sshd\][[:space:]]*$/)
      if (in_sshd) seen_sshd = 1
    }
    in_sshd && $0 ~ /^[[:space:]]*port[[:space:]]*=/ {
      print "port = " newp
      done = 1
      next
    }
    { print }
    END {
      if (in_sshd && !done) print "port = " newp
      else if (!seen_sshd) { print ""; print "[sshd]"; print "port = " newp }
    }
  ' "$F2B_CONF" > "$tmp" || ! replace_file_atomic "$F2B_CONF" "$tmp"; then
    rm -f "$tmp"
    tmp=""
    return 1
  fi
  rm -f "$tmp"
  tmp=""
  if systemctl is-active --quiet fail2ban 2>/dev/null; then
    systemctl reload fail2ban 9>&- 2>/dev/null || systemctl restart fail2ban 9>&- 2>/dev/null || return 1
  fi
  return 0
)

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
    elif modprobe -n zram >/dev/null 2>&1 || [ -e /dev/zram0 ]; then
      echo "zram"
    else
      echo "skip:low_disk"
    fi
  else
    echo "skip:enough_ram"
  fi
}

extract_deb822_uris() {
  local f="$1" only_deb="${2:-0}" tok mf
  [ -f "$f" ] || return 0
  while IFS= read -r tok || [ -n "$tok" ]; do
    [ -n "$tok" ] || continue
    case "$tok" in
      mirror+file:*)
        mf="${tok#mirror+file:}"
        if [ -r "$mf" ]; then
          sed -E 's/#.*$//' "$mf" 2>/dev/null | grep -oE 'https?://[^[:space:]]+' || true
        fi
        ;;
      *)
        printf '%s\n' "$tok"
        ;;
    esac
  done < <(LC_ALL=C awk -v only_deb="$only_deb" '
    function flush_uris(    i) {
      if (!st_disabled && (!only_deb || st_has_deb)) {
        for (i = 1; i <= st_uc; i++) print st_uris[i]
      }
      st_disabled = 0; st_has_deb = 0; st_uc = 0; cur_field = ""
    }
    function add_uri_val(val,    n, arr, i) {
      n = split(val, arr, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        if (arr[i] != "") { st_uc++; st_uris[st_uc] = arr[i] }
      }
    }
    function add_types_val(val,    n, arr, i) {
      n = split(val, arr, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        if (tolower(arr[i]) == "deb") st_has_deb = 1
      }
    }
    BEGIN { st_disabled = 0; st_has_deb = 0; st_uc = 0; cur_field = "" }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { flush_uris(); next }
    /^[[:space:]]+/ {
      v = $0; sub(/^[[:space:]]+/, "", v)
      if (cur_field == "uris") add_uri_val(v)
      else if (cur_field == "types") add_types_val(v)
      else if (cur_field == "enabled" && tolower(v) ~ /^(no|false|off|disable|without|0)[[:space:]]*$/) st_disabled = 1
      next
    }
    {
      if ($0 ~ /^[A-Za-z][A-Za-z0-9-]*:[[:space:]]*/) {
        c = index($0, ":")
        cur_field = tolower(substr($0, 1, c - 1))
        v = substr($0, c + 1); sub(/^[[:space:]]+/, "", v)
        if (cur_field == "enabled" && tolower(v) ~ /^(no|false|off|disable|without|0)[[:space:]]*$/) st_disabled = 1
        else if (cur_field == "uris") add_uri_val(v)
        else if (cur_field == "types") add_types_val(v)
      } else {
        cur_field = ""
      }
    }
    END { flush_uris() }
  ' "$f" 2>/dev/null || true)
}

extract_list_uris() {
  local f="$1" only_deb="${2:-0}" line rest uri mf
  [ -f "$f" ] && [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="${line%$'\r'}"
    if [ "$only_deb" -eq 1 ]; then
      [[ "$line" =~ ^[[:space:]]*deb[[:space:]]+(.+)$ ]] || continue
    else
      [[ "$line" =~ ^[[:space:]]*deb(-src)?[[:space:]]+(.+)$ ]] || continue
    fi
    if [ "$only_deb" -eq 1 ]; then
      rest="${BASH_REMATCH[1]}"
    else
      rest="${BASH_REMATCH[2]}"
    fi
    if [[ "$rest" =~ ^\[[^]]+\][[:space:]]+(.+)$ ]]; then
      rest="${BASH_REMATCH[1]}"
    fi
    rest="${rest#"${rest%%[![:space:]]*}"}"
    uri="${rest%%[[:space:]]*}"
    [ -n "$uri" ] || continue
    case "$uri" in
      mirror+file:*)
        mf="${uri#mirror+file:}"
        if [ -r "$mf" ]; then
          sed -E 's/#.*$//' "$mf" 2>/dev/null | grep -oE 'https?://[^[:space:]]+' || true
        fi
        ;;
      *)
        printf '%s\n' "$uri"
        ;;
    esac
  done < "$f"
}

active_apt_uris() {
  local f
  local -a files=()
  [ -f /etc/apt/sources.list ] && files+=("/etc/apt/sources.list")
  if [ -d /etc/apt/sources.list.d ]; then
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
      [ -f "$f" ] && files+=("$f")
    done
  fi
  [ "${#files[@]}" -gt 0 ] || return 0
  for f in "${files[@]}"; do
    case "$f" in
      *.sources)
        extract_deb822_uris "$f"
        ;;
      *)
        extract_list_uris "$f" 0
        ;;
    esac
  done
}

detect_docker_region() {
  if active_apt_uris | LC_ALL=C awk 'BEGIN{hit=0} {l=tolower($0); if(l ~ /huaweicloud|aliyun|aliyuncs|tsinghua|ustc|tencent|tencentyun|163\.com|volces\.com|jdcloud\.com|ksyun\.com|\.cn\/(debian|ubuntu)/) hit=1} END{exit !hit}'; then
    echo "cn"
  else
    echo "global"
  fi
}

is_known_distro_mirror_host() {
  local host
  host="$(ascii_lower "$1")"
  [[ "$host" =~ ^(deb|security|archive|cdn-fastly\.deb|cdn-aws\.deb|ftp\.[a-z0-9-]+)\.debian\.org$ ]] && return 0
  [[ "$host" =~ ^([a-z0-9-]+\.)*(archive|security|ports|changelogs)\.ubuntu\.com$ ]] && return 0
  [[ "$host" =~ ^(mirrors?|repo|deb)\.(aliyun\.com|aliyuncs\.com|cloud\.aliyuncs\.com|tuna\.tsinghua\.edu\.cn|ustc\.edu\.cn|cloud\.tencent\.com|tencentyun\.com|huaweicloud\.com|myhuaweicloud\.com|163\.com|bfsu\.edu\.cn|sjtu\.edu\.cn|zju\.edu\.cn|nju\.edu\.cn|pku\.edu\.cn|lzu\.edu\.cn|iscas\.ac\.cn|volces\.com|jdcloud\.com|ucloud\.cn|ksyun\.com|hetzner\.(com|de)|digitalocean\.com|linode\.com|vultr\.com|ovh\.(net|com)|scaleway\.com|leaseweb\.(net|com)|xtom\.(com|jp|de|hk|nl|us)|edge\.kernel\.org|rackspace\.com|yandex\.ru|cloudfront\.net|fastly\.net)$ ]] && return 0
  [[ "$host" =~ ^[a-z0-9-]+\.mirrors?\.(ovh\.(net|com)|hetzner\.(com|de)|digitalocean\.com|linode\.com|vultr\.com|scaleway\.com|leaseweb\.(net|com)|aliyun\.com|aliyuncs\.com|tencent\.com|tencentyun\.com|huaweicloud\.com|myhuaweicloud\.com)$ ]] && return 0
  return 1
}

is_distro_mirror_file() {
  local mf="$1" has_signed="$2" trusted_keyring="$3"
  local line tok host count=0
  [ -f "$mf" ] && [ -r "$mf" ] || return 1
  [ "$has_signed" -eq 1 ] && [ "$trusted_keyring" -ne 1 ] && return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [ -n "$line" ] || continue
    tok="${line%%[[:space:]]*}"
    count=$(( count + 1 ))
    [[ "$tok" =~ ^https?://([^/[:space:]]+)/(debian|debian-security|ubuntu|ubuntu-ports)/?$ ]] || return 1
    host="${BASH_REMATCH[1]}"
    if [ "$has_signed" -eq 0 ] && ! is_known_distro_mirror_host "$host"; then
      return 1
    fi
  done < "$mf"
  [ "$count" -ge 1 ]
}

is_distro_apt_line() {
  local line="$1" os_id="$2" codename="$3"
  line="${line%$'\r'}"
  local rest="" opts="" has_signed=0 trusted_keyring=0 uri="" suite="" host="" comp host_arch=""
  [[ "$line" =~ ^[[:space:]]*deb(-src)?[[:space:]]+(.+)$ ]] || return 1
  rest="${BASH_REMATCH[2]}"
  host_arch="$(dpkg --print-architecture 2>/dev/null || true)"
  if [[ "$rest" =~ ^\[([^]]+)\][[:space:]]+(.+)$ ]]; then
    opts="${BASH_REMATCH[1]}"
    rest="${BASH_REMATCH[2]}"
    local ot ot_l arch_val a_tok sb_val sb_p
    local -a opt_toks=() arch_toks=() sb_paths=()
    read -r -a opt_toks <<< "$opts"
    for ot in "${opt_toks[@]}"; do
      ot_l="$(ascii_lower "$ot")"
      if [[ "$ot_l" == arch=* ]]; then
        arch_val="${ot#*=}"
        if [[ "$arch_val" == ,* ]] || [[ "$arch_val" == *, ]] || [[ "$arch_val" == *,,* ]]; then
          return 1
        fi
        IFS=',' read -r -a arch_toks <<< "$arch_val"
        [ "${#arch_toks[@]}" -ge 1 ] || return 1
        if [ -n "$host_arch" ]; then
          for a_tok in "${arch_toks[@]}"; do
            [ -n "$a_tok" ] && [ "$a_tok" = "$host_arch" ] || return 1
          done
        fi
      elif [[ "$ot_l" == signed-by=* ]]; then
        has_signed=1
        sb_val="${ot#*=}"
        [ -n "$sb_val" ] || return 1
        if [[ "$sb_val" == ,* ]] || [[ "$sb_val" == *, ]] || [[ "$sb_val" == *,,* ]]; then
          return 1
        fi
        IFS=',' read -r -a sb_paths <<< "$sb_val"
        [ "${#sb_paths[@]}" -ge 1 ] || return 1
        for sb_p in "${sb_paths[@]}"; do
          [ -n "$sb_p" ] || return 1
          case "${os_id}:${sb_p}" in
            debian:/usr/share/keyrings/debian-archive-keyring.gpg|debian:/usr/share/keyrings/debian-archive-keyring.pgp|debian:/etc/apt/trusted.gpg.d/debian-archive-keyring.gpg|debian:/etc/apt/trusted.gpg.d/debian-archive-keyring.pgp)
              ;;
            ubuntu:/usr/share/keyrings/ubuntu-archive-keyring.gpg|ubuntu:/etc/apt/trusted.gpg.d/ubuntu-archive-keyring.gpg)
              ;;
            *) return 1 ;;
          esac
        done
        trusted_keyring=1
      else
        return 1
      fi
    done
  fi
  local -a toks=()
  read -r -a toks <<< "$rest"
  [ "${#toks[@]}" -ge 3 ] || return 1
  uri="${toks[0]}"
  suite="${toks[1]}"
  case "$uri" in
    mirror+file:*)
      is_distro_mirror_file "${uri#mirror+file:}" "$has_signed" "$trusted_keyring" || return 1
      ;;
    *)
      [[ "$uri" =~ ^https?://([^/[:space:]]+)/(debian|debian-security|ubuntu|ubuntu-ports)/?$ ]] || return 1
      host="${BASH_REMATCH[1]}"
      if [ "$has_signed" -eq 0 ] && ! is_known_distro_mirror_host "$host"; then
        return 1
      fi
      [ "$has_signed" -eq 1 ] && [ "$trusted_keyring" -ne 1 ] && return 1
      ;;
  esac
  if [ -n "$codename" ]; then
    [[ "$suite" =~ ^${codename}(-(updates|backports|backports-sloppy|security|proposed|proposed-updates))?$ ]] || return 1
  fi
  local comp_cnt=0
  for comp in "${toks[@]:2}"; do
    [[ "$comp" == \#* ]] && break
    case "$os_id" in
      debian) [[ "$comp" =~ ^(main|contrib|non-free|non-free-firmware)$ ]] || return 1 ;;
      ubuntu) [[ "$comp" =~ ^(main|restricted|universe|multiverse)$ ]] || return 1 ;;
      *)      [[ "$comp" =~ ^(main|contrib|non-free|non-free-firmware|restricted|universe|multiverse)$ ]] || return 1 ;;
    esac
    comp_cnt=$(( comp_cnt + 1 ))
  done
  [ "$comp_cnt" -ge 1 ]
}

_pgp_extract_fprs_py() {
  local path="$1"
  [ -r "$path" ] || return 1
  python3 - "$path" << 'PY' 2>/dev/null
import base64, hashlib, sys

def crc24(data):
    crc = 0xB704CE
    for b in data:
        crc ^= b << 16
        for _ in range(8):
            crc <<= 1
            if crc & 0x1000000:
                crc ^= 0x1864CFB
    return crc & 0xFFFFFF

def decode_armored_blocks(raw):
    text = raw.decode("ascii", errors="strict")
    n_text = len(text)
    marker_b = "-----BEGIN PGP PUBLIC KEY BLOCK-----"
    marker_e = "-----END PGP PUBLIC KEY BLOCK-----"
    chunks = []
    pos = 0
    while True:
        s = text.find(marker_b, pos)
        if s < 0:
            if text[pos:].strip():
                sys.exit(1)
            break
        if text[pos:s].strip():
            sys.exit(1)
        s_end = text.find("\n", s)
        if s_end < 0:
            sys.exit(1)
        if text[s + len(marker_b) : s_end].strip():
            sys.exit(1)
        e = text.find(marker_e, s_end + 1)
        if e < 0:
            sys.exit(1)
        if e > s_end + 1 and text[e - 1] != "\n":
            sys.exit(1)
        e_end = text.find("\n", e)
        if e_end < 0:
            e_end = n_text
        if text[e + len(marker_e) : e_end].strip():
            sys.exit(1)
        block = text[s_end + 1 : e]
        pos = e_end + 1 if e_end < n_text else n_text
        lines = [ln.rstrip("\r") for ln in block.splitlines()]
        idx = 0
        has_hdr = False
        while idx < len(lines):
            ln = lines[idx].strip()
            if ln == "":
                idx += 1
                break
            if ": " in ln or ln.endswith(":"):
                has_hdr = True
                idx += 1
            elif has_hdr:
                sys.exit(1)
            else:
                break
        b64_lines = []
        expected_crc = None
        for ln in lines[idx:]:
            ln_s = ln.strip()
            if not ln_s:
                continue
            if expected_crc is not None:
                sys.exit(1)
            if ln_s.startswith("="):
                crc_bytes = base64.b64decode(ln_s[1:], validate=True)
                if len(crc_bytes) != 3:
                    sys.exit(1)
                expected_crc = int.from_bytes(crc_bytes, "big")
                continue
            b64_lines.append(ln_s)
        if not b64_lines:
            sys.exit(1)
        payload = base64.b64decode("".join(b64_lines), validate=True)
        if expected_crc is not None and crc24(payload) != expected_crc:
            sys.exit(1)
        chunks.append(payload)
    if not chunks:
        sys.exit(1)
    return b"".join(chunks)

def parse_packets(data):
    fprs = []
    pos = 0
    n = len(data)
    while pos < n:
        ctb = data[pos]
        pos += 1
        if not (ctb & 0x80):
            sys.exit(1)
        if ctb & 0x40:
            tag = ctb & 0x3F
            parts = []
            while True:
                if pos >= n:
                    sys.exit(1)
                b1 = data[pos]
                pos += 1
                if b1 < 192:
                    plen = b1
                    partial = False
                elif b1 < 224:
                    if pos >= n:
                        sys.exit(1)
                    b2 = data[pos]
                    pos += 1
                    plen = ((b1 - 192) << 8) + b2 + 192
                    partial = False
                elif b1 == 255:
                    if pos + 4 > n:
                        sys.exit(1)
                    plen = int.from_bytes(data[pos : pos + 4], "big")
                    pos += 4
                    partial = False
                else:
                    plen = 1 << (b1 & 0x1F)
                    partial = True
                if pos + plen > n:
                    sys.exit(1)
                parts.append(data[pos : pos + plen])
                pos += plen
                if not partial:
                    break
            body = b"".join(parts)
        else:
            tag = (ctb >> 2) & 0x0F
            ltype = ctb & 0x03
            if ltype == 0:
                if pos + 1 > n:
                    sys.exit(1)
                plen = data[pos]
                pos += 1
            elif ltype == 1:
                if pos + 2 > n:
                    sys.exit(1)
                plen = int.from_bytes(data[pos : pos + 2], "big")
                pos += 2
            elif ltype == 2:
                if pos + 4 > n:
                    sys.exit(1)
                plen = int.from_bytes(data[pos : pos + 4], "big")
                pos += 4
            else:
                plen = n - pos
            if pos + plen > n:
                sys.exit(1)
            body = data[pos : pos + plen]
            pos += plen
        if tag in (6, 14):
            if not body:
                sys.exit(1)
            ver = body[0]
            if ver == 4:
                if len(body) > 65535:
                    sys.exit(1)
                fprs.append(hashlib.sha1(b"\x99" + len(body).to_bytes(2, "big") + body).hexdigest().upper())
            elif ver == 6:
                if len(body) > 0xFFFFFFFF:
                    sys.exit(1)
                fprs.append(hashlib.sha256(b"\x9b" + len(body).to_bytes(4, "big") + body).hexdigest().upper())
            else:
                sys.exit(1)
    if not fprs:
        sys.exit(1)
    return fprs

with open(sys.argv[1], "rb") as fh:
    raw = fh.read()
if not raw:
    sys.exit(1)
if b"-----BEGIN PGP PUBLIC KEY BLOCK-----" in raw:
    pkt_bytes = decode_armored_blocks(raw)
else:
    pkt_bytes = raw
for fpr in parse_packets(pkt_bytes):
    print(fpr)
PY
}

_deb822_verified_pgp_stanzas() {
  local f="$1" os_id="$2"
  [ -f "$f" ] || return 0
  grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$f" 2>/dev/null || return 0
  local extractor=""
  if command -v gpg >/dev/null 2>&1; then
    extractor="gpg"
  elif command -v python3 >/dev/null 2>&1; then
    extractor="python3"
  else
    return 0
  fi
  local -a kr_files=()
  local kf
  case "$os_id" in
    debian)
      for kf in /usr/share/keyrings/debian-archive-keyring.gpg /usr/share/keyrings/debian-archive-keyring.pgp /etc/apt/trusted.gpg.d/debian-archive-keyring.gpg /etc/apt/trusted.gpg.d/debian-archive-keyring.pgp; do
        [ -r "$kf" ] && kr_files+=("$kf")
      done
      ;;
    ubuntu)
      for kf in /usr/share/keyrings/ubuntu-archive-keyring.gpg /etc/apt/trusted.gpg.d/ubuntu-archive-keyring.gpg; do
        [ -r "$kf" ] && kr_files+=("$kf")
      done
      ;;
    *) return 0 ;;
  esac
  [ "${#kr_files[@]}" -gt 0 ] || return 0
  (
    local gpg_home="" tmp_blk="" official_fprs="" kf_fprs="" fpr_item extracted=""
    trap 'rm -rf "${gpg_home:-}" "${tmp_blk:-}"' EXIT
    trap 'rm -rf "${gpg_home:-}" "${tmp_blk:-}"; exit 130' INT
    trap 'rm -rf "${gpg_home:-}" "${tmp_blk:-}"; exit 143' TERM
    if [ "$extractor" = "gpg" ]; then
      gpg_home="$(mktemp -d)" || exit 0
      chmod 700 "$gpg_home" 2>/dev/null || true
    fi
    tmp_blk="$(mktemp)" || exit 0
    chmod 600 "$tmp_blk" 2>/dev/null || true
    for kf in "${kr_files[@]}"; do
      if [ "$extractor" = "gpg" ]; then
        kf_fprs="$(LC_ALL=C gpg --batch --no-default-keyring --homedir "$gpg_home" --with-colons --show-keys "$kf" 2>/dev/null | awk -F: '$1=="fpr" && $10!="" {print $10}' || true)"
      else
        kf_fprs="$(_pgp_extract_fprs_py "$kf" || true)"
      fi
      while IFS= read -r fpr_item; do
        [ -n "$fpr_item" ] && [[ "$official_fprs" != *" ${fpr_item} "* ]] && official_fprs+=" ${fpr_item} "
      done <<< "$kf_fprs"
    done
    [ -n "${official_fprs// /}" ] || exit 0
    extracted="$(LC_ALL=C awk '
    function reset_s() { st_uri=0; st_in=0; cur_f=""; b_cnt=0; st_b=0; st_bad=0 }
    function flush_s(    i) {
      if (st_uri > 0) {
        st_idx++
        if (st_b > 0 && !st_in && !st_bad) {
          print "C STANZA " st_idx
          for (i = 1; i <= b_cnt; i++) print pgp_buf[i]
        }
      }
      reset_s()
    }
    function push_c(s) { b_cnt++; pgp_buf[b_cnt] = "C " s }
    function push_d(s) { b_cnt++; pgp_buf[b_cnt] = "D " s }
    function handle_f(field, val,    n, arr, i, end_pos) {
      if (field == "uris") {
        n = split(val, arr, /[[:space:]]+/)
        for (i = 1; i <= n; i++) if (arr[i] != "") st_uri++
      } else if (field == "signed-by") {
        if (val == "") return
        if (st_in) {
          push_d(val)
          if (val ~ /^-----END PGP PUBLIC KEY BLOCK-----[[:space:]]*$/) {
            push_c("END")
            st_in = 0
          }
          return
        }
        if (val ~ /^-----BEGIN PGP PUBLIC KEY BLOCK-----[[:space:]]*$/) {
          st_b++
          push_c("START")
          push_d(val)
          st_in = 1
        }
      }
    }
    BEGIN { st_idx=0; reset_s() }
    { sub(/\r$/, "") }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { flush_s(); next }
    /^[[:space:]]+/ {
      if (cur_f != "") {
        v = $0; sub(/^[[:space:]]+/, "", v)
        handle_f(cur_f, v)
      } else {
        st_bad = 1
      }
      next
    }
    {
      if ($0 ~ /^[A-Za-z][A-Za-z0-9-]*:[[:space:]]*/) {
        col = index($0, ":")
        cur_f = tolower(substr($0, 1, col - 1))
        v = substr($0, col + 1); sub(/^[[:space:]]+/, "", v)
        handle_f(cur_f, v)
      } else {
        cur_f = ""
        st_bad = 1
      }
    }
    END { flush_s() }
  ' "$f" 2>/dev/null || true)"
    local out="," line payload cur_s="" s_ok=1 s_blk_cnt=0 in_blk=0 blk_fprs="" fpr_line fpr_cnt=0
    while IFS= read -r line; do
      case "$line" in
        "C STANZA "*)
          if [ -n "$cur_s" ] && [ "$s_ok" -eq 1 ] && [ "$s_blk_cnt" -ge 1 ]; then
            out+="${cur_s},"
          fi
          cur_s="${line#C STANZA }"
          s_ok=1
          s_blk_cnt=0
          in_blk=0
          ;;
        "C START")
          : > "$tmp_blk"
          in_blk=1
          ;;
        "C END")
          in_blk=0
          s_blk_cnt=$(( s_blk_cnt + 1 ))
          fpr_cnt=0
          if [ "$extractor" = "gpg" ]; then
            blk_fprs="$(LC_ALL=C gpg --batch --no-default-keyring --homedir "$gpg_home" --with-colons --show-keys "$tmp_blk" 2>/dev/null | awk -F: '$1=="fpr" && $10!="" {print $10}')" || blk_fprs=""
          else
            blk_fprs="$(_pgp_extract_fprs_py "$tmp_blk")" || blk_fprs=""
          fi
          if [ -n "$blk_fprs" ]; then
            while IFS= read -r fpr_line; do
              [ -n "$fpr_line" ] || continue
              fpr_cnt=$(( fpr_cnt + 1 ))
              if [[ "$official_fprs" != *" ${fpr_line} "* ]]; then
                s_ok=0
                break
              fi
            done <<< "$blk_fprs"
            [ "$fpr_cnt" -ge 1 ] || s_ok=0
          else
            s_ok=0
          fi
          ;;
        "D "*)
          if [ "$in_blk" -eq 1 ]; then
            payload="${line#D }"
            payload="${payload%$'\r'}"
            if [ "$payload" = "." ]; then
              printf '\n' >> "$tmp_blk"
            else
              printf '%s\n' "$payload" >> "$tmp_blk"
            fi
          fi
          ;;
      esac
    done <<< "$extracted"
    if [ -n "$cur_s" ] && [ "$s_ok" -eq 1 ] && [ "$s_blk_cnt" -ge 1 ]; then
      out+="${cur_s},"
    fi
    [ "$out" != "," ] && printf '%s' "$out"
    exit 0
  )
}

_scan_deb822_file() {
  local f="$1" os_id="$2" codename="$3" mode="${4:-is_distro}" host_arch="" verified_pgp=""
  [ -f "$f" ] || return 1
  host_arch="$(dpkg --print-architecture 2>/dev/null || true)"
  verified_pgp="$(_deb822_verified_pgp_stanzas "$f" "$os_id")"
  LC_ALL=C awk -v os_id="$os_id" -v codename="$codename" -v host_arch="$host_arch" -v verified_pgp="$verified_pgp" -v mode="$mode" '
    function is_known_host(h) {
      h = tolower(h)
      if (h ~ /^(deb|security|archive|cdn-fastly\.deb|cdn-aws\.deb|ftp\.[a-z0-9-]+)\.debian\.org$/) return 1
      if (h ~ /^([a-z0-9-]+\.)*(archive|security|ports|changelogs)\.ubuntu\.com$/) return 1
      if (h ~ /^(mirrors?|repo|deb)\.(aliyun\.com|aliyuncs\.com|cloud\.aliyuncs\.com|tuna\.tsinghua\.edu\.cn|ustc\.edu\.cn|cloud\.tencent\.com|tencentyun\.com|huaweicloud\.com|myhuaweicloud\.com|163\.com|bfsu\.edu\.cn|sjtu\.edu\.cn|zju\.edu\.cn|nju\.edu\.cn|pku\.edu\.cn|lzu\.edu\.cn|iscas\.ac\.cn|volces\.com|jdcloud\.com|ucloud\.cn|ksyun\.com|hetzner\.(com|de)|digitalocean\.com|linode\.com|vultr\.com|ovh\.(net|com)|scaleway\.com|leaseweb\.(net|com)|xtom\.(com|jp|de|hk|nl|us)|edge\.kernel\.org|rackspace\.com|yandex\.ru|cloudfront\.net|fastly\.net)$/) return 1
      if (h ~ /^[a-z0-9-]+\.mirrors?\.(ovh\.(net|com)|hetzner\.(com|de)|digitalocean\.com|linode\.com|vultr\.com|scaleway\.com|leaseweb\.(net|com)|aliyun\.com|aliyuncs\.com|tencent\.com|tencentyun\.com|huaweicloud\.com|myhuaweicloud\.com)$/) return 1
      return 0
    }
    function reset_stanza() {
      st_uri_cnt = 0; st_host_cnt = 0; st_suite_match = 0; st_suite_bad = 0; st_third_party = 0; st_has_signed = 0; st_trusted_signed = 0; st_inline_signed = 0; st_in_pgp_block = 0; st_disabled = 0; st_has_deb = 0; st_has_deb_src = 0; st_bad_type = 0; st_bad_arch = 0; st_seen_en = 0; st_en_vals = 0; st_seen_ty = 0; st_seen_ar = 0; st_seen_ur = 0; st_seen_sb = 0; st_seen_su = 0; st_seen_co = 0; cur_field = ""; st_line_cnt = 0
    }
    function flush_stanza(    i, st_bad) {
      st_bad = 0
      if (st_third_party || st_in_pgp_block || st_bad_type || st_bad_arch || (st_seen_en && st_en_vals != 1)) st_bad = 1
      if (st_uri_cnt > 0) {
        st_idx++
        if (!st_has_deb && !st_has_deb_src) st_bad = 1
        if (st_suite_bad) st_bad = 1
        if (codename != "" && !st_suite_match) st_bad = 1
        if (st_has_signed && !st_trusted_signed && !st_inline_signed) st_bad = 1
        if (st_inline_signed && index(verified_pgp, "," st_idx ",") == 0) st_bad = 1
        if (!st_has_signed || st_inline_signed) {
          for (i = 1; i <= st_host_cnt; i++) {
            if (!is_known_host(st_hosts[i])) st_bad = 1
          }
        }
        if (!st_disabled) total_uris += st_uri_cnt
        if (!st_bad && !st_disabled && st_has_deb_src) distro_deb_src = 1
      }
      if (st_bad) bad = 1
      if (mode == "extract_nondistro" && (st_bad || st_disabled) && st_uri_cnt > 0) {
        if (out_cnt > 0) print ""
        for (i = 1; i <= st_line_cnt; i++) print st_lines[i]
        out_cnt++
      }
      reset_stanza()
    }
    function check_mirror_file(mf,    mline, mn, marr, m_cnt, h) {
      m_cnt = 0
      while ((getline mline < mf) > 0) {
        sub(/#.*$/, "", mline)
        sub(/\r$/, "", mline)
        sub(/^[[:space:]]+/, "", mline)
        mn = split(mline, marr, /[[:space:]]+/)
        if (mn < 1 || marr[1] == "") continue
        if (marr[1] !~ /^https?:\/\/[^\/[:space:]]+\/(debian|debian-security|ubuntu|ubuntu-ports)\/?$/) {
          st_third_party = 1
          continue
        }
        m_cnt++
        h = marr[1]; sub(/^https?:\/\//, "", h); sub(/\/.*/, "", h)
        st_host_cnt++; st_hosts[st_host_cnt] = h
      }
      close(mf)
      if (m_cnt == 0) st_third_party = 1
    }
    function check_field(field, val,    n, arr, i, h, ac, en_l) {
      if (field == "enabled") {
        en_l = tolower(val)
        sub(/[[:space:]]+$/, "", en_l)
        if (en_l == "") return
        st_en_vals++
        if (st_en_vals > 1) { st_third_party = 1; return }
        if (en_l ~ /^(no|false|off|disable|without|0)$/) st_disabled = 1
        else if (en_l ~ /^(yes|true|on|enable|with|1)$/) {}
        else st_third_party = 1
      } else if (field == "types") {
        n = split(val, arr, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (arr[i] == "") continue
          if (arr[i] == "deb") st_has_deb = 1
          else if (arr[i] == "deb-src") st_has_deb_src = 1
          else st_bad_type = 1
        }
      } else if (field == "architectures") {
        n = split(val, arr, /[[:space:]]+/)
        ac = 0
        for (i = 1; i <= n; i++) {
          if (arr[i] == "") continue
          ac++
          if (host_arch != "" && arr[i] != host_arch) st_bad_arch = 1
        }
        if (host_arch != "" && ac > 1) st_bad_arch = 1
      } else if (field == "uris") {
        n = split(val, arr, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (arr[i] == "") continue
          st_uri_cnt++
          if (arr[i] ~ /^mirror\+file:/) {
            check_mirror_file(substr(arr[i], 13))
            continue
          }
          if (arr[i] !~ /^https?:\/\/[^\/[:space:]]+\/(debian|debian-security|ubuntu|ubuntu-ports)\/?$/) { st_third_party = 1; continue }
          h = arr[i]; sub(/^https?:\/\//, "", h); sub(/\/.*/, "", h)
          st_host_cnt++; st_hosts[st_host_cnt] = h
        }
      } else if (field == "signed-by") {
        st_has_signed = 1
        if (val == "") return
        if (st_in_pgp_block) {
          if (val ~ /^-----END PGP PUBLIC KEY BLOCK-----[[:space:]]*$/) st_in_pgp_block = 0
          return
        }
        if (val ~ /^-----BEGIN PGP PUBLIC KEY BLOCK-----[[:space:]]*$/) {
          st_inline_signed = 1
          st_in_pgp_block = 1
          return
        }
        if (os_id == "debian" && val ~ /^\/(usr\/share\/keyrings|etc\/apt\/trusted\.gpg\.d)\/debian-archive-keyring\.(gpg|pgp)[[:space:]]*$/) st_trusted_signed = 1
        else if (os_id == "ubuntu" && val ~ /^\/(usr\/share\/keyrings|etc\/apt\/trusted\.gpg\.d)\/ubuntu-archive-keyring\.gpg[[:space:]]*$/) st_trusted_signed = 1
        else st_third_party = 1
      } else if (field == "suites") {
        n = split(val, arr, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (arr[i] == "") continue
          if (codename != "") {
            if (arr[i] ~ ("^" codename "(-(updates|backports|backports-sloppy|security|proposed|proposed-updates))?$")) st_suite_match = 1
            else st_suite_bad = 1
          } else {
            st_suite_match = 1
          }
        }
      } else if (field == "components") {
        n = split(val, arr, /[[:space:]]+/)
        for (i = 1; i <= n; i++) {
          if (arr[i] == "") continue
          if (os_id == "debian" && arr[i] !~ /^(main|contrib|non-free|non-free-firmware)$/) st_third_party = 1
          else if (os_id == "ubuntu" && arr[i] !~ /^(main|restricted|universe|multiverse)$/) st_third_party = 1
        }
      } else {
        st_third_party = 1
      }
    }
    BEGIN {
      bad = 0; total_uris = 0; out_cnt = 0; st_idx = 0; distro_deb_src = 0; reset_stanza()
    }
    /^[[:space:]]*$/ { flush_stanza(); next }
    {
      if (mode == "extract_nondistro") { st_line_cnt++; st_lines[st_line_cnt] = $0 }
    }
    /^[[:space:]]*#/ { next }
    /^[[:space:]]+/ {
      if (cur_field != "") {
        val = $0; sub(/^[[:space:]]+/, "", val)
        check_field(cur_field, val)
      } else {
        st_third_party = 1
      }
      next
    }
    {
      if ($0 ~ /^[A-Za-z][A-Za-z0-9-]*:[[:space:]]*/) {
        colon = index($0, ":")
        cur_field = tolower(substr($0, 1, colon - 1))
        if (cur_field == "enabled") { if (st_seen_en) st_third_party = 1; st_seen_en = 1 }
        else if (cur_field == "types") { if (st_seen_ty) st_third_party = 1; st_seen_ty = 1 }
        else if (cur_field == "architectures") { if (st_seen_ar) st_third_party = 1; st_seen_ar = 1 }
        else if (cur_field == "uris") { if (st_seen_ur) st_third_party = 1; st_seen_ur = 1 }
        else if (cur_field == "signed-by") { if (st_seen_sb) st_third_party = 1; st_seen_sb = 1 }
        else if (cur_field == "suites") { if (st_seen_su) st_third_party = 1; st_seen_su = 1 }
        else if (cur_field == "components") { if (st_seen_co) st_third_party = 1; st_seen_co = 1 }
        val = substr($0, colon + 1)
        sub(/^[[:space:]]+/, "", val)
        check_field(cur_field, val)
      } else {
        cur_field = ""
        st_third_party = 1
      }
    }
    END {
      flush_stanza()
      if (mode == "is_distro") exit ((bad || total_uris == 0) ? 1 : 0)
      if (mode == "has_distro_deb_src") exit (distro_deb_src ? 0 : 1)
      exit 0
    }
  ' "$f" 2>/dev/null
}

is_distro_sources_file() {
  local f="$1" os_id="$2" codename="$3"
  case "$f" in
    *.sources)
      _scan_deb822_file "$f" "$os_id" "$codename" is_distro
      return $?
      ;;
    *.list)
      [ -f "$f" ] && [ -r "$f" ] || return 1
      local line count=0
      while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*deb(-src)?[[:space:]]+ ]] || continue
        count=$(( count + 1 ))
        is_distro_apt_line "$line" "$os_id" "$codename" || return 1
      done < "$f"
      [ "$count" -gt 0 ]
      return $?
      ;;
  esac
  return 1
}

_extract_nondistro_deb822_stanzas() {
  local f="$1" os_id="$2" codename="$3"
  [ -f "$f" ] || return 0
  _scan_deb822_file "$f" "$os_id" "$codename" extract_nondistro
}

list_distro_apt_files() {
  local os_id codename f
  os_id="$(. /etc/os-release 2>/dev/null && printf '%s' "${ID:-}" || true)"
  codename="$(. /etc/os-release 2>/dev/null && printf '%s' "${VERSION_CODENAME:-}" || true)"
  [ -f /etc/apt/sources.list ] && printf '%s\n' "/etc/apt/sources.list"
  if [ -d /etc/apt/sources.list.d ]; then
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
      [ -f "$f" ] || continue
      if is_distro_sources_file "$f" "$os_id" "$codename"; then
        printf '%s\n' "$f"
      fi
    done
  fi
}

has_nodequality_mount() {
  awk '/nodequality/{found=1} END{exit !found}' /proc/mounts 2>/dev/null
}

detect_apt_mirror_summary() {
  local f hosts="" uris=""
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    case "$f" in
      *.sources)
        uris+=$'\n'"$(extract_deb822_uris "$f" 1)"
        ;;
      *)
        uris+=$'\n'"$(extract_list_uris "$f" 1)"
        ;;
    esac
  done < <(list_distro_apt_files)
  hosts="$(printf '%s\n' "$uris" \
    | LC_ALL=C grep -iE '^https?://[^/[:space:]]+(/pub|/mirror|/mirrors|/os)?/(debian|debian-security|ubuntu|ubuntu-ports)(/|$)' \
    | LC_ALL=C grep -ioE 'https?://[^/[:space:]]+' \
    | LC_ALL=C sed -E 's|^[Hh][Tt][Tt][Pp][Ss]?://||' \
    | sort -u \
    | paste -sd, - \
    | sed 's/,/, /g' || true)"
  if [ -z "$hosts" ]; then
    uris=""
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
      [ -f "$f" ] || continue
      case "$f" in
        *.sources) uris+=$'\n'"$(extract_deb822_uris "$f" 1)" ;;
        *)         uris+=$'\n'"$(extract_list_uris "$f" 1)" ;;
      esac
    done
    hosts="$(printf '%s\n' "$uris" \
      | LC_ALL=C grep -iE '^https?://[^/[:space:]]+(/pub|/mirror|/mirrors|/os)?/(debian|debian-security|ubuntu|ubuntu-ports)(/|$)' \
      | LC_ALL=C grep -ioE 'https?://[^/[:space:]]+' \
      | LC_ALL=C sed -E 's|^[Hh][Tt][Tt][Pp][Ss]?://||' \
      | sort -u \
      | paste -sd, - \
      | sed 's/,/, /g' || true)"
  fi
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
  local iface qdisc qdisc_custom=0 tz swap_existed ufw_active f2b_active=0 f2b_enabled=0
  iface="$(detect_default_iface)"
  qdisc="$(detect_root_qdisc "$iface")"
  iface_has_custom_shaper "$iface" && qdisc_custom=1 || true
  tz="$(detect_timezone)"
  swap_existed=0
  if [ -e "$SWAPFILE" ] || [ -L "$SWAPFILE" ]; then swap_existed=1; fi
  ufw_active=0
  ufw_is_active && ufw_active=1
  systemctl is-active --quiet fail2ban 2>/dev/null && f2b_active=1 || true
  systemctl is-enabled --quiet fail2ban 2>/dev/null && f2b_enabled=1 || true

  if ! (
    snap_tmp=""
    trap 'rm -f "${snap_tmp:-}"' EXIT
    trap 'rm -f "${snap_tmp:-}"; exit 130' INT
    trap 'rm -f "${snap_tmp:-}"; exit 143' TERM
    snap_tmp="$(mktemp "${SNAPSHOT}.XXXXXX")" || exit 1
    snap_ok=1
    {
      printf 'CREATED_AT=%q\n' "$(date -Is 2>/dev/null || date)" \
      && printf 'DEFAULT_IFACE=%q\n' "$iface" \
      && printf 'ROOT_QDISC=%q\n' "$qdisc" \
      && printf 'QDISC_HAS_CUSTOM_SHAPER=%q\n' "$qdisc_custom" \
      && printf 'TIMEZONE=%q\n' "$tz" \
      && printf 'SWAPFILE_PREEXISTED=%q\n' "$swap_existed" \
      && printf 'UFW_WAS_ACTIVE=%q\n' "$ufw_active" \
      && printf 'F2B_WAS_ACTIVE=%q\n' "$f2b_active" \
      && printf 'F2B_WAS_ENABLED=%q\n' "$f2b_enabled" \
      && {
        for key in "${SNAPSHOT_SYSCTL_KEYS[@]}"; do
          val="$(sysctl -n "$key" 2>/dev/null | tr '\t' ' ' | tr -s ' ' || true)"
          safe_key="${key//./_}"
          safe_key="${safe_key//-/_}"
          printf 'SYSCTL_%s=%q\n' "$safe_key" "$val" || { snap_ok=0; break; }
        done
        [ "$snap_ok" -eq 1 ]
      }
    } > "$snap_tmp" && [ -s "$snap_tmp" ] && mv -f "$snap_tmp" "$SNAPSHOT" && { snap_tmp=""; exit 0; }
    exit 1
  ); then
    die "写入基线快照失败"
  fi
  ok "已记录首次改动前基线快照: ${SNAPSHOT}"
}

cleanup_snapshot_if_idle() {
  [ "${FOXVPS_IN_ROLLBACK:-0}" -eq 1 ] && return 0
  local remaining_owned="" remaining_bak=""
  [ -d "$STATE_DIR" ] || return 0
  remaining_owned="$(find "$STATE_DIR" -maxdepth 1 -name '*.owned' -print -quit 2>/dev/null || true)"
  [ -d "$BACKUP_DIR" ] && remaining_bak="$(find "$BACKUP_DIR" \( -type f -o -type l \) -print -quit 2>/dev/null || true)"
  if [ -z "$remaining_owned" ] && [ -z "$remaining_bak" ]; then
    rm -f "$SNAPSHOT"
  fi
}

_is_local_script_file() {
  local src="${1:-}"
  [ -n "$src" ] && [ -f "$src" ] && [ -r "$src" ] || return 1
  [[ "$src" != /dev/fd/* ]] && [[ "$src" != /proc/self/fd/* ]] && [[ "$src" != /proc/*/fd/* ]] && [[ "$src" != /dev/stdin ]] || return 1
  head -n 1 "$src" 2>/dev/null | grep -q '^#!/' || return 1
  grep -qx "VERSION=\"${VERSION}\"" "$src" 2>/dev/null || return 1
}

self_install_quiet() {
  [ "$(id -u)" -eq 0 ] || return 0
  local src="${BASH_SOURCE[0]:-}" bin_dir
  bin_dir="$(dirname "$INSTALL_BIN")"
  if _is_local_script_file "$src"; then
    if [ -f "$INSTALL_BIN" ] && { [ "$src" -ef "$INSTALL_BIN" ] || cmp -s "$src" "$INSTALL_BIN" 2>/dev/null; }; then
      return 0
    fi
    if [ -f "$INSTALL_BIN" ]; then
      local inst_ver=""
      inst_ver="$(grep -m1 '^VERSION=' "$INSTALL_BIN" 2>/dev/null | cut -d'"' -f2 || true)"
      if [ -n "$inst_ver" ] && [ "$inst_ver" != "$VERSION" ] \
        && [ "$(printf '%s\n%s\n' "$VERSION" "$inst_ver" | sort -V | tail -n1)" = "$inst_ver" ]; then
        return 0
      fi
    fi
    mkdir -p "$bin_dir" 2>/dev/null || return 0
    if (
      tmp=""
      trap 'rm -f "${tmp:-}"' EXIT
      trap 'rm -f "${tmp:-}"; exit 130' INT
      trap 'rm -f "${tmp:-}"; exit 143' TERM
      tmp="$(mktemp "${bin_dir}/.foxvps.XXXXXX")" || exit 1
      cp -f "$src" "$tmp" 2>/dev/null && chmod 755 "$tmp" && mv -f "$tmp" "$INSTALL_BIN" 2>/dev/null && { tmp=""; exit 0; }
      exit 1
    ); then
      ok "已安装全局命令 ${INSTALL_BIN}，以后直接输入 foxvps 即可打开"
    fi
  elif [ ! -s "$INSTALL_BIN" ]; then
    info "当前以流式方式运行，未自动二次联网下载；如需安装全局命令 foxvps，可执行: curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 ${REPO_RAW_URL} -o ~/foxvps.sh && bash ~/foxvps.sh"
  fi
}

download_script() {
  local dest="$1" primary="$2" fallback="${3:-}"
  command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装: apt update && apt install -y curl"
  [ -n "$dest" ] && [ -f "$dest" ] && [ ! -L "$dest" ] || die "下载目标临时文件无效"
  : > "$dest"
  if curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 "$primary" -o "$dest" && [ -s "$dest" ]; then
    return 0
  fi
  : > "$dest"
  if [ -n "$fallback" ]; then
    warn "主地址下载失败，尝试备用地址: ${fallback}"
    if curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 2 --retry-delay 2 --connect-timeout 15 --max-time 120 "$fallback" -o "$dest" && [ -s "$dest" ]; then
      return 0
    fi
    : > "$dest"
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
  ram_total="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {print $2}')"
  ram_avail="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {print $7}')"
  disk_total="$(LC_ALL=C df -Ph / 2>/dev/null | awk 'NR==2 {print $2}')"
  disk_avail="$(LC_ALL=C df -Ph / 2>/dev/null | awk 'NR==2 {print $4}')"
  iface="$(detect_default_iface)"
  qdisc="$(detect_root_qdisc "$iface")"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo ?)"
  ssh_ports="$(detect_ssh_ports)"
  if command -v ufw >/dev/null 2>&1; then
    [ "$(id -u)" -eq 0 ] && ufw_st="$(ufw_status_word)" || ufw_st="需 root"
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
  [ $# -eq 0 ] || die "未知参数: $1"
  local os_name kernel virt cpus ram_total ram_avail swap_line zram_line
  local root_fs root_info tmp_fs tmp_info iface qdisc cc def_qdisc
  local ssh_ports ssh_mode pw_auth ufw_st f2b_st docker_st tz ntp docker_reg mem_plan
  local is_root=0 ssh_cfg=""
  [ "$(id -u)" -eq 0 ] && is_root=1

  os_name="$(grep '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')"
  kernel="$(uname -r 2>/dev/null || echo unknown)"
  virt="$(detect_virt)"
  cpus="$(nproc 2>/dev/null || echo unknown)"
  ram_total="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {print $2}')"
  ram_avail="$(LC_ALL=C free -h 2>/dev/null | awk '/^Mem:/ {print $7}')"
  swap_line="$(swapon --show --noheadings 2>/dev/null | tr '\n' ';' | sed 's/;$//' || true)"
  [ -n "$swap_line" ] || swap_line="无"
  zram_line="$(zramctl --noheadings 2>/dev/null | tr '\n' ';' | sed 's/;$//' || true)"
  [ -n "$zram_line" ] || zram_line="未启用"

  root_fs="$(detect_root_fstype)"
  root_info="$(LC_ALL=C df -Ph / 2>/dev/null | awk 'NR==2 {print $2 " 总计 / " $4 " 可用 (" $5 ")"}')"
  tmp_fs="$(LC_ALL=C df -PT /tmp 2>/dev/null | awk 'NR==2 {print $2}')"
  tmp_info="$(LC_ALL=C df -Ph /tmp 2>/dev/null | awk 'NR==2 {print $2 " 总计 / " $4 " 可用"}')"

  iface="$(detect_default_iface)"
  qdisc="$(detect_root_qdisc "$iface")"
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  def_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"

  ssh_cfg="$(sshd_dump_config)"
  if [ "$is_root" -eq 0 ] && [ -z "$ssh_cfg" ] && ! systemctl is-active --quiet ssh.socket 2>/dev/null; then
    ssh_ports="需 root 查看"
  else
    ssh_ports="$(detect_ssh_ports)"
  fi
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    ssh_mode="ssh.socket (systemd 套接字激活)"
  elif systemctl is-active --quiet ssh.service 2>/dev/null || systemctl is-active --quiet sshd.service 2>/dev/null; then
    ssh_mode="ssh/sshd.service"
  else
    ssh_mode="未检测到活跃单元"
  fi
  if [ "$is_root" -eq 0 ] && [ -z "$ssh_cfg" ]; then
    pw_auth="需 root 查看"
  else
    ssh_password_auth_enabled && pw_auth="开启" || pw_auth="已关闭"
  fi

  if command -v ufw >/dev/null 2>&1; then
    if [ "$is_root" -eq 1 ]; then
      ufw_st="$(ufw_status_word)"
    else
      ufw_st="需 root 查看"
    fi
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

  tz="$(detect_timezone)"
  [ -n "$tz" ] || tz="unknown"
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
  if [ "$is_root" -eq 0 ]; then
    info "当前为非 root 运行，SSH 生效配置与 UFW 规则需 sudo foxvps detect 才能准确检测"
  fi
}

cmd_status() {
  [ $# -eq 0 ] || die "未知参数: $1"
  cmd_detect
  printf '\n%s=== Foxvps 托管文件与状态 ===%s\n' "$_c_bold" "$_c_reset"
  local f found=0
  for f in \
    "$SNAPSHOT" "$INIT_OWNED" "$BBR_OWNED" "$SWAP_OWNED" "$ZRAM_OWNED" "$UFW_OWNED" "$JOURNAL_OWNED" "$F2B_OWNED" "$APT_OWNED" \
    "$SYSCTL_BBR" "$SYSCTL_TCP" "$SYSCTL_MEM" \
    "$ZRAM_CONF" "$JOURNAL_CONF" \
    "$SSH_PORT_CONF" "$SSH_AUTH_CONF" "$SSH_SOCKET_DROPIN" "$SSH_SOCKET_DROPIN_LEGACY" "$F2B_CONF"; do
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
  local do_journal=0 do_f2b=0 do_bbr=0 mem_first=0 is_ctr=0 auto_warns=0
  ram_mb="$(detect_ram_mb)"
  disk_gb="$(detect_root_total_gb)"
  ssh_ports="$(detect_ssh_ports)"
  iface="$(detect_default_iface)"
  cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "")"
  cur_qdisc="$(detect_root_qdisc "$iface")"
  mem_plan="$(recommend_memory_plan)"
  is_container_virt && is_ctr=1

  [ "$disk_gb" -le 10 ] && do_journal=1
  ssh_password_auth_enabled && do_f2b=1
  local cur_def_qdisc="" can_check_qdisc=0 qdisc_skip_reason=""
  cur_def_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "")"
  if ! command -v ip >/dev/null 2>&1 || ! command -v tc >/dev/null 2>&1; then
    qdisc_skip_reason="缺少 ip/tc"
  elif [ -z "$iface" ]; then
    qdisc_skip_reason="未检测到默认路由网卡"
  else
    can_check_qdisc=1
  fi
  if [ "$is_ctr" -eq 0 ] && { [ "$cur_cc" != "bbr" ] || [ "$cur_def_qdisc" != "fq" ] || { [ "$can_check_qdisc" -eq 1 ] && ! iface_uses_fq "$iface" && ! iface_has_custom_shaper "$iface"; }; }; then
    do_bbr=1
  fi
  if [ "$ram_mb" -le 1200 ] && [ "$skip_upgrade" -eq 0 ]; then
    case "$mem_plan" in
      zram|swap:1G|swap:2G) mem_first=1 ;;
    esac
  fi

  printf '\n%s=== 自动检测完成，本次将执行以下操作 ===%s\n' "$_c_bold" "$_c_reset"
  if [ "$skip_upgrade" -eq 1 ]; then
    printf '  1. 基础环境: 刷新源 + 安装常用工具 (sudo/curl/wget/ca-certificates/ufw/nano/htop/tmux) + 上海时区 + 修复 hosts（跳过 upgrade）\n'
  else
    printf '  1. 基础环境: apt update/upgrade + 安装常用工具 + 上海时区 + 修复 hosts\n'
  fi
  if [ "$do_journal" -eq 1 ]; then
    printf '  2. 系统日志: 硬盘约 %sG（<=10G），限制 journald 上限为 200M/50M\n' "$disk_gb"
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
  if [ "$is_ctr" -eq 1 ]; then
    printf '  6. 网络加速: 容器虚拟化 (%s) 不支持修改内核 BBR，跳过\n' "$(detect_virt)"
  elif [ "$do_bbr" -eq 1 ]; then
    if [ "$can_check_qdisc" -eq 0 ]; then
      printf '  6. 网络加速: 启用原生 BBR + default_qdisc=fq（%s，仅写入 sysctl，现行网卡队列待重启生效）\n' "$qdisc_skip_reason"
    elif iface_has_custom_shaper "$iface"; then
      printf '  6. 网络加速: 启用原生 BBR + default_qdisc=fq（检测到 %s 已有自定义流控队列 %s，仅写入 sysctl 不替换现行队列）\n' "${iface:-主网卡}" "${cur_qdisc:-unknown}"
    else
      printf '  6. 网络加速: 启用原生 BBR + fq（并立即切换 %s 队列）\n' "${iface:-主网卡}"
    fi
  elif [ "$can_check_qdisc" -eq 0 ]; then
    printf '  6. 网络加速: 已启用 BBR + default_qdisc=fq（%s未检查现行网卡队列），跳过\n' "$qdisc_skip_reason"
  elif iface_has_custom_shaper "$iface"; then
    printf '  6. 网络加速: 已启用 BBR，检测到自定义流控队列 (%s)，跳过\n' "$cur_qdisc"
  else
    printf '  6. 网络加速: 已启用 BBR + fq，跳过\n'
  fi
  [ "$mem_first" -eq 1 ] && printf '  （低内存保护: 当前内存 %sMB，将先启用内存优化再执行 apt upgrade 以防 OOM）\n' "$ram_mb"
  printf '\n  （提示: 改 SSH 端口、配密钥、装 Docker 可按需从主菜单单独进入）\n\n'

  require_confirm "确认按上述方案自动执行（全程不再重复询问）？" y "$yes"

  take_snapshot
  trap 'cleanup_snapshot_if_idle' EXIT
  trap 'trap "" INT TERM; cleanup_snapshot_if_idle; exit 130' INT
  trap 'trap "" INT TERM; cleanup_snapshot_if_idle; exit 143' TERM

  _auto_run_mem() {
    local avail_now need_mb
    case "$mem_plan" in
      zram)
        if ! (cmd_zram); then
          avail_now="$(detect_root_avail_mb)"
          if [ "$avail_now" -lt 2048 ]; then
            apt-get clean 9>&- 2>/dev/null || true
            avail_now="$(detect_root_avail_mb)"
          fi
          if [ "$avail_now" -ge 2048 ]; then
            warn "ZRAM 启用失败，降级尝试创建 1G SWAP..."
            (cmd_swap --size 1G) || { warn "降级创建 1G SWAP 仍失败，继续执行其余项"; auto_warns=$(( auto_warns + 1 )); }
          else
            warn "ZRAM 启用失败且磁盘可用空间仅 ${avail_now}MB，跳过内存优化"
            auto_warns=$(( auto_warns + 1 ))
          fi
        fi
        ;;
      swap:1G|swap:2G)
        local sz_arg="${mem_plan#swap:}"
        need_mb=$(( ${sz_arg%G} * 1024 + 1024 ))
        avail_now="$(detect_root_avail_mb)"
        if [ "$avail_now" -lt "$need_mb" ]; then
          apt-get clean 9>&- 2>/dev/null || true
          avail_now="$(detect_root_avail_mb)"
        fi
        if [ "$avail_now" -ge "$need_mb" ]; then
          (cmd_swap --size "$sz_arg") || { warn "创建 ${sz_arg} SWAP 失败，继续执行其余项"; auto_warns=$(( auto_warns + 1 )); }
        else
          warn "当前可用磁盘 ${avail_now}MB 不足以安全创建 ${sz_arg} SWAP（需 >=${need_mb}MB），已跳过"
          auto_warns=$(( auto_warns + 1 ))
        fi
        ;;
    esac
  }

  if [ "$mem_first" -eq 1 ]; then
    apt_update_once
    _auto_run_mem
  fi

  if [ "$skip_upgrade" -eq 1 ]; then
    cmd_init --profile tools --skip-upgrade
  else
    cmd_init --profile tools
  fi
  [ "$do_journal" -eq 1 ] && { (cmd_journal --max 200M --file 50M) || { warn "日志上限配置失败，继续执行其余项"; auto_warns=$(( auto_warns + 1 )); }; }
  if [ "$is_ctr" -eq 1 ]; then
    (cmd_ufw --yes) || { warn "容器环境启用 UFW 失败（可能缺少 NET_ADMIN 权限），继续执行其余项"; auto_warns=$(( auto_warns + 1 )); }
  else
    (cmd_ufw --yes) || exit $?
  fi
  [ "$do_f2b" -eq 1 ] && { (cmd_fail2ban --port auto) || { warn "Fail2ban 未能即时就绪，请稍后运行 fail2ban-client status sshd 复核"; auto_warns=$(( auto_warns + 1 )); }; }

  if [ "$mem_first" -eq 0 ]; then
    _auto_run_mem
  fi
  unset -f _auto_run_mem

  if [ "$do_bbr" -eq 1 ]; then
    (cmd_bbr) || { warn "启用 BBR 失败，请检查内核支持"; auto_warns=$(( auto_warns + 1 )); }
  fi

  trap - EXIT INT TERM
  cleanup_snapshot_if_idle
  if [ "$auto_warns" -gt 0 ]; then
    printf '\n%s=== 一键初始化已完成（有 %s 项警告，请查看上方日志）===%s\n' "$_c_yellow" "$auto_warns" "$_c_reset"
  else
    printf '\n%s=== 一键初始化已完成 ===%s\n' "$_c_green" "$_c_reset"
  fi
  printf '  UFW: %s | SSH 端口: %s | Swap: %s | 网络: %s+%s\n' \
    "$(ufw_status_word)" \
    "$(detect_ssh_ports)" \
    "$(short_swap_status)" \
    "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo ?)" \
    "$(detect_root_qdisc "$iface")"
  info "如需撤销变动（还原配置与时区，并关闭由 Foxvps 开启的 UFW；默认保留 SSH 和 Swap），运行: foxvps rollback"
}

# ── 3. init（更新系统、基础包、时区、hosts）──────────────────────────────────
_set_timezone_fallback() (
  local tz="$1" lt_path="${2:-/etc/localtime}" tz_path="${3:-/etc/timezone}"
  local zi="/usr/share/zoneinfo/${tz}"
  local orig_kind="none" orig_link="" lt_bak="" tmp_restore="" lt_mutated=0
  _restore_lt() {
    [ "$lt_mutated" -eq 1 ] || return 0
    lt_mutated=0
    case "$orig_kind" in
      symlink)
        [ -n "$orig_link" ] && ln -sfn "$orig_link" "$lt_path" 2>/dev/null || true
        ;;
      file)
        if [ -n "$lt_bak" ] && [ -f "$lt_bak" ]; then
          if tmp_restore="$(mktemp "$(dirname "$lt_path")/.localtime.foxvps.XXXXXX" 2>/dev/null)" \
            && cp -p "$lt_bak" "$tmp_restore" 2>/dev/null \
            && mv -f "$tmp_restore" "$lt_path" 2>/dev/null; then
            tmp_restore=""
          else
            rm -f "${tmp_restore:-}" 2>/dev/null || true
            tmp_restore=""
            warn "还原 ${lt_path} 原始文件失败，保留当前有效时区符号链接（${lt_path} 与 ${tz_path} 可能不一致）"
          fi
        fi
        ;;
      none)
        rm -f "$lt_path" 2>/dev/null || true
        ;;
    esac
  }
  trap '_restore_lt; rm -f "${lt_bak:-}" "${tmp_restore:-}"' EXIT
  trap '_restore_lt; rm -f "${lt_bak:-}" "${tmp_restore:-}"; exit 130' INT
  trap '_restore_lt; rm -f "${lt_bak:-}" "${tmp_restore:-}"; exit 143' TERM
  _is_valid_timezone "$tz" || return 1
  if [ -L "$lt_path" ]; then
    orig_kind="symlink"
    orig_link="$(readlink "$lt_path" 2>/dev/null)" || return 1
  elif [ -f "$lt_path" ]; then
    orig_kind="file"
    lt_bak="$(mktemp "${TMPDIR:-/tmp}/foxvps-lt.XXXXXX" 2>/dev/null)" || return 1
    cp -p "$lt_path" "$lt_bak" 2>/dev/null || return 1
  fi
  ln -sfn "$zi" "$lt_path" 2>/dev/null || return 1
  lt_mutated=1
  if [ ! -f "$tz_path" ] || printf '%s\n' "$tz" | write_file_atomic "$tz_path" 644 2>/dev/null; then
    lt_mutated=0
    return 0
  fi
  _restore_lt
  return 1
)

_sync_legacy_etc_timezone() {
  local tz="$1" tz_path="${2:-/etc/timezone}"
  [ -f "$tz_path" ] || return 0
  if [ "$(tr -d '[:space:]' < "$tz_path" 2>/dev/null || true)" != "$tz" ]; then
    printf '%s\n' "$tz" | write_file_atomic "$tz_path" 644 2>/dev/null || return 1
  fi
  return 0
}

cmd_init() {
  need_root; need_apt; take_lock
  local profile="minimal" tz="Asia/Shanghai" skip_upgrade=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --profile) [ $# -ge 2 ] || die "$1 需要参数值"; profile="$2"; shift 2 ;;
      --tz) [ $# -ge 2 ] || die "$1 需要参数值"; tz="$2"; shift 2 ;;
      --skip-upgrade) skip_upgrade=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  case "$profile" in
    minimal|tools) ;;
    *) die "--profile 仅支持 minimal 或 tools" ;;
  esac
  [[ "$tz" =~ ^[A-Za-z0-9_][A-Za-z0-9._+-]*(/[A-Za-z0-9_][A-Za-z0-9._+-]*)*$ ]] && [[ "$tz" != *..* ]] || die "时区格式无效: ${tz}"

  apt_update_once
  if [ "$skip_upgrade" -eq 0 ]; then
    info "升级现有软件包（apt-get upgrade）..."
    LC_ALL=C DEBIAN_FRONTEND=noninteractive UCF_FORCE_CONFFOLD=1 NEEDRESTART_MODE=a \
      apt-get -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
      upgrade -y 9>&- || die "apt-get upgrade 失败"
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

  take_snapshot
  info "设置时区为 ${tz}..."
  local tz_set_ok=0
  if command -v timedatectl >/dev/null 2>&1 && timedatectl set-timezone -- "$tz" 2>/dev/null; then
    tz_set_ok=1
    _sync_legacy_etc_timezone "$tz" || warn "已通过 timedatectl 设置时区为 ${tz}，但同步 /etc/timezone 失败"
  elif _set_timezone_fallback "$tz"; then
    tz_set_ok=1
  fi
  if [ "$tz_set_ok" -eq 1 ]; then
    mkdir -p "$STATE_DIR" && : > "$INIT_OWNED" || die "写入归属标记 ${INIT_OWNED} 失败（时区已变更，保留基线快照）"
  else
    warn "设置时区失败: ${tz}"
  fi

  local hn
  hn="$(hostname 2>/dev/null || true)"
  if [ -n "$hn" ]; then
    if [[ ! "$hn" =~ ^[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9_-]*[A-Za-z0-9])?)*$ ]] || [ "${#hn}" -gt 253 ]; then
      warn "检测到异常主机名 (${hn})，已跳过写入 /etc/hosts"
    elif ! HN="$hn" awk '{sub(/\r$/, ""); sub(/#.*$/, ""); for(i=2;i<=NF;i++) if($i==ENVIRON["HN"]){found=1}} END{exit !found}' /etc/hosts 2>/dev/null; then
      if append_line_safe /etc/hosts "127.0.0.1 ${hn} # foxvps" 2>/dev/null; then
        ok "已在 /etc/hosts 补齐主机名 ${hn}"
      else
        warn "写入 /etc/hosts 失败（可能是只读或受限挂载），已跳过主机名补齐"
      fi
    fi
  fi
  [ ! -f "$INIT_OWNED" ] && cleanup_snapshot_if_idle

  ok "基础环境初始化完成"
}

# ── 4. journal（可选：限制系统日志大小）──────────────────────────────────────
cmd_journal() {
  need_root; take_lock
  local max_use="200M" max_file="50M" off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --max) [ $# -ge 2 ] || die "$1 需要参数值"; max_use="$2"; shift 2 ;;
      --file) [ $# -ge 2 ] || die "$1 需要参数值"; max_file="$2"; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    if [ -f "$JOURNAL_BACKUP" ] || [ -L "$JOURNAL_BACKUP" ]; then
      restore_file_atomic "$JOURNAL_BACKUP" "$JOURNAL_CONF" && rm -f "$JOURNAL_OWNED" && rm -f "$JOURNAL_BACKUP" \
        || die "恢复原 ${JOURNAL_CONF} 或清理备份标记失败（保留原备份）"
      cleanup_snapshot_if_idle
      systemctl restart systemd-journald 9>&- || die "已恢复原 ${JOURNAL_CONF}，但重启 systemd-journald 失败，请手动检查"
      ok "已恢复原 ${JOURNAL_CONF} 并重启 systemd-journald"
    elif [ -f "$JOURNAL_OWNED" ]; then
      if rm -f "$JOURNAL_CONF"; then
        rm -f "$JOURNAL_OWNED" || die "已移除 ${JOURNAL_CONF}，但清理归属标记 ${JOURNAL_OWNED} 失败"
        cleanup_snapshot_if_idle
        systemctl restart systemd-journald 9>&- || die "已移除 ${JOURNAL_CONF}，但重启 systemd-journald 失败，请手动检查"
        ok "已移除 ${JOURNAL_CONF} 并重启 systemd-journald"
      else
        die "移除 ${JOURNAL_CONF} 失败（保留归属标记 ${JOURNAL_OWNED}）"
      fi
    else
      info "未检测到 Foxvps 创建的日志上限配置，跳过"
      cleanup_snapshot_if_idle
    fi
    return 0
  fi

  [[ "$max_use" =~ ^[1-9][0-9]*[KMG]$ ]] || die "--max 格式示例: 200M 或 500M（必须大于 0）"
  [[ "$max_file" =~ ^[1-9][0-9]*[KMG]$ ]] || die "--file 格式示例: 50M（必须大于 0）"
  take_snapshot

  local created_journal_bak=0 was_journal_owned=0 journal_mutated=0 journal_committed=0
  [ -f "$JOURNAL_OWNED" ] && was_journal_owned=1
  _rollback_journal_attempt() {
    [ "${journal_committed:-0}" -eq 1 ] && return 0
    local rb_ok=1
    if [ "${journal_mutated:-0}" -eq 1 ]; then
      if [ "${created_journal_bak:-0}" -eq 1 ] && { [ -f "$JOURNAL_BACKUP" ] || [ -L "$JOURNAL_BACKUP" ]; }; then
        if ! (restore_file_atomic "$JOURNAL_BACKUP" "$JOURNAL_CONF" && rm -f "$JOURNAL_BACKUP"); then
          warn "回滚还原 ${JOURNAL_CONF} 失败（保留原备份 ${JOURNAL_BACKUP}）"
          rb_ok=0
        fi
      elif [ "${was_journal_owned:-0}" -eq 0 ]; then
        if ! rm -f "$JOURNAL_CONF"; then
          warn "回滚移除 ${JOURNAL_CONF} 失败"
          rb_ok=0
        fi
      fi
    elif [ "${created_journal_bak:-0}" -eq 1 ]; then
      if ! rm -f "$JOURNAL_BACKUP"; then
        warn "清理临时备份 ${JOURNAL_BACKUP} 失败"
        rb_ok=0
      fi
    fi
    [ "$rb_ok" -eq 1 ] && cleanup_snapshot_if_idle
  }
  trap 'trap "" INT TERM; _rollback_journal_attempt; unset -f _rollback_journal_attempt' EXIT
  trap 'trap "" INT TERM; trap - EXIT; _rollback_journal_attempt; unset -f _rollback_journal_attempt; exit 130' INT
  trap 'trap "" INT TERM; trap - EXIT; _rollback_journal_attempt; unset -f _rollback_journal_attempt; exit 143' TERM

  if { [ -f "$JOURNAL_CONF" ] || [ -L "$JOURNAL_CONF" ]; } && [ ! -f "$JOURNAL_BACKUP" ] && [ ! -L "$JOURNAL_BACKUP" ] && [ ! -f "$JOURNAL_OWNED" ]; then
    if ! backup_file_atomic "$JOURNAL_CONF" "$JOURNAL_BACKUP"; then
      trap "" INT TERM; _rollback_journal_attempt; trap - EXIT INT TERM; unset -f _rollback_journal_attempt
      die "备份原 ${JOURNAL_CONF} 失败，已中止修改"
    fi
    created_journal_bak=1
  fi
  if ! mkdir -p "$(dirname "$JOURNAL_CONF")" "$STATE_DIR"; then
    trap "" INT TERM; _rollback_journal_attempt; trap - EXIT INT TERM; unset -f _rollback_journal_attempt
    die "创建日志配置或状态目录失败"
  fi
  journal_mutated=1
  if ! write_file_atomic "$JOURNAL_CONF" 644 << EOF
[Journal]
SystemMaxUse=${max_use}
SystemMaxFileSize=${max_file}
EOF
  then
    trap "" INT TERM; _rollback_journal_attempt; trap - EXIT INT TERM; unset -f _rollback_journal_attempt
    die "写入 ${JOURNAL_CONF} 失败"
  fi
  if ! { mkdir -p "$STATE_DIR" && : > "$JOURNAL_OWNED"; }; then
    trap "" INT TERM; _rollback_journal_attempt; trap - EXIT INT TERM; unset -f _rollback_journal_attempt
    die "写入归属标记 ${JOURNAL_OWNED} 失败，已回滚日志配置"
  fi
  trap "" INT TERM
  journal_committed=1
  trap - EXIT INT TERM
  unset -f _rollback_journal_attempt
  journalctl --vacuum-size="$max_use" >/dev/null 2>&1 || true
  systemctl restart systemd-journald 9>&- || die "重启 systemd-journald 失败"
  ok "已限制系统日志: 总计 ${max_use} / 单文件 ${max_file}"
  journalctl --disk-usage 2>/dev/null || true
}

# ── 5. ufw ──────────────────────────────────────────────────────────────────
_ufw_default_ipv6_is_no() {
  [ -r "$UFW_DEFAULT_CONF" ] || return 1
  LC_ALL=C awk '
    BEGIN { found = 0; val = "" }
    {
      line = $0
      sub(/\r$/, "", line)
      if (line ~ /^[[:space:]]*#/) next
      if (line ~ /^[[:space:]]*IPV6[[:space:]]*=/) {
        sub(/^[[:space:]]*IPV6[[:space:]]*=[[:space:]]*/, "", line)
        if (line ~ /^"[^"]*"([[:space:]]*(#.*)?)?$/) {
          sub(/^"/, "", line)
          sub(/"([[:space:]]*(#.*)?)?$/, "", line)
        } else if (line ~ /^'\''[^'\'']*'\''([[:space:]]*(#.*)?)?$/) {
          sub(/^'\''/, "", line)
          sub(/'\''([[:space:]]*(#.*)?)?$/, "", line)
        } else {
          sub(/[[:space:]]*#.*$/, "", line)
          sub(/[[:space:]]+$/, "", line)
        }
        val = tolower(line)
        found = 1
      }
    }
    END { exit !(found && val == "no") }
  ' "$UFW_DEFAULT_CONF" 2>/dev/null
}

ufw_ipv6_enabled() {
  [ -d /proc/sys/net/ipv6 ] && ! _ufw_default_ipv6_is_no
}

ufw_src_matches_ip() {
  local cip rsrc="$2" mode="${3:-deny}" rsrc_l rc=0
  local ip_base="" ip_zone="" pat_base="" pat_zone="" addr_part="" pfx=""
  cip="$(normalize_client_ip "$1")"
  rsrc_l="$(ascii_lower "$rsrc")"
  case "$rsrc_l" in
    ""|any|anywhere) return 0 ;;
    0.0.0.0/0)
      if [ -z "$cip" ]; then
        [ "$mode" = "deny" ] && return 0 || return 1
      fi
      [[ "$cip" != *:* ]]
      return $?
      ;;
    ::/0)
      if [ -z "$cip" ]; then
        [ "$mode" = "deny" ] && return 0 || return 1
      fi
      [[ "$cip" == *:* ]]
      return $?
      ;;
  esac
  [ -n "$cip" ] || return 1
  if [[ "$cip" == *%* ]]; then
    ip_base="${cip%%\%*}"
    ip_zone="${cip#*\%}"
  else
    ip_base="$cip"
  fi
  pat_base="$rsrc"
  if [[ "$pat_base" == */* ]]; then
    pfx="${pat_base#*/}"
    addr_part="${pat_base%%/*}"
    if [[ "$addr_part" == *%* ]]; then
      pat_zone="${addr_part#*\%}"
      pat_base="${addr_part%%\%*}/${pfx}"
    fi
  elif [[ "$pat_base" == *%* ]]; then
    pat_zone="${pat_base#*\%}"
    pat_base="${pat_base%%\%*}"
  fi
  if [ -n "$pat_zone" ]; then
    if [ -n "$ip_zone" ]; then
      [ "$ip_zone" = "$pat_zone" ] || return 1
    elif [ "$mode" = "allow" ]; then
      return 1
    fi
  fi
  [ "$ip_base" = "$pat_base" ] && return 0
  if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import ipaddress, sys
try:
    raw_addr = ipaddress.ip_address(sys.argv[1])
    addr = getattr(raw_addr, "ipv4_mapped", None) or raw_addr
    net = ipaddress.ip_network(sys.argv[2], strict=False)
except (ValueError, TypeError):
    sys.exit(2)
# Linux iptables/ip6tables never match IPv4 packets against IPv6 CIDRs (including ::/1..::/96 and ::ffff:...)
hit = (addr.version == net.version and addr in net)
sys.exit(0 if hit else 1)
' "$ip_base" "$pat_base" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) return 0 ;;
      1) return 1 ;;
      *) [ "$mode" = "allow" ] && return 1 || return 0 ;;
    esac
  fi
  if { [[ "$ip_base" == *:* ]] && [[ "$pat_base" != *:* ]]; } || { [[ "$ip_base" != *:* ]] && [[ "$pat_base" == *:* ]]; }; then
    return 1
  fi
  if [ "$mode" = "allow" ]; then
    return 1
  fi
  [[ "$pat_base" == */* ]] || [[ "$pat_base" == *:* ]]
}

_ufw_app_covers_port() {
  local app_name="$1" port="$2" fail_mode="${3:-assume_yes}" fail_rc=0 info_out=""
  case "$fail_mode" in
    assume_no) fail_rc=1 ;;
    tristate)  fail_rc=2 ;;
    *)         fail_rc=0 ;;
  esac
  [ -n "$app_name" ] || return "$fail_rc"
  command -v ufw >/dev/null 2>&1 || return "$fail_rc"
  info_out="$(LC_ALL=C ufw app info "$app_name" 2>/dev/null)" || return "$fail_rc"
  [ -n "$info_out" ] || return "$fail_rc"
  LC_ALL=C awk -v tp="$port" -v fail_rc="$fail_rc" '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function parse_spec(s,    n, segs, i, seg, m, parts, j, tok, rng) {
      gsub(/\|/, " ", s)
      n = split(s, segs, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        seg = trim(segs[i])
        if (seg == "") continue
        port_cnt++
        if (seg ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) continue
        sub(/\/tcp$/, "", seg)
        m = split(seg, parts, ",")
        for (j = 1; j <= m; j++) {
          tok = trim(parts[j])
          if (tok == "") continue
          if (tok ~ /^[0-9]+$/) {
            if ((tok + 0) == (tp + 0)) hit = 1
          } else if (tok ~ /^[0-9]+:[0-9]+$/) {
            split(tok, rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) hit = 1
          } else {
            unk = 1
          }
        }
      }
    }
    BEGIN { in_ports = 0; port_cnt = 0; hit = 0; unk = 0 }
    {
      raw = $0
      l = tolower(trim(raw))
      if (l ~ /^ports?:[[:space:]]*/) {
        in_ports = 1
        sub(/^ports?:[[:space:]]*/, "", l)
        if (l != "") parse_spec(l)
        next
      }
      if (in_ports) {
        if (l == "") next
        if (raw ~ /^[[:space:]]+/) {
          parse_spec(l)
          next
        }
        in_ports = 0
      }
    }
    END {
      if (hit) exit 0
      if (port_cnt == 0 || unk) exit fail_rc
      exit 1
    }
  ' <<< "$info_out"
}

_ufw_find_on_apps() {
  local raw="$1" family="${2:-}" cand found="" r4 r6 rule_apps=$'\n' rule_ifaces=$'\n' tuple_info="" tkind tval prefix iface
  local rules_complete=0 use_rule_files=1 ufw_bin=""
  local -a rule_files=()
  command -v ufw >/dev/null 2>&1 || return 0
  [[ "$raw" =~ [[:space:]]on[[:space:]] ]] || return 0
  r4="${UFW_USER_RULES:-/etc/ufw/user.rules}"
  r6="${UFW_USER6_RULES:-/etc/ufw/user6.rules}"
  if [ -z "${UFW_USER_RULES+x}" ] && [ -z "${UFW_USER6_RULES+x}" ]; then
    ufw_bin="$(command -v ufw 2>/dev/null || true)"
    case "$ufw_bin" in
      /usr/sbin/ufw|/sbin/ufw|/usr/bin/ufw|/bin/ufw) ;;
      *) use_rule_files=0 ;;
    esac
  fi
  if [ "$use_rule_files" -eq 1 ]; then
    if [ "$family" = "v4" ]; then
      if [ -r "$r4" ]; then
        rule_files=("$r4")
        rules_complete=1
      fi
    elif [ "$family" = "v6" ]; then
      if [ -r "$r6" ]; then
        rule_files=("$r6")
        rules_complete=1
      fi
    else
      [ -r "$r4" ] && rule_files+=("$r4")
      [ -r "$r6" ] && rule_files+=("$r6")
      [ -r "$r4" ] && [ -r "$r6" ] && rules_complete=1
    fi
  fi
  if [ "${#rule_files[@]}" -gt 0 ]; then
    tuple_info="$(LC_ALL=C awk '
      {
        line = $0
        sub(/[[:space:]]+comment=.*$/, "", line)
        if (!match(line, /^### tuple ###[[:space:]]*/)) next
        tupl = substr(line, RLENGTH + 1)
        sub(/[[:space:]]+$/, "", tupl)
        n = split(tupl, f, /[[:space:]]+/)
        if (n < 6 || n > 9) next
        if (n >= 8) {
          for (j = 7; j <= 8; j++) {
            app = f[j]
            if (app == "" || app == "-") continue
            gsub(/%20/, " ", app)
            if (app ~ /[[:space:]]+on[[:space:]]+[^[:space:]]+$/ && !seen_a[app]++) print "APP\037" app
          }
        }
        if (n == 7 || n == 9) {
          ifstr = f[n]
          m = split(ifstr, iparts, "!")
          for (j = 1; j <= m; j++) {
            p = iparts[j]
            if (p ~ /^(in|out|fwd)_[^[:space:]]+$/) {
              sub(/^(in|out|fwd)_/, "", p)
              if (p != "" && !seen_i[p]++) print "IF\037" p
            }
          }
        }
      }
    ' "${rule_files[@]}" 2>/dev/null || true)"
    while IFS=$'\037' read -r tkind tval; do
      [ -n "$tval" ] || continue
      if [ "$tkind" = "APP" ]; then
        rule_apps+="${tval}"$'\n'
      elif [ "$tkind" = "IF" ]; then
        rule_ifaces+="${tval}"$'\n'
      fi
    done <<< "$tuple_info"
  fi
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    if [[ "$rule_apps" == *$'\n'"${cand}"$'\n'* ]]; then
      found+="${cand}"$'\n'
    elif [ "$rules_complete" -eq 1 ] && [[ "$cand" =~ ^(.+)[[:space:]]+on[[:space:]]+([^[:space:]]+)$ ]] && [[ "$rule_ifaces" == *$'\n'"${BASH_REMATCH[2]}"$'\n'* ]]; then
      continue
    elif LC_ALL=C ufw app info "$cand" >/dev/null 2>&1; then
      found+="${cand}"$'\n'
    elif [[ "$cand" =~ ^(.+)[[:space:]]+on[[:space:]]+([^[:space:]]+)$ ]]; then
      prefix="${BASH_REMATCH[1]}"
      prefix="${prefix%"${prefix##*[![:space:]]}"}"
      iface="${BASH_REMATCH[2]}"
      if { [ "$rules_complete" -eq 0 ] || [[ "$rule_ifaces" != *$'\n'"${iface}"$'\n'* ]]; } \
        && [ ! -e "/sys/class/net/${iface}" ] \
        && [ -n "$prefix" ] && LC_ALL=C ufw app info "$prefix" >/dev/null 2>&1; then
        found+="${cand}"$'\n'
      fi
    fi
  done < <(printf '%s\n' "$raw" | LC_ALL=C awk '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function emit_cands(col,    rest) {
      if (col !~ /[[:space:]]+on[[:space:]]+[^[:space:]]+$/) return
      if (!seen[col]++) print col
      if (match(col, /[[:space:]]+/)) {
        rest = trim(substr(col, RSTART + RLENGTH))
        if (rest ~ /[[:space:]]+on[[:space:]]+[^[:space:]]+$/ && !seen[rest]++) print rest
      }
    }
    function split_status_rule(line, res, has_dir_col,    rest, off, best_s, best_l, best_hd, pat, p_idx, m_s, m_l, gap, from_raw, hp, cf, chd, seg, cw) {
      for (p_idx = 1; p_idx <= 3; p_idx++) {
        if (p_idx == 1) pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
        else if (p_idx == 2) pat = "[[:space:]][[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
        else pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]]+"
        rest = line; off = 0; best_s = 0; best_l = 0; best_hd = 0
        while (match(rest, pat)) {
          m_s = off + RSTART; m_l = RLENGTH
          if (substr(line, 1, m_s - 1) ~ /[[:space:]]#/) break
          gap = ""
          if (best_s > 0 && m_s > best_s + best_l) {
            gap = substr(line, best_s + best_l, m_s - (best_s + best_l))
            if (index(gap, "#") > 0) break
            if (p_idx <= 2 && trim(gap) != "") break
          }
          seg = substr(line, m_s, m_l)
          sub(/^[[:space:]]+/, "", seg)
          cw = length(seg)
          if (p_idx == 1 && cw < 12) {
            off = m_s + m_l - 2
            rest = substr(line, off + 1)
            continue
          }
          cf = substr(line, m_s + m_l)
          hp = index(cf, "#")
          if (hp > 0) cf = substr(cf, 1, hp - 1)
          gsub(/\((log|log-all)\)/, "", cf)
          cf = trim(cf)
          chd = (seg ~ /[[:space:]]+(IN|OUT|FWD)[[:space:]]+$/) ? 1 : 0
          if (cf != "" && !(best_s > 0 && best_hd == 1 && chd == 0 && (has_dir_col == 1 || trim(gap) != ""))) {
            best_s = m_s; best_l = m_l; best_hd = chd
          }
          off = (p_idx == 2) ? (m_s + m_l - 3) : (m_s + m_l - 2)
          rest = substr(line, off + 1)
        }
        if (best_s > 0) break
      }
      if (best_s == 0) return 0
      res["to"] = substr(line, 1, best_s - 1)
      res["act"] = trim(substr(line, best_s, best_l))
      from_raw = substr(line, best_s + best_l)
      res["comment"] = ""
      hp = index(from_raw, "#")
      if (hp > 0) {
        res["comment"] = trim(tolower(substr(from_raw, hp + 1)))
        from_raw = substr(from_raw, 1, hp - 1)
      }
      res["from"] = from_raw
      return 1
    }
    {
      is_num = ($0 ~ /^\[[[:space:]]*[0-9]+\]/) ? 1 : 0
      s = $0
      sub(/^\[[[:space:]]*[0-9]+\]/, "", s)
      s = trim(s)
      if (!split_status_rule(s, sr, is_num)) next
      tp = sr["to"]
      gsub(/\(v6\)/, "", tp)
      tp = trim(tp)
      emit_cands(tp)
      fp = sr["from"]
      gsub(/\(v6\)/, "", fp)
      gsub(/\((log|log-all)\)/, "", fp)
      fp = trim(fp)
      emit_cands(fp)
    }
  ')
  printf '%s' "$found"
}

_ufw_can_use_user_rules() {
  local family="${1:-v4}" r4="${UFW_USER_RULES:-/etc/ufw/user.rules}" r6="${UFW_USER6_RULES:-/etc/ufw/user6.rules}" ufw_bin=""
  if [ -n "${UFW_USER_RULES+x}" ] || [ -n "${UFW_USER6_RULES+x}" ]; then
    [ -r "$r4" ] || return 1
    [ "$family" = "v6" ] && [ ! -r "$r6" ] && return 1
    return 0
  fi
  ufw_bin="$(command -v ufw 2>/dev/null || true)"
  case "$ufw_bin" in
    /usr/sbin/ufw|/sbin/ufw|/usr/bin/ufw|/bin/ufw) ;;
    *) return 1 ;;
  esac
  [ -r "$r4" ] || return 1
  [ "$family" = "v6" ] && [ ! -r "$r6" ] && return 1
  return 0
}

_ufw_emit_tuple_events() {
  local mode="$1" port="$2" family="${3:-v4}" exact_tcp="${4:-0}"
  local r4="${UFW_USER_RULES:-/etc/ufw/user.rules}" r6="${UFW_USER6_RULES:-/etc/ufw/user6.rules}" dual_mode=0
  local -a files=()
  if [ "$mode" = "blocking" ] && [ "$family" = "v6" ]; then
    if [ -s "$r4" ]; then
      files=("$r4" "$r6")
      dual_mode=1
    else
      files=("$r6")
      dual_mode=0
    fi
  elif [ "$family" = "v6" ]; then
    files=("$r6")
  else
    files=("$r4")
  fi
  LC_ALL=C R4F="$r4" R6F="$r6" awk -v mode="$mode" -v p="$port" -v fam="$family" -v exact="$exact_tcp" -v dual="$dual_mode" '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function hex_to_ascii(h,    tbl, out, hl, k, hi, lo, v) {
      tbl = "0123456789abcdef"
      h = tolower(trim(h))
      hl = length(h)
      if (hl % 2 != 0) return ""
      out = ""
      for (k = 1; k + 1 <= hl; k += 2) {
        hi = index(tbl, substr(h, k, 1)) - 1
        lo = index(tbl, substr(h, k + 1, 1)) - 1
        if (hi < 0 || lo < 0) return ""
        v = hi * 16 + lo
        if (v >= 32 && v <= 126) out = out sprintf("%c", v)
        else if (v == 9) out = out " "
      }
      return out
    }
    function tuple_port_matches(spec, tp,    sp, ns, segs, i, seg, np, parts, k, pt, rng) {
      sp = tolower(trim(spec))
      if (sp == "" || sp == "any" || sp == "anywhere") return 1
      ns = split(sp, segs, "|")
      for (i = 1; i <= ns; i++) {
        seg = trim(segs[i])
        if (seg == "") continue
        if (seg ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) continue
        sub(/\/tcp$/, "", seg)
        if (seg == "" || seg == "any" || seg == "anywhere") return 1
        np = split(seg, parts, ",")
        for (k = 1; k <= np; k++) {
          pt = trim(parts[k])
          if (pt ~ /^[0-9]+$/ && (pt + 0) == (tp + 0)) return 1
          if (pt ~ /^[0-9]+:[0-9]+$/) {
            split(pt, rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
          }
        }
      }
      return 0
    }
    function is_single_host_src(s) {
      if (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/32)?$/) return 1
      if (s ~ /:/ && s != "::/0" && (s !~ /\// || s ~ /\/128$/)) return 1
      return 0
    }
    BEGIN { v4_dedup = 0; dedup_count = 0; raw_idx = 0; ev_n = 0 }
    {
      in_v6_file = (dual && ((ENVIRON["R4F"] != ENVIRON["R6F"] && FILENAME == ENVIRON["R6F"]) || NR != FNR)) ? 1 : 0
      raw = $0
      comment_txt = ""
      cp = index(raw, " comment=")
      if (cp > 0) {
        comment_txt = trim(tolower(hex_to_ascii(substr(raw, cp + 9))))
        raw = substr(raw, 1, cp - 1)
      }
      if (!match(raw, /^### tuple ###[[:space:]]*/)) next
      tupl = trim(substr(raw, RLENGTH + 1))
      n = split(tupl, f, /[[:space:]]+/)
      if (n < 6 || n > 9) next
      act_raw = tolower(f[1])
      proto = tolower(f[2])
      dport = f[3]
      dst = f[4]
      sport = f[5]
      src = f[6]
      dapp = "-"; sapp = "-"; ifstr = "in"
      if (n == 7) {
        ifstr = f[7]
      } else if (n == 8) {
        dapp = f[7]; sapp = f[8]
      } else if (n == 9) {
        dapp = f[7]; sapp = f[8]; ifstr = f[9]
      }
      # UFW 0.36.x UFWRule.get_app_tuple() omits action/proto/logtype; keep exact parity for frontend.py insert bounds/v6 offsets
      ak = (dapp != "-" ? dapp : tolower(dport)) " " tolower(dst) " " (sapp != "-" ? sapp : tolower(sport)) " " tolower(src) " " ifstr
      if (dual && !in_v6_file) {
        if (dapp != "-" || sapp != "-") {
          if (!(ak in seen_ak4)) { v4_dedup++; seen_ak4[ak] = v4_dedup }
        } else {
          v4_dedup++
        }
        next
      }
      raw_idx++
      if (dapp != "-" || sapp != "-") {
        if (ak in seen_ak) {
          r_dedup = seen_ak[ak]
          r_ins_raw = first_raw[ak]
        } else {
          dedup_count++
          seen_ak[ak] = dedup_count
          first_raw[ak] = raw_idx
          r_dedup = dedup_count
          r_ins_raw = raw_idx
        }
      } else {
        dedup_count++
        r_dedup = dedup_count
        r_ins_raw = raw_idx
      }
      rnum = v4_dedup + r_dedup
      if (index(act_raw, ":") > 0) next
      if (tolower(ifstr) ~ /^(out|fwd)($|_)/ || index(ifstr, "!") > 0) next
      act = act_raw
      sub(/_log(-all)?$/, "", act)
      if (proto != "any" && proto != "tcp") next
      has_iface = (ifstr ~ /^in_[^[:space:]]+$/) ? 1 : 0
      riface = has_iface ? substr(ifstr, 4) : ""
      src_l = tolower(src)
      dst_l = tolower(dst)
      src_is_any = (src_l == "" || src_l == "any" || src_l == "anywhere" || src_l == "0.0.0.0/0" || src_l == "::/0") ? 1 : 0
      dst_is_any = (dst_l == "" || dst_l == "any" || dst_l == "anywhere" || dst_l == "0.0.0.0/0" || dst_l == "::/0") ? 1 : 0
      rsrc = src_is_any ? "any" : src
      rdst = dst_is_any ? "" : dst
      rhas_sp = ((sport != "" && tolower(sport) != "any") || (sapp != "" && sapp != "-")) ? "1" : "0"
      has_explicit_port = ((dport != "" && tolower(dport) != "any" && tolower(dport) != "anywhere") || (dapp != "" && dapp != "-")) ? 1 : 0
      is_unrestricted = (!has_iface && dst_is_any && src_is_any && rhas_sp == "0") ? 1 : 0
      is_blanket_lo = (has_iface && riface == "lo" && !has_explicit_port && dst_is_any && src_is_any && rhas_sp == "0") ? 1 : 0
      matched = tuple_port_matches(dport, p)
      is_f2b = (comment_txt ~ /^by[[:space:]]+fail2ban([[:space:]]|$)/ && is_single_host_src(src_l)) ? 1 : 0
      if (mode == "anywhere") {
        if (!is_unrestricted) next
        if (exact == 1) {
          if (act == "allow" && proto == "tcp" && dport == (p "") && dapp == "-") print "MATCH"
        } else {
          if ((act == "allow" || act == "limit") && matched) print "MATCH"
        }
        next
      }
      if (!matched) next
      if (mode == "scoped") {
        if (act == "deny" || act == "reject") {
          if (is_unrestricted) print "BROAD_DENY\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
          else print "NARROW_DENY\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
        } else if (act == "allow" || act == "limit") {
          if (is_unrestricted) print "UNRESTRICTED_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
          else if (has_explicit_port) print "SCOPED_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
          else print "BLANKET_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
        }
      } else if (mode == "blocking") {
        if (act == "allow") {
          if (is_unrestricted) ev_lines[++ev_n] = rnum "\037ALLOW\037any\037" raw_idx "\037" r_ins_raw
          else if (is_blanket_lo) ev_lines[++ev_n] = rnum "\037ALLOW_BLANKET_LO\037" rsrc "\037" raw_idx "\037" r_ins_raw
          else ev_lines[++ev_n] = rnum "\037ALLOW_SCOPED\037" rsrc "\037" raw_idx "\037" r_ins_raw
        } else if (act == "limit") {
          if (is_unrestricted) ev_lines[++ev_n] = rnum "\037LIMIT_ANY\037any\037" raw_idx "\037" r_ins_raw
          else ev_lines[++ev_n] = rnum "\037LIMIT_RESTRICTED\037" rsrc "\037" raw_idx "\037" r_ins_raw
        } else if (act == "deny" || act == "reject") {
          if (has_iface || !dst_is_any) dkind = "DENY_TARGET_SCOPED"
          else if (rhas_sp == "1") dkind = "DENY_SCOPED"
          else if (is_f2b) dkind = "F2B"
          else dkind = "DENY"
          ev_lines[++ev_n] = rnum "\037" dkind "\037" rsrc "\037" raw_idx "\037" r_ins_raw
        }
      }
    }
    END {
      if (mode == "blocking") {
        print "META\037" v4_dedup "\037" dedup_count
        for (i = 1; i <= ev_n; i++) print ev_lines[i]
      }
    }
  ' "${files[@]}" 2>/dev/null || true
}

ufw_has_scoped_allow() {
  local port="$1" family="${2:-v4}" events="" ev_kind ev_src ev_iface ev_dst ev_has_sp ev_app
  local cip="" cip_same_fam=0 local_ip="" route_dev="" _lip=""
  cip="$(normalize_client_ip "$(detect_ssh_client_ip)")"
  if [ -n "$cip" ]; then
    if [ "$family" = "v4" ] && [[ "$cip" != *:* ]]; then cip_same_fam=1; fi
    if [ "$family" = "v6" ] && [[ "$cip" == *:* ]]; then cip_same_fam=1; fi
  fi
  if [ -n "${SSH_CONNECTION:-}" ]; then
    _lip="$(awk '{print $3}' <<< "$SSH_CONNECTION" 2>/dev/null || true)"
    _lip="$(normalize_client_ip "$_lip")"
    is_valid_ip "$_lip" && local_ip="$_lip"
  fi
  if [ "$cip_same_fam" -eq 1 ] && command -v ip >/dev/null 2>&1; then
    if [[ "$cip" == *%* ]]; then
      local _cip_addr="${cip%%\%*}" _cip_zone="${cip#*\%}"
      route_dev="$(LC_ALL=C ip -6 -o route get "$_cip_addr" oif "$_cip_zone" 2>/dev/null | awk '{for (i=1; i<NF; i++) if ($i=="dev") {print $(i+1); exit}}' || true)"
      [ -n "$route_dev" ] || route_dev="$_cip_zone"
    else
      route_dev="$(LC_ALL=C ip -o route get "$cip" 2>/dev/null | awk '{for (i=1; i<NF; i++) if ($i=="dev") {print $(i+1); exit}}' || true)"
    fi
  fi
  if ufw_is_active; then
    if _ufw_can_use_user_rules "$family"; then
      events="$(_ufw_emit_tuple_events scoped "$port" "$family")"
    else
    local raw_status="" on_apps=""
    raw_status="$(LC_ALL=C ufw status numbered 2>/dev/null || true)"
    on_apps="$(_ufw_find_on_apps "$raw_status" "$family")"
    events="$(printf '%s\n' "$raw_status" | LC_ALL=C UFW_ON_APPS="$on_apps" awk -v p="$port" -v fam="$family" '
      BEGIN {
        known_on_app[""] = 0
        n_oa = split(ENVIRON["UFW_ON_APPS"], oa_arr, "\n")
        for (k = 1; k <= n_oa; k++) if (oa_arr[k] != "") known_on_app[oa_arr[k]] = 1
      }
      function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
      function is_port_spec(s,    n, arr, k) {
        sub(/\/tcp$/, "", s)
        if (s == "") return 0
        n = split(s, arr, ",")
        for (k = 1; k <= n; k++) if (arr[k] !~ /^[0-9]+(:[0-9]+)?$/) return 0
        return 1
      }
      function is_ipv4(a,    n, oct, k) {
        n = split(a, oct, ".")
        if (n != 4) return 0
        for (k = 1; k <= 4; k++) {
          if (oct[k] !~ /^[0-9]+$/ || length(oct[k]) > 3) return 0
          if ((oct[k] + 0) > 255) return 0
        }
        return 1
      }
      function is_ipv6(a,    dc, parts, lgroups, rgroups, nl, nr, k, has_v4, g) {
        if (a == "" || index(a, ":::") > 0) return 0
        if (a ~ /^:[^:]/ || a ~ /[^:]:$/) return 0
        dc = index(a, "::")
        if (dc > 0) {
          if (index(substr(a, dc + 2), "::") > 0) return 0
          parts[1] = substr(a, 1, dc - 1)
          parts[2] = substr(a, dc + 2)
          nl = (parts[1] == "") ? 0 : split(parts[1], lgroups, ":")
          nr = (parts[2] == "") ? 0 : split(parts[2], rgroups, ":")
        } else {
          nl = split(a, lgroups, ":")
          nr = 0
        }
        has_v4 = 0
        if (nr > 0 && index(rgroups[nr], ".") > 0) {
          if (!is_ipv4(rgroups[nr])) return 0
          has_v4 = 1; nr--
        } else if (dc == 0 && nl > 0 && index(lgroups[nl], ".") > 0) {
          if (!is_ipv4(lgroups[nl])) return 0
          has_v4 = 1; nl--
        }
        for (k = 1; k <= nl; k++) {
          g = lgroups[k]
          if (g !~ /^[0-9a-f]+$/ || length(g) > 4) return 0
        }
        for (k = 1; k <= nr; k++) {
          g = rgroups[k]
          if (g !~ /^[0-9a-f]+$/ || length(g) > 4) return 0
        }
        if (dc > 0) return ((nl + nr + (has_v4 ? 2 : 0)) < 8)
        return ((nl + (has_v4 ? 2 : 0)) == 8)
      }
      function is_ip_cidr(s,    sl, addr, pfx) {
        s = tolower(trim(s))
        sub(/\/tcp$/, "", s)
        if (s == "0.0.0.0/0" || s == "::/0" || s == "anywhere" || s == "any") return 0
        sl = index(s, "/")
        if (sl > 0) {
          addr = substr(s, 1, sl - 1)
          pfx = substr(s, sl + 1)
          if (pfx !~ /^[0-9]+$/ || length(pfx) > 3) return 0
          if (is_ipv4(addr)) return ((pfx + 0) <= 32)
          if (is_ipv6(addr)) return ((pfx + 0) <= 128)
          return 0
        }
        if (is_ipv4(s)) return 1
        if (is_ipv6(s)) return 1
        return 0
      }
      function port_matches_spec(to_s, tp,    tl, n, k, parts, rng) {
        tl = tolower(trim(to_s))
        if (tl == "" || tl == "anywhere" || tl == "any") return 1
        if (tl ~ /[[:space:]]/) return 0
        if (tl ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
        sub(/\/tcp$/, "", tl)
        if (tl == "" || tl == "anywhere" || tl == "any") return 1
        n = split(tl, parts, ",")
        for (k = 1; k <= n; k++) {
          if (parts[k] ~ /^[0-9]+$/ && (parts[k] + 0) == (tp + 0)) return 1
          if (parts[k] ~ /^[0-9]+:[0-9]+$/) {
            split(parts[k], rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
          }
        }
        return 0
      }
      function is_unrestricted_allow_to(to_s, tp,    tl) {
        tl = tolower(trim(to_s))
        if (tl == "") return 0
        if (tl == "anywhere" || tl == "anywhere/tcp") return 1
        if (tl ~ /[[:space:]]/) return 0
        if (tl ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
        if (is_ip_cidr(tl)) return 0
        return port_matches_spec(tl, tp)
      }
      function is_known_on_app(tp,    sp, first, first_l, rest) {
        if (tp != "" && (tp in known_on_app) && known_on_app[tp] == 1) return 1
        sp = match(tp, /[[:space:]]+/)
        if (sp > 0) {
          first = substr(tp, 1, RSTART - 1)
          sub(/\/[Tt][Cc][Pp]$/, "", first)
          first_l = tolower(first)
          rest = trim(substr(tp, RSTART + RLENGTH))
          if ((is_ip_cidr(first) || first_l == "anywhere" || first_l == "any" || first == "0.0.0.0/0" || first == "::/0") && rest != "" && (rest in known_on_app) && known_on_app[rest] == 1) return 1
        }
        return 0
      }
      function split_status_rule(line, res, has_dir_col,    rest, off, best_s, best_l, best_hd, pat, p_idx, m_s, m_l, gap, from_raw, hp, cf, chd, seg, cw) {
        for (p_idx = 1; p_idx <= 3; p_idx++) {
          if (p_idx == 1) pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
          else if (p_idx == 2) pat = "[[:space:]][[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
          else pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]]+"
          rest = line; off = 0; best_s = 0; best_l = 0; best_hd = 0
          while (match(rest, pat)) {
            m_s = off + RSTART; m_l = RLENGTH
            if (substr(line, 1, m_s - 1) ~ /[[:space:]]#/) break
            gap = ""
            if (best_s > 0 && m_s > best_s + best_l) {
              gap = substr(line, best_s + best_l, m_s - (best_s + best_l))
              if (index(gap, "#") > 0) break
              if (p_idx <= 2 && trim(gap) != "") break
            }
            seg = substr(line, m_s, m_l)
            sub(/^[[:space:]]+/, "", seg)
            cw = length(seg)
            if (p_idx == 1 && cw < 12) {
              off = m_s + m_l - 2
              rest = substr(line, off + 1)
              continue
            }
            cf = substr(line, m_s + m_l)
            hp = index(cf, "#")
            if (hp > 0) cf = substr(cf, 1, hp - 1)
            gsub(/\((log|log-all)\)/, "", cf)
            cf = trim(cf)
            chd = (seg ~ /[[:space:]]+(IN|OUT|FWD)[[:space:]]+$/) ? 1 : 0
            if (cf != "" && !(best_s > 0 && best_hd == 1 && chd == 0 && (has_dir_col == 1 || trim(gap) != ""))) {
              best_s = m_s; best_l = m_l; best_hd = chd
            }
            off = (p_idx == 2) ? (m_s + m_l - 3) : (m_s + m_l - 2)
            rest = substr(line, off + 1)
          }
          if (best_s > 0) break
        }
        if (best_s == 0) return 0
        res["to"] = substr(line, 1, best_s - 1)
        res["act"] = trim(substr(line, best_s, best_l))
        from_raw = substr(line, best_s + best_l)
        res["comment"] = ""
        hp = index(from_raw, "#")
        if (hp > 0) {
          res["comment"] = trim(tolower(substr(from_raw, hp + 1)))
          from_raw = substr(from_raw, 1, hp - 1)
        }
        res["from"] = from_raw
        return 1
      }
      {
        if (!match($0, /^\[[[:space:]]*[0-9]+\]/)) next
        line = trim(substr($0, RLENGTH + 1))
        if (line == "") next
        if (!split_status_rule(line, sr, 1)) next
        to_part = sr["to"]
        act_str = sr["act"]
        from_part = sr["from"]
        rfam = (to_part ~ /\(v6\)/ || from_part ~ /\(v6\)/) ? "v6" : "v4"
        if (rfam != fam) next
        if (act_str ~ /(OUT|FWD)$/) next
        act = act_str; sub(/[[:space:]].*$/, "", act)
        gsub(/\(v6\)/, "", to_part); to_part = trim(to_part)
        gsub(/\(v6\)/, "", from_part); gsub(/\((log|log-all)\)/, "", from_part); from_part = trim(from_part)
        to_has_iface = 0; from_has_iface = 0; riface = ""
        if (!is_known_on_app(to_part) && match(to_part, /[[:space:]]+on[[:space:]]+[^[:space:]]+$/)) {
          to_has_iface = 1
          _if_s = substr(to_part, RSTART, RLENGTH)
          sub(/^[[:space:]]+on[[:space:]]+/, "", _if_s)
          riface = _if_s
          to_part = trim(substr(to_part, 1, RSTART - 1))
        }
        if (!is_known_on_app(from_part) && match(from_part, /[[:space:]]+on[[:space:]]+[^[:space:]]+$/)) {
          from_has_iface = 1
          _if_s = substr(from_part, RSTART, RLENGTH)
          sub(/^[[:space:]]+on[[:space:]]+/, "", _if_s)
          if (riface == "") riface = _if_s
          else if (riface != _if_s) riface = "__MULTI__"
          from_part = trim(substr(from_part, 1, RSTART - 1))
        }
        from_full_l = tolower(from_part)
        if (from_full_l ~ /\/(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) next
        from_is_any_unrestricted = (from_full_l == "anywhere" || from_full_l == "anywhere/tcp" || from_full_l == "0.0.0.0/0" || from_full_l == "::/0")
        from_tok = from_part; sub(/[[:space:]].*$/, "", from_tok); sub(/\/[Tt][Cc][Pp]$/, "", from_tok); from_l = tolower(from_tok)
        from_is_any = (from_l == "anywhere" || from_l == "0.0.0.0/0" || from_l == "::/0")
        from_has_src_port_or_app = 0
        if (from_part ~ /[[:space:]]/) from_has_src_port_or_app = 1
        else if (is_port_spec(from_l)) from_has_src_port_or_app = 1
        else if (!from_is_any && !is_ip_cidr(from_l)) from_has_src_port_or_app = 1
        n_dt = split(to_part, dt_arr, /[[:space:]]+/)
        dst_tok = (n_dt >= 1 ? dt_arr[1] : "")
        sub(/\/[Tt][Cc][Pp]$/, "", dst_tok)
        to_has_dst_ip = (n_dt >= 1 && is_ip_cidr(dst_tok)) ? 1 : 0
        rdst = to_has_dst_ip ? dst_tok : ""
        rsrc = from_is_any ? "any" : from_tok
        rhas_sp = from_has_src_port_or_app ? "1" : "0"
        ps_orig = to_part
        if (to_has_dst_ip) {
          if (n_dt >= 2) { sub(/^[^[:space:]]+[[:space:]]+/, "", ps_orig); ps_orig = trim(ps_orig) }
          else ps_orig = ""
        }
        ps_l = tolower(ps_orig)
        has_explicit_port = (ps_l != "" && ps_l != "anywhere" && ps_l != "any" && ps_l != "anywhere/tcp") ? 1 : 0
        matched = port_matches_spec(ps_orig, p)
        is_unknown_app = (!matched && has_explicit_port && ps_l !~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/ && !is_port_spec(ps_l)) ? 1 : 0
        is_unrestricted = (!to_has_iface && !from_has_iface && !to_has_dst_ip && from_is_any_unrestricted && !from_has_src_port_or_app) ? 1 : 0
        if (act == "DENY" || act == "REJECT") {
          if (is_unrestricted) {
            if (matched) print "BROAD_DENY\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else if (is_unknown_app) print "BROAD_DENY_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" ps_orig
          } else {
            if (matched) print "NARROW_DENY\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else if (is_unknown_app) print "NARROW_DENY_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" ps_orig
          }
        } else if (act == "ALLOW" || act == "LIMIT") {
          if (matched) {
            if (is_unrestricted && is_unrestricted_allow_to(to_part, p)) print "UNRESTRICTED_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else if (has_explicit_port) print "SCOPED_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else print "BLANKET_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
          } else if (is_unknown_app) {
            if (is_unrestricted) print "UNRESTRICTED_ALLOW_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" ps_orig
            else print "SCOPED_ALLOW_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" ps_orig
          }
        }
      }
    ')"
    fi
  else
    events="$(LC_ALL=C ufw show added 2>/dev/null | LC_ALL=C awk -v p="$port" -v fam="$family" '
      function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
      function is_v4_addr(s) { return (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) }
      function is_v6_addr(s) { return (s ~ /:/ && s !~ /^[0-9]+:[0-9]+(\/(tcp|udp))?$/) }
      function is_port_spec(s,    n, arr, k) {
        sub(/\/tcp$/, "", s)
        if (s == "") return 0
        n = split(s, arr, ",")
        for (k = 1; k <= n; k++) if (arr[k] !~ /^[0-9]+(:[0-9]+)?$/) return 0
        return 1
      }
      function port_matches_spec(sp, tp,    n, parts, k, rng) {
        sp = tolower(trim(sp))
        if (sp == "" || sp == "any" || sp == "anywhere") return 1
        if (sp ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
        sub(/\/tcp$/, "", sp)
        if (sp == "" || sp == "any" || sp == "anywhere") return 1
        n = split(sp, parts, ",")
        for (k = 1; k <= n; k++) {
          if (parts[k] ~ /^[0-9]+$/ && (parts[k] + 0) == (tp + 0)) return 1
          if (parts[k] ~ /^[0-9]+:[0-9]+$/) {
            split(parts[k], rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
          }
        }
        return 0
      }
      function tokenize(s, arr,    nt, len, pos, ch, q, tok) {
        nt = 0; len = length(s); pos = 1
        while (pos <= len) {
          while (pos <= len && substr(s, pos, 1) ~ /[[:space:]]/) pos++
          if (pos > len || substr(s, pos, 1) == "#") break
          tok = ""; q = ""
          while (pos <= len) {
            ch = substr(s, pos, 1)
            if (q != "") {
              if (ch == q) { q = ""; pos++; continue }
              tok = tok ch; pos++
            } else if (ch == "'"'"'" || ch == "\"") {
              q = ch; pos++
            } else if (ch ~ /[[:space:]]/) {
              break
            } else {
              tok = tok ch; pos++
            }
          }
          nt++; arr[nt] = tok
        }
        return nt
      }
      {
        orig = trim($0)
        if (tolower(orig) !~ /^ufw[[:space:]]+(allow|limit|deny|reject)[[:space:]]+/) next
        n = tokenize(orig, ot)
        for (k = 1; k <= n; k++) t[k] = tolower(ot[k])
        act = t[2]
        src = ""; dst = ""; proto = ""; port_spec = ""; app_name = ""; app_orig = ""; riface = ""
        src_port_spec = ""; src_app = ""; sec = ""
        has_iface = 0; skip_rule = 0; port_tok_cnt = 0; free_tok = ""; free_orig = ""
        i = 3
        while (i <= n) {
          w = t[i]
          if (w == "comment") { break }
          if (w == "out" || w == "route") { skip_rule = 1; break }
          if (w == "in" || w == "log" || w == "log-all") { i++; continue }
          if (w == "on") {
            has_iface = 1
            _if_s = (i + 1 <= n ? ot[i + 1] : "")
            if (riface == "") riface = _if_s
            else if (riface != _if_s) riface = "__MULTI__"
            i += 2; continue
          }
          if (w == "proto") { proto = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "from") { sec = "from"; src = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "to") { sec = "to"; dst = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "port") {
            if (sec == "from") src_port_spec = (i + 1 <= n ? t[i + 1] : "")
            else { port_spec = (i + 1 <= n ? t[i + 1] : ""); port_tok_cnt++ }
            i += 2; continue
          }
          if (w == "app") {
            if (sec == "from") src_app = (i + 1 <= n ? t[i + 1] : "")
            else { app_name = (i + 1 <= n ? t[i + 1] : ""); app_orig = (i + 1 <= n ? ot[i + 1] : ""); port_tok_cnt++ }
            i += 2; continue
          }
          free_tok = (free_tok == "" ? w : free_tok " " w)
          free_orig = (free_orig == "" ? ot[i] : free_orig " " ot[i])
          port_tok_cnt++; i++
        }
        if (skip_rule) next
        if (proto != "" && proto != "tcp" && proto != "any") next
        applies_v4 = 1; applies_v6 = 1
        if (is_v4_addr(src) || is_v4_addr(dst)) applies_v6 = 0
        if (is_v6_addr(src) || is_v6_addr(dst)) applies_v4 = 0
        if (fam == "v4" && !applies_v4) next
        if (fam == "v6" && !applies_v6) next
        port_hit = 0; is_unknown_app = 0; unk_orig = ""
        if (port_spec != "") {
          port_hit = port_matches_spec(port_spec, p)
        } else if (app_name != "") {
          is_unknown_app = 1; unk_orig = app_orig
        } else if (port_tok_cnt == 0) {
          port_hit = 1
        } else if (is_port_spec(free_tok)) {
          port_hit = port_matches_spec(free_tok, p)
        } else if (free_tok !~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/ && free_tok != "any" && free_tok != "anywhere") {
          is_unknown_app = 1; unk_orig = free_orig
        } else {
          port_hit = port_matches_spec(free_tok, p)
        }
        src_is_any = (src == "" || src == "any" || src == "anywhere" || src == "0.0.0.0/0" || src == "::/0")
        dst_is_any = (dst == "" || dst == "any" || dst == "anywhere" || dst == "0.0.0.0/0" || dst == "::/0")
        rsrc = src_is_any ? "any" : src
        rdst = dst_is_any ? "" : dst
        rhas_sp = (src_port_spec != "" || src_app != "") ? "1" : "0"
        has_explicit_port = (port_spec != "" || app_name != "" || (port_tok_cnt > 0 && free_tok != "any" && free_tok != "anywhere" && free_tok != "any/tcp" && free_tok != "anywhere/tcp")) ? 1 : 0
        is_unrestricted = (!has_iface && src_is_any && dst_is_any && src_port_spec == "" && src_app == "") ? 1 : 0
        if (act == "deny" || act == "reject") {
          if (is_unrestricted) {
            if (port_hit) print "BROAD_DENY\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else if (is_unknown_app) print "BROAD_DENY_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" unk_orig
          } else {
            if (port_hit) print "NARROW_DENY\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else if (is_unknown_app) print "NARROW_DENY_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" unk_orig
          }
        } else if (act == "allow" || act == "limit") {
          if (port_hit) {
            if (is_unrestricted) print "UNRESTRICTED_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else if (has_explicit_port) print "SCOPED_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
            else print "BLANKET_ALLOW\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037"
          } else if (is_unknown_app) {
            if (is_unrestricted) print "UNRESTRICTED_ALLOW_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" unk_orig
            else print "SCOPED_ALLOW_APP\037" rsrc "\037" riface "\037" rdst "\037" rhas_sp "\037" unk_orig
          }
        }
      }
    ')"
  fi
  [ -n "$events" ] || return 1
  local seen_explicit_scoped=0 seen_unknown_scoped=0 seen_blanket_covering_cip=0 cip_covered=0 cip_denied=0 _m_ok=0 _app_rc=0
  while IFS=$'\037' read -r ev_kind ev_src ev_iface ev_dst ev_has_sp ev_app; do
    case "$ev_kind" in
      UNRESTRICTED_ALLOW_APP)
        _ufw_app_covers_port "$ev_app" "$port" assume_no || continue
        ev_kind="UNRESTRICTED_ALLOW"
        ;;
      SCOPED_ALLOW_APP)
        _app_rc=0
        _ufw_app_covers_port "$ev_app" "$port" tristate || _app_rc=$?
        if [ "$_app_rc" -eq 0 ]; then
          ev_kind="SCOPED_ALLOW"
        elif [ "$_app_rc" -eq 2 ]; then
          seen_explicit_scoped=1
          seen_unknown_scoped=1
          continue
        else
          continue
        fi
        ;;
      BROAD_DENY_APP|NARROW_DENY_APP)
        _ufw_app_covers_port "$ev_app" "$port" || continue
        ev_kind="${ev_kind%_APP}"
        ;;
    esac
    case "$ev_kind" in
      BROAD_DENY)
        [ "$seen_explicit_scoped" -eq 0 ] && [ "$seen_blanket_covering_cip" -eq 0 ] && return 1
        break
        ;;
      UNRESTRICTED_ALLOW)
        if { [ "$seen_explicit_scoped" -eq 0 ] && [ "$seen_blanket_covering_cip" -eq 0 ]; } || [ "$cip_denied" -eq 0 ]; then
          return 1
        fi
        break
        ;;
      NARROW_DENY)
        if [ "$cip_same_fam" -eq 1 ] && [ "$cip_covered" -eq 0 ] && [ "$ev_has_sp" != "1" ]; then
          _m_ok=1
          ufw_src_matches_ip "$cip" "${ev_src:-any}" deny || _m_ok=0
          if [ "$_m_ok" -eq 1 ] && [ -n "$ev_iface" ]; then
            if [ -n "$route_dev" ]; then
              [ "$ev_iface" = "$route_dev" ] || _m_ok=0
            elif [ "$ev_iface" = "lo" ] && ! is_loopback_ip "$cip"; then
              _m_ok=0
            fi
          fi
          if [ "$_m_ok" -eq 1 ] && [ -n "$ev_dst" ] && [ -n "$local_ip" ]; then
            ufw_src_matches_ip "$local_ip" "$ev_dst" deny || _m_ok=0
          fi
          [ "$_m_ok" -eq 1 ] && cip_denied=1
        fi
        ;;
      SCOPED_ALLOW)
        seen_explicit_scoped=1
        if [ "$cip_same_fam" -eq 1 ] && [ "$cip_denied" -eq 0 ] && [ "$ev_has_sp" != "1" ]; then
          _m_ok=1
          ufw_src_matches_ip "$cip" "${ev_src:-any}" allow || _m_ok=0
          if [ "$_m_ok" -eq 1 ] && [ -n "$ev_iface" ]; then
            { [ -n "$route_dev" ] && [ "$ev_iface" = "$route_dev" ]; } || _m_ok=0
          fi
          if [ "$_m_ok" -eq 1 ] && [ -n "$ev_dst" ]; then
            { [ -n "$local_ip" ] && ufw_src_matches_ip "$local_ip" "$ev_dst" allow; } || _m_ok=0
          fi
          [ "$_m_ok" -eq 1 ] && cip_covered=1
        fi
        ;;
      BLANKET_ALLOW)
        if [ "$cip_same_fam" -eq 1 ] && [ "$cip_denied" -eq 0 ] && [ "$ev_has_sp" != "1" ]; then
          _m_ok=1
          ufw_src_matches_ip "$cip" "${ev_src:-any}" allow || _m_ok=0
          if [ "$_m_ok" -eq 1 ] && [ -n "$ev_iface" ]; then
            { [ -n "$route_dev" ] && [ "$ev_iface" = "$route_dev" ]; } || _m_ok=0
          fi
          if [ "$_m_ok" -eq 1 ] && [ -n "$ev_dst" ]; then
            { [ -n "$local_ip" ] && ufw_src_matches_ip "$local_ip" "$ev_dst" allow; } || _m_ok=0
          fi
          if [ "$_m_ok" -eq 1 ]; then
            cip_covered=1
            seen_blanket_covering_cip=1
          fi
        fi
        ;;
    esac
  done <<< "$events"
  if [ "$seen_explicit_scoped" -eq 1 ]; then
    if { [ "$cip_same_fam" -eq 1 ] || [ "$seen_unknown_scoped" -eq 1 ]; } && [ "$cip_covered" -eq 0 ]; then
      return 2
    fi
    return 0
  fi
  [ "$seen_blanket_covering_cip" -eq 1 ] && return 0
  return 1
}

_ufw_first_blocking_num() {
  local port="$1" family="${2:-v4}" match_any_src="${3:-0}" cip="" events="" raw_status="" on_apps="" rnum ract rsrc
  cip="$(detect_ssh_client_ip)"
  if _ufw_can_use_user_rules "$family"; then
    events="$(_ufw_emit_tuple_events blocking "$port" "$family")"
  else
  raw_status="$(LC_ALL=C ufw status numbered 2>/dev/null || true)"
  on_apps="$(_ufw_find_on_apps "$raw_status" "$family")"
  events="$(printf '%s\n' "$raw_status" | LC_ALL=C UFW_ON_APPS="$on_apps" awk -v p="$port" -v fam="$family" '
    BEGIN {
      known_on_app[""] = 0
      n_oa = split(ENVIRON["UFW_ON_APPS"], oa_arr, "\n")
      for (k = 1; k <= n_oa; k++) if (oa_arr[k] != "") known_on_app[oa_arr[k]] = 1
    }
    function trim(s) {
      sub(/^[[:space:]]+/, "", s)
      sub(/[[:space:]]+$/, "", s)
      return s
    }
    function is_port_spec(s,    n, arr, k) {
      sub(/\/tcp$/, "", s)
      if (s == "") return 0
      n = split(s, arr, ",")
      for (k = 1; k <= n; k++) {
        if (arr[k] !~ /^[0-9]+(:[0-9]+)?$/) return 0
      }
      return 1
    }
    function is_ipv4(a,    n, oct, k) {
      n = split(a, oct, ".")
      if (n != 4) return 0
      for (k = 1; k <= 4; k++) {
        if (oct[k] !~ /^[0-9]+$/ || length(oct[k]) > 3) return 0
        if ((oct[k] + 0) > 255) return 0
      }
      return 1
    }
    function is_ipv6(a,    dc, parts, lgroups, rgroups, nl, nr, k, has_v4, g) {
      if (a == "" || index(a, ":::") > 0) return 0
      if (a ~ /^:[^:]/ || a ~ /[^:]:$/) return 0
      dc = index(a, "::")
      if (dc > 0) {
        if (index(substr(a, dc + 2), "::") > 0) return 0
        parts[1] = substr(a, 1, dc - 1)
        parts[2] = substr(a, dc + 2)
        nl = (parts[1] == "") ? 0 : split(parts[1], lgroups, ":")
        nr = (parts[2] == "") ? 0 : split(parts[2], rgroups, ":")
      } else {
        nl = split(a, lgroups, ":")
        nr = 0
      }
      has_v4 = 0
      if (nr > 0 && index(rgroups[nr], ".") > 0) {
        if (!is_ipv4(rgroups[nr])) return 0
        has_v4 = 1; nr--
      } else if (dc == 0 && nl > 0 && index(lgroups[nl], ".") > 0) {
        if (!is_ipv4(lgroups[nl])) return 0
        has_v4 = 1; nl--
      }
      for (k = 1; k <= nl; k++) {
        g = lgroups[k]
        if (g !~ /^[0-9a-f]+$/ || length(g) > 4) return 0
      }
      for (k = 1; k <= nr; k++) {
        g = rgroups[k]
        if (g !~ /^[0-9a-f]+$/ || length(g) > 4) return 0
      }
      if (dc > 0) return ((nl + nr + (has_v4 ? 2 : 0)) < 8)
      return ((nl + (has_v4 ? 2 : 0)) == 8)
    }
    function is_ip_cidr(s,    sl, addr, pfx) {
      s = tolower(trim(s))
      sub(/\/tcp$/, "", s)
      if (s == "0.0.0.0/0" || s == "::/0" || s == "anywhere" || s == "any") return 0
      sl = index(s, "/")
      if (sl > 0) {
        addr = substr(s, 1, sl - 1)
        pfx = substr(s, sl + 1)
        if (pfx !~ /^[0-9]+$/ || length(pfx) > 3) return 0
        if (is_ipv4(addr)) return ((pfx + 0) <= 32)
        if (is_ipv6(addr)) return ((pfx + 0) <= 128)
        return 0
      }
      if (is_ipv4(s)) return 1
      if (is_ipv6(s)) return 1
      return 0
    }
    function port_matches_spec(to_s, tp,    tl, n, k, parts, rng) {
      tl = tolower(trim(to_s))
      if (tl == "" || tl == "anywhere" || tl == "any") return 1
      if (tl ~ /[[:space:]]/) return 0
      if (tl ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
      sub(/\/tcp$/, "", tl)
      if (tl == "" || tl == "anywhere" || tl == "any") return 1
      n = split(tl, parts, ",")
      for (k = 1; k <= n; k++) {
        if (parts[k] ~ /^[0-9]+$/ && (parts[k] + 0) == (tp + 0)) return 1
        if (parts[k] ~ /^[0-9]+:[0-9]+$/) {
          split(parts[k], rng, ":")
          if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
        }
      }
      return 0
    }
    function is_unrestricted_allow_to(to_s, tp,    tl) {
      tl = tolower(trim(to_s))
      if (tl == "") return 0
      if (tl == "anywhere" || tl == "anywhere/tcp") return 1
      if (tl ~ /[[:space:]]/) return 0
      if (tl ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
      if (is_ip_cidr(tl)) return 0
      return port_matches_spec(tl, tp)
    }
    function is_single_host_src(s) {
      if (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/32)?$/) return 1
      if (s ~ /:/ && s != "::/0" && (s !~ /\// || s ~ /\/128$/)) return 1
      return 0
    }
    function is_known_on_app(tp,    sp, first, first_l, rest) {
      if (tp != "" && (tp in known_on_app) && known_on_app[tp] == 1) return 1
      sp = match(tp, /[[:space:]]+/)
      if (sp > 0) {
        first = substr(tp, 1, RSTART - 1)
        sub(/\/[Tt][Cc][Pp]$/, "", first)
        first_l = tolower(first)
        rest = trim(substr(tp, RSTART + RLENGTH))
        if ((is_ip_cidr(first) || first_l == "anywhere" || first_l == "any" || first == "0.0.0.0/0" || first == "::/0") && rest != "" && (rest in known_on_app) && known_on_app[rest] == 1) return 1
      }
      return 0
    }
    function split_status_rule(line, res, has_dir_col,    rest, off, best_s, best_l, best_hd, pat, p_idx, m_s, m_l, gap, from_raw, hp, cf, chd, seg, cw) {
      for (p_idx = 1; p_idx <= 3; p_idx++) {
        if (p_idx == 1) pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
        else if (p_idx == 2) pat = "[[:space:]][[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
        else pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]]+"
        rest = line; off = 0; best_s = 0; best_l = 0; best_hd = 0
        while (match(rest, pat)) {
          m_s = off + RSTART; m_l = RLENGTH
          if (substr(line, 1, m_s - 1) ~ /[[:space:]]#/) break
          gap = ""
          if (best_s > 0 && m_s > best_s + best_l) {
            gap = substr(line, best_s + best_l, m_s - (best_s + best_l))
            if (index(gap, "#") > 0) break
            if (p_idx <= 2 && trim(gap) != "") break
          }
          seg = substr(line, m_s, m_l)
          sub(/^[[:space:]]+/, "", seg)
          cw = length(seg)
          if (p_idx == 1 && cw < 12) {
            off = m_s + m_l - 2
            rest = substr(line, off + 1)
            continue
          }
          cf = substr(line, m_s + m_l)
          hp = index(cf, "#")
          if (hp > 0) cf = substr(cf, 1, hp - 1)
          gsub(/\((log|log-all)\)/, "", cf)
          cf = trim(cf)
          chd = (seg ~ /[[:space:]]+(IN|OUT|FWD)[[:space:]]+$/) ? 1 : 0
          if (cf != "" && !(best_s > 0 && best_hd == 1 && chd == 0 && (has_dir_col == 1 || trim(gap) != ""))) {
            best_s = m_s; best_l = m_l; best_hd = chd
          }
          off = (p_idx == 2) ? (m_s + m_l - 3) : (m_s + m_l - 2)
          rest = substr(line, off + 1)
        }
        if (best_s > 0) break
      }
      if (best_s == 0) return 0
      res["to"] = substr(line, 1, best_s - 1)
      res["act"] = trim(substr(line, best_s, best_l))
      from_raw = substr(line, best_s + best_l)
      res["comment"] = ""
      hp = index(from_raw, "#")
      if (hp > 0) {
        res["comment"] = trim(tolower(substr(from_raw, hp + 1)))
        from_raw = substr(from_raw, 1, hp - 1)
      }
      res["from"] = from_raw
      return 1
    }
    {
      if (!match($0, /^\[[[:space:]]*[0-9]+\]/)) next
      rnum = substr($0, 2, RLENGTH - 2)
      gsub(/[[:space:]]/, "", rnum)
      line = trim(substr($0, RLENGTH + 1))
      if (line == "") next
      if (!split_status_rule(line, sr, 1)) next
      to_part = sr["to"]
      act_str = sr["act"]
      from_part = sr["from"]
      comment_txt = sr["comment"]
      is_f2b_comment = (comment_txt ~ /^by[[:space:]]+fail2ban([[:space:]]|$)/) ? 1 : 0
      rfam = (to_part ~ /\(v6\)/ || from_part ~ /\(v6\)/) ? "v6" : "v4"
      if (rfam != fam) next
      if (act_str ~ /(OUT|FWD)$/) next
      act = act_str
      sub(/[[:space:]].*$/, "", act)
      gsub(/\(v6\)/, "", to_part)
      to_part = trim(to_part)
      gsub(/\(v6\)/, "", from_part)
      gsub(/\((log|log-all)\)/, "", from_part)
      from_part = trim(from_part)
      to_has_iface = 0; from_has_iface = 0; riface = ""
      if (!is_known_on_app(to_part) && match(to_part, /[[:space:]]+on[[:space:]]+[^[:space:]]+$/)) {
        to_has_iface = 1
        _if_s = substr(to_part, RSTART, RLENGTH)
        sub(/^[[:space:]]+on[[:space:]]+/, "", _if_s)
        riface = _if_s
        to_part = trim(substr(to_part, 1, RSTART - 1))
      }
      if (!is_known_on_app(from_part) && match(from_part, /[[:space:]]+on[[:space:]]+[^[:space:]]+$/)) {
        from_has_iface = 1
        _if_s = substr(from_part, RSTART, RLENGTH)
        sub(/^[[:space:]]+on[[:space:]]+/, "", _if_s)
        if (riface == "") riface = _if_s
        else if (riface != _if_s) riface = "__MULTI__"
        from_part = trim(substr(from_part, 1, RSTART - 1))
      }
      from_full_l = tolower(from_part)
      if (from_full_l ~ /\/(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) next
      from_is_any_unrestricted = (from_full_l == "anywhere" || from_full_l == "anywhere/tcp" || from_full_l == "0.0.0.0/0" || from_full_l == "::/0")
      from_tok = from_part
      sub(/[[:space:]].*$/, "", from_tok)
      sub(/\/[Tt][Cc][Pp]$/, "", from_tok)
      from_l = tolower(from_tok)
      from_is_any = (from_l == "anywhere" || from_l == "0.0.0.0/0" || from_l == "::/0")
      from_has_src_port_or_app = 0
      if (from_part ~ /[[:space:]]/) {
        from_has_src_port_or_app = 1
      } else if (is_port_spec(from_l)) {
        from_has_src_port_or_app = 1
      } else if (!from_is_any && !is_ip_cidr(from_l)) {
        from_has_src_port_or_app = 1
      }
      n_to = split(to_part, to_dt, /[[:space:]]+/)
      to_dst_tok = (n_to >= 1 ? to_dt[1] : "")
      sub(/\/[Tt][Cc][Pp]$/, "", to_dst_tok)
      to_has_dst_ip = (n_to >= 1 && is_ip_cidr(to_dst_tok)) ? 1 : 0
      ps_orig = to_part
      if (to_has_dst_ip) {
        if (n_to >= 2) {
          ps_orig = to_part
          sub(/^[^[:space:]]+[[:space:]]+/, "", ps_orig)
          ps_orig = trim(ps_orig)
        } else {
          ps_orig = ""
        }
      }
      ps_l = tolower(ps_orig)
      has_explicit_port = (ps_l != "" && ps_l != "anywhere" && ps_l != "any" && ps_l != "anywhere/tcp") ? 1 : 0
      matched = port_matches_spec(ps_orig, p)
      is_unknown_app = (!matched && has_explicit_port \
        && ps_l !~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/ \
        && !is_port_spec(ps_l)) ? 1 : 0
      is_blanket_lo = ((to_has_iface || from_has_iface) && riface == "lo" && !has_explicit_port && !to_has_dst_ip && from_is_any_unrestricted && !from_has_src_port_or_app) ? 1 : 0
      if (act == "ALLOW") {
        if (!to_has_iface && !from_has_iface && from_is_any_unrestricted && !to_has_dst_ip) {
          if (is_unrestricted_allow_to(to_part, p)) print rnum "\037ALLOW\037any"
          else if (is_unknown_app) print rnum "\037ALLOW_APP\037any\037\037" ps_orig
        } else if (matched) {
          if (is_blanket_lo) print rnum "\037ALLOW_BLANKET_LO\037" (from_is_any ? "any" : from_tok)
          else print rnum "\037ALLOW_SCOPED\037" (from_is_any ? "any" : from_tok)
        } else if (is_unknown_app) {
          print rnum "\037ALLOW_SCOPED_APP\037" (from_is_any ? "any" : from_tok) "\037\037" ps_orig
        }
      } else if (act == "LIMIT") {
        if (!to_has_iface && !from_has_iface && from_is_any_unrestricted && !to_has_dst_ip) {
          if (is_unrestricted_allow_to(to_part, p)) print rnum "\037LIMIT_ANY\037any"
          else if (is_unknown_app) print rnum "\037LIMIT_ANY_APP\037any\037\037" ps_orig
        } else if (matched) {
          print rnum "\037LIMIT_RESTRICTED\037" (from_is_any ? "any" : from_tok)
        } else if (is_unknown_app) {
          print rnum "\037LIMIT_SCOPED_APP\037" (from_is_any ? "any" : from_tok) "\037\037" ps_orig
        }
      } else if (act == "DENY" || act == "REJECT") {
        if (to_has_iface || from_has_iface || to_has_dst_ip) {
          dkind = "DENY_TARGET_SCOPED"; dsrc = (from_is_any ? "any" : from_tok)
        } else if (from_has_src_port_or_app) {
          dkind = "DENY_SCOPED"; dsrc = (from_is_any ? "any" : from_tok)
        } else if (is_f2b_comment && is_single_host_src(from_l)) {
          dkind = "F2B"; dsrc = from_tok
        } else {
          dkind = "DENY"; dsrc = (from_is_any ? "any" : from_tok)
        }
        if (is_unknown_app) {
          print rnum "\037DENY_APP\037" dkind "\037" dsrc "\037" ps_orig
        } else if (matched) {
          print rnum "\037" dkind "\037" dsrc
        }
      }
    }
  ')"
  fi
  [ -n "$events" ] || return 1
  local blk_num="" seen_allow=0 seen_scoped_allow="" unsafe_after_blk=0 rarg1 rarg2 rarg3 _app_rc=0
  local has_tuple_meta=0 v4_offset=0 total_dedup=0 pre_sens_raws="" blk_raw=0 blk_ins_raw=0 blk_dedup=0 actual_ins_raw=0 _sr=""
  while IFS=$'\037' read -r rnum ract rarg1 rarg2 rarg3; do
    [ -n "$rnum" ] || continue
    if [ "$rnum" = "META" ]; then
      has_tuple_meta=1
      v4_offset="$ract"
      total_dedup="$rarg1"
      continue
    fi
    rsrc="$rarg1"
    case "$ract" in
      ALLOW_APP)
        _ufw_app_covers_port "$rarg3" "$port" assume_no || continue
        ract="ALLOW"
        ;;
      ALLOW_SCOPED_APP)
        _ufw_app_covers_port "$rarg3" "$port" || continue
        ract="ALLOW_SCOPED"
        ;;
      LIMIT_ANY_APP)
        _app_rc=0
        _ufw_app_covers_port "$rarg3" "$port" tristate || _app_rc=$?
        if [ "$_app_rc" -eq 0 ]; then
          ract="LIMIT_ANY"
        elif [ "$_app_rc" -eq 2 ]; then
          [ -n "$blk_num" ] && unsafe_after_blk=1
          continue
        else
          continue
        fi
        ;;
      LIMIT_SCOPED_APP)
        _ufw_app_covers_port "$rarg3" "$port" || continue
        ract="LIMIT_RESTRICTED"
        ;;
      DENY_APP)
        _ufw_app_covers_port "$rarg3" "$port" || continue
        ract="$rarg1"
        rsrc="$rarg2"
        ;;
    esac
    if [ "$ract" = "F2B" ]; then
      if [ "$match_any_src" -eq 0 ] && [ "$seen_allow" -eq 0 ] && [ -z "$blk_num" ] && [ -n "$cip" ] && ufw_src_matches_ip "$cip" "$rsrc"; then
        printf 'SELF_F2B:%s\n' "$rnum"
        return 3
      fi
      if [ -n "$blk_num" ]; then
        unsafe_after_blk=1
      elif [ "$has_tuple_meta" -eq 1 ]; then
        pre_sens_raws+=" ${rarg2} "
      fi
    elif [ "$ract" = "ALLOW" ]; then
      seen_allow=1
      if [ -z "$blk_num" ]; then
        return 1
      fi
      break
    elif [ "$ract" = "ALLOW_SCOPED" ] || [ "$ract" = "LIMIT_RESTRICTED" ]; then
      if [ -z "$blk_num" ]; then
        [ -z "$seen_scoped_allow" ] && seen_scoped_allow="$rnum"
        [ "$has_tuple_meta" -eq 1 ] && pre_sens_raws+=" ${rarg2} "
      else
        unsafe_after_blk=1
      fi
    elif [ "$ract" = "ALLOW_BLANKET_LO" ]; then
      if [ -n "$blk_num" ]; then
        unsafe_after_blk=1
      fi
    elif [ "$ract" = "LIMIT_ANY" ]; then
      if [ -z "$blk_num" ]; then
        seen_allow=1
        return 1
      fi
      unsafe_after_blk=1
    elif [ "$ract" = "DENY_SCOPED" ]; then
      if [ -n "$blk_num" ]; then
        unsafe_after_blk=1
      elif [ "$has_tuple_meta" -eq 1 ]; then
        pre_sens_raws+=" ${rarg2} "
      fi
    elif [ "$ract" = "DENY_TARGET_SCOPED" ]; then
      if [ "$match_any_src" -eq 0 ]; then
        if [ -z "$blk_num" ]; then
          printf 'UNSAFE_SCOPED:%s\n' "$rnum"
          return 2
        fi
        unsafe_after_blk=1
      fi
    elif [ "$ract" = "DENY" ]; then
      if [ "$match_any_src" -eq 1 ]; then
        if [ -z "$blk_num" ] && [ "$rsrc" != "any" ]; then
          printf '%s\n' "$rnum"
          return 0
        fi
      else
        if [ -z "$blk_num" ]; then
          if [ "$rsrc" != "any" ]; then
            if ufw_src_matches_ip "$cip" "$rsrc"; then
              printf 'SELF_DENY:%s\n' "$rnum"
              return 3
            fi
            [ "$has_tuple_meta" -eq 1 ] && pre_sens_raws+=" ${rarg2} "
          elif [ -n "$seen_scoped_allow" ]; then
            printf 'UNSAFE_SCOPED_ALLOW:%s\n' "$seen_scoped_allow"
            return 2
          else
            blk_num="$rnum"
            if [ "$has_tuple_meta" -eq 1 ]; then
              blk_raw="$rarg2"
              blk_ins_raw="$rarg3"
              blk_dedup="$(( rnum - v4_offset ))"
            fi
          fi
        elif [ "$rsrc" != "any" ]; then
          unsafe_after_blk=1
        fi
      fi
    fi
  done <<< "$events"
  if [ -n "$blk_num" ]; then
    if [ "$unsafe_after_blk" -eq 1 ]; then
      printf 'UNSAFE_PRECEDING:%s\n' "$blk_num"
      return 2
    fi
    if [ "$has_tuple_meta" -eq 1 ]; then
      actual_ins_raw="$blk_dedup"
      [ "$blk_ins_raw" -le "$total_dedup" ] && actual_ins_raw="$blk_ins_raw"
      for _sr in $pre_sens_raws; do
        if [ "$_sr" -ge "$actual_ins_raw" ] && [ "$_sr" -lt "$blk_raw" ]; then
          printf 'UNSAFE_PRECEDING:%s\n' "$blk_num"
          return 2
        fi
      done
      printf '%s\n' "$(( v4_offset + actual_ins_raw ))"
      return 0
    fi
    printf '%s\n' "$blk_num"
    return 0
  fi
  return 1
}

ufw_has_blocking_rule() {
  local port="$1" family="${2:-any}" match_any_src="${3:-0}" cip="" events="" rfam ract rsrc rc=0
  local v4_allowed=0 v4_blocked=0 v6_allowed=0 v6_blocked=0
  if ufw_is_active; then
    case "$family" in
      v4)
        rc=0; _ufw_first_blocking_num "$port" v4 "$match_any_src" >/dev/null || rc=$?
        [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || [ "$rc" -eq 3 ]
        ;;
      v6)
        rc=0; _ufw_first_blocking_num "$port" v6 "$match_any_src" >/dev/null || rc=$?
        [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || [ "$rc" -eq 3 ]
        ;;
      *)
        rc=0; _ufw_first_blocking_num "$port" v4 "$match_any_src" >/dev/null || rc=$?
        if [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || [ "$rc" -eq 3 ]; then return 0; fi
        rc=0; _ufw_first_blocking_num "$port" v6 "$match_any_src" >/dev/null || rc=$?
        [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || [ "$rc" -eq 3 ]
        ;;
    esac
    return $?
  fi
  cip="$(detect_ssh_client_ip)"
  events="$(LC_ALL=C ufw show added 2>/dev/null | LC_ALL=C awk -v p="$port" -v fam="$family" '
      function trim(s) {
        sub(/^[[:space:]]+/, "", s)
        sub(/[[:space:]]+$/, "", s)
        return s
      }
      function is_v4_addr(s) { return (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) }
      function is_v6_addr(s) { return (s ~ /:/ && s !~ /^[0-9]+:[0-9]+(\/(tcp|udp))?$/) }
      function port_matches_spec(sp, tp,    n, parts, k, rng) {
        sp = tolower(trim(sp))
        if (sp == "" || sp == "any" || sp == "anywhere") return 1
        if (sp ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
        sub(/\/tcp$/, "", sp)
        if (sp == "" || sp == "any" || sp == "anywhere") return 1
        n = split(sp, parts, ",")
        for (k = 1; k <= n; k++) {
          if (parts[k] ~ /^[0-9]+$/ && (parts[k] + 0) == (tp + 0)) return 1
          if (parts[k] ~ /^[0-9]+:[0-9]+$/) {
            split(parts[k], rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
          }
        }
        return 0
      }
      function is_port_spec(s,    n, arr, k) {
        sub(/\/tcp$/, "", s)
        if (s == "") return 0
        n = split(s, arr, ",")
        for (k = 1; k <= n; k++) if (arr[k] !~ /^[0-9]+(:[0-9]+)?$/) return 0
        return 1
      }
      function tokenize(s, arr,    nt, len, pos, ch, q, tok) {
        nt = 0; len = length(s); pos = 1
        while (pos <= len) {
          while (pos <= len && substr(s, pos, 1) ~ /[[:space:]]/) pos++
          if (pos > len || substr(s, pos, 1) == "#") break
          tok = ""; q = ""
          while (pos <= len) {
            ch = substr(s, pos, 1)
            if (q != "") {
              if (ch == q) { q = ""; pos++; continue }
              tok = tok ch; pos++
            } else if (ch == "'"'"'" || ch == "\"") {
              q = ch; pos++
            } else if (ch ~ /[[:space:]]/) {
              break
            } else {
              tok = tok ch; pos++
            }
          }
          nt++; arr[nt] = tok
        }
        return nt
      }
      function emit_fam(rf, act, allow_ok, port_hit, src_out, is_f2b_ban, is_unk, unk_orig) {
        if (fam != "any" && rf != fam) return
        if (port_hit) {
          if (act == "allow" || act == "limit") {
            if (allow_ok) print rf "\037ALLOW\037any"
          } else if (is_f2b_ban) {
            print rf "\037F2B\037" src_out
          } else {
            print rf "\037DENY\037" src_out
          }
        } else if (is_unk) {
          if (act == "allow" || act == "limit") {
            if (allow_ok) print rf "\037ALLOW_APP\037any\037" unk_orig
          } else if (is_f2b_ban) {
            print rf "\037F2B_APP\037" src_out "\037" unk_orig
          } else {
            print rf "\037DENY_APP\037" src_out "\037" unk_orig
          }
        }
      }
      function is_single_host_src(s) {
        if (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/32)?$/) return 1
        if (s ~ /:/ && s != "::/0" && (s !~ /\// || s ~ /\/128$/)) return 1
        return 0
      }
      {
        orig = trim($0)
        if (tolower(orig) !~ /^ufw[[:space:]]+(allow|limit|deny|reject)[[:space:]]+/) next
        n = tokenize(orig, ot)
        for (k = 1; k <= n; k++) t[k] = tolower(ot[k])
        act = t[2]
        src = ""; dst = ""; proto = ""; port_spec = ""; app_name = ""; app_orig = ""
        src_port_spec = ""; src_app = ""; sec = ""
        has_iface = 0; skip_rule = 0; port_tok_cnt = 0; free_tok = ""; free_orig = ""; is_f2b_comment = 0
        i = 3
        while (i <= n) {
          w = t[i]
          if (w == "comment") {
            cval = ""
            for (cj = i + 1; cj <= n; cj++) cval = (cval == "" ? ot[cj] : cval " " ot[cj])
            if (tolower(trim(cval)) ~ /^by[[:space:]]+fail2ban([[:space:]]|'\''|$)/) is_f2b_comment = 1
            break
          }
          if (w == "out" || w == "route") { skip_rule = 1; break }
          if (w == "in" || w == "log" || w == "log-all") { i++; continue }
          if (w == "on") { has_iface = 1; i += 2; continue }
          if (w == "proto") { proto = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "from") { sec = "from"; src = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "to") { sec = "to"; dst = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "port") {
            if (sec == "from") {
              src_port_spec = (i + 1 <= n ? t[i + 1] : "")
            } else {
              port_spec = (i + 1 <= n ? t[i + 1] : "")
              port_tok_cnt++
            }
            i += 2; continue
          }
          if (w == "app") {
            if (sec == "from") {
              src_app = (i + 1 <= n ? t[i + 1] : "")
            } else {
              app_name = (i + 1 <= n ? t[i + 1] : "")
              app_orig = (i + 1 <= n ? ot[i + 1] : "")
              port_tok_cnt++
            }
            i += 2; continue
          }
          free_tok = (free_tok == "" ? w : free_tok " " w)
          free_orig = (free_orig == "" ? ot[i] : free_orig " " ot[i])
          port_tok_cnt++
          i++
        }
        if (skip_rule) next
        if (proto != "" && proto != "tcp" && proto != "any") next
        applies_v4 = 1; applies_v6 = 1
        if (is_v4_addr(src) || is_v4_addr(dst)) applies_v6 = 0
        if (is_v6_addr(src) || is_v6_addr(dst)) applies_v4 = 0
        src_is_any = (src == "" || src == "any" || src == "anywhere" || src == "0.0.0.0/0" || src == "::/0")
        is_f2b_ban = (is_f2b_comment && (act == "deny" || act == "reject") && is_single_host_src(src)) ? 1 : 0
        dst_is_any = (dst == "" || dst == "any" || dst == "anywhere" || dst == "0.0.0.0/0" || dst == "::/0")
        port_hit = 0; is_unk = 0; unk_orig = ""
        if (port_spec != "") {
          port_hit = port_matches_spec(port_spec, p)
        } else if (app_name != "") {
          is_unk = 1; unk_orig = app_orig
        } else if (port_tok_cnt == 0) {
          port_hit = 1
        } else if (is_port_spec(free_tok)) {
          port_hit = port_matches_spec(free_tok, p)
        } else if (free_tok !~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/ && free_tok != "any" && free_tok != "anywhere") {
          is_unk = 1; unk_orig = free_orig
        } else {
          port_hit = port_matches_spec(free_tok, p)
        }
        allow_ok = (!has_iface && src_is_any && dst_is_any && src_port_spec == "" && src_app == "") ? 1 : 0
        src_unrestricted = (src_port_spec == "" && src_app == "") ? 1 : 0
        src_out = src_is_any ? "any" : src
        if (act == "allow" || act == "limit" || src_unrestricted) {
          if (applies_v4) emit_fam("v4", act, allow_ok, port_hit, src_out, is_f2b_ban, is_unk, unk_orig)
          if (applies_v6) emit_fam("v6", act, allow_ok, port_hit, src_out, is_f2b_ban, is_unk, unk_orig)
        }
      }
    ')"

  [ -n "$events" ] || return 1
  local rapp
  while IFS=$'\037' read -r rfam ract rsrc rapp; do
    [ -n "$rfam" ] || continue
    case "$ract" in
      ALLOW_APP)
        _ufw_app_covers_port "$rapp" "$port" assume_no || continue
        ract="ALLOW"
        ;;
      F2B_APP|DENY_APP)
        _ufw_app_covers_port "$rapp" "$port" || continue
        ract="${ract%_APP}"
        ;;
    esac
    if [ "$ract" = "ALLOW" ]; then
      if [ "$rfam" = "v4" ] && [ "$v4_blocked" -eq 0 ]; then
        v4_allowed=1
      elif [ "$rfam" = "v6" ] && [ "$v6_blocked" -eq 0 ]; then
        v6_allowed=1
      fi
    elif [ "$ract" = "F2B" ]; then
      if [ "$match_any_src" -eq 0 ] && [ -n "$cip" ] && ufw_src_matches_ip "$cip" "$rsrc"; then
        if [ "$rfam" = "v4" ] && [ "$v4_allowed" -eq 0 ]; then
          v4_blocked=1
        elif [ "$rfam" = "v6" ] && [ "$v6_allowed" -eq 0 ]; then
          v6_blocked=1
        fi
      fi
    elif [ "$ract" = "DENY" ]; then
      if [ "$match_any_src" -eq 1 ]; then
        if [ "$rsrc" != "any" ]; then
          if [ "$rfam" = "v4" ] && [ "$v4_allowed" -eq 0 ]; then
            v4_blocked=1
          elif [ "$rfam" = "v6" ] && [ "$v6_allowed" -eq 0 ]; then
            v6_blocked=1
          fi
        fi
      elif ufw_src_matches_ip "$cip" "$rsrc"; then
        if [ "$rfam" = "v4" ] && [ "$v4_allowed" -eq 0 ]; then
          v4_blocked=1
        elif [ "$rfam" = "v6" ] && [ "$v6_allowed" -eq 0 ]; then
          v6_blocked=1
        fi
      fi
    fi
  done <<< "$events"

  case "$family" in
    v4) [ "$v4_blocked" -eq 1 ] ;;
    v6) [ "$v6_blocked" -eq 1 ] ;;
    *)  [ "$v4_blocked" -eq 1 ] || [ "$v6_blocked" -eq 1 ] ;;
  esac
}

_ufw_inactive_first_blocking_num() {
  local port="$1" family="${2:-v4}" cip=""
  command -v python3 >/dev/null 2>&1 || return 1
  [ -r "${UFW_CONF_DIR}/user.rules" ] || return 1
  if [ "$family" = "v6" ] && [ ! -r "${UFW_CONF_DIR}/user6.rules" ]; then
    return 1
  fi
  cip="$(detect_ssh_client_ip)"
  python3 - "$port" "$family" "$cip" "${UFW_CONF_DIR}/user.rules" "${UFW_CONF_DIR}/user6.rules" << 'PY' 2>/dev/null
import ipaddress, re, sys

port = int(sys.argv[1])
fam = sys.argv[2]
cip = sys.argv[3]
r4_path, r6_path = sys.argv[4], sys.argv[5]

def parse_tuples(path):
    rules = []
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        for raw in f:
            line = raw
            comment_txt = ""
            if " comment=" in raw:
                line, chex = raw.split(" comment=", 1)
                try:
                    comment_txt = bytes.fromhex(chex.strip()).decode("utf-8", errors="ignore")
                except ValueError:
                    comment_txt = ""
            if not re.match(r"^### tuple ###\s*", line):
                continue
            tupl = re.sub(r"^### tuple ###\s*", "", line).strip()
            tmp = re.split(r"\s+", tupl)
            if len(tmp) < 6 or len(tmp) > 9:
                continue
            rules.append((tmp, comment_txt))
    return rules

def port_matches(spec, tp):
    sp = spec.lower().strip()
    if sp in ("", "any", "anywhere"):
        return True
    for seg in sp.split("|"):
        seg = seg.strip()
        if not seg:
            continue
        if re.search(r"(^|/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$", seg):
            continue
        seg = re.sub(r"/tcp$", "", seg)
        if seg in ("", "any", "anywhere"):
            return True
        for part in seg.split(","):
            part = part.strip()
            if part.isdigit() and int(part) == tp:
                return True
            if ":" in part:
                a, b = part.split(":", 1)
                if a.isdigit() and b.isdigit() and int(a) <= tp <= int(b):
                    return True
    return False

def src_matches(client_ip, rsrc):
    sl = rsrc.lower()
    if sl in ("", "any", "anywhere"):
        return True
    if not client_ip:
        return False
    ip_base, ip_zone = (client_ip.split("%", 1) if "%" in client_ip else (client_ip, ""))
    if "/" in rsrc:
        addr_part, pfx = rsrc.split("/", 1)
        if "%" in addr_part:
            pat_addr, pat_zone = addr_part.split("%", 1)
            pat_base = f"{pat_addr}/{pfx}"
        else:
            pat_base, pat_zone = rsrc, ""
    elif "%" in rsrc:
        pat_base, pat_zone = rsrc.split("%", 1)
    else:
        pat_base, pat_zone = rsrc, ""
    if pat_zone and ip_zone and ip_zone != pat_zone:
        return False
    if ip_base == pat_base:
        return True
    try:
        raw_addr = ipaddress.ip_address(ip_base)
        addr = getattr(raw_addr, "ipv4_mapped", None) or raw_addr
        net = ipaddress.ip_network(pat_base, strict=False)
    except (ValueError, TypeError):
        return True
    # Linux iptables/ip6tables never match IPv4 packets against IPv6 CIDRs
    return (addr.version == net.version and addr in net)

r4 = parse_tuples(r4_path)
if fam == "v6":
    target_rules = parse_tuples(r6_path)
    r4_seen = {}
    offset = 0
    for tmp, _ in r4:
        dapp = tmp[6] if len(tmp) >= 8 else "-"
        sapp = tmp[7] if len(tmp) >= 8 else "-"
        ifstr = tmp[8] if len(tmp) == 9 else (tmp[6] if len(tmp) == 7 else "in")
        if dapp != "-" or sapp != "-":
            # UFW 0.36.x UFWRule.get_app_tuple() omits action/proto/logtype; keep exact parity for frontend.py insert bounds/v6 offsets
            ak = (
                (dapp if dapp != "-" else tmp[2].lower()),
                tmp[3].lower(),
                (sapp if sapp != "-" else tmp[4].lower()),
                tmp[5].lower(),
                ifstr,
            )
            if ak not in r4_seen:
                offset += 1
                r4_seen[ak] = offset
        else:
            offset += 1
else:
    target_rules = r4
    offset = 0

def is_single_host_src(rsrc):
    sl = rsrc.lower()
    if sl in ("", "any", "anywhere", "0.0.0.0/0", "::/0"):
        return False
    try:
        net = ipaddress.ip_network(rsrc, strict=False)
        return net.prefixlen == net.max_prefixlen
    except (ValueError, TypeError):
        return False

blk_idx = None
seen_scoped_allow = None
unsafe_after_blk = False
seen_app_tuples = {}
first_raw = {}
pre_sens_raws = []
blk_raw = None
blk_ins_raw = None
blk_dedup = None
raw_idx = 0
count = 0
for tmp, comment_txt in target_rules:
    raw_idx += 1
    action_raw = tmp[0].lower()
    proto = tmp[1].lower()
    dport = tmp[2].lower()
    dst = tmp[3].lower()
    sport = tmp[4].lower()
    src = tmp[5]
    dapp = tmp[6] if len(tmp) >= 8 else "-"
    sapp = tmp[7] if len(tmp) >= 8 else "-"
    ifstr = tmp[8] if len(tmp) == 9 else (tmp[6] if len(tmp) == 7 else "in")
    if dapp != "-" or sapp != "-":
        # UFW 0.36.x UFWRule.get_app_tuple() omits action/proto/logtype; keep exact parity for frontend.py insert bounds/v6 offsets
        ak = (
            (dapp if dapp != "-" else dport),
            dst,
            (sapp if sapp != "-" else sport),
            src.lower(),
            ifstr,
        )
        if ak in seen_app_tuples:
            idx = seen_app_tuples[ak]
            ins_raw = first_raw[ak]
        else:
            count += 1
            seen_app_tuples[ak] = count
            first_raw[ak] = raw_idx
            idx = count
            ins_raw = raw_idx
    else:
        count += 1
        idx = count
        ins_raw = raw_idx
    if ":" in action_raw:
        continue
    action = re.sub(r"_log(-all)?$", "", action_raw)
    has_iface = False
    iface_name = ""
    if len(tmp) in (7, 9):
        d = tmp[-1].lower()
        if d.startswith("out") or d.startswith("fwd") or "!" in d:
            continue
        if "_" in d:
            has_iface = True
            iface_name = d.split("_", 1)[1]
    is_lo_only = (iface_name == "lo")
    if proto not in ("any", "tcp"):
        continue
    src_is_any = src.lower() in ("", "any", "anywhere", "0.0.0.0/0", "::/0")
    is_f2b_ban = bool(comment_txt and action in ("deny", "reject") and is_single_host_src(src) and re.match(r"^\s*by\s+fail2ban(?:\s|$)", comment_txt, re.I))
    dst_any = dst in ("", "any", "anywhere", "0.0.0.0/0", "::/0")
    has_explicit_port = dport not in ("", "any", "anywhere", "any/tcp", "anywhere/tcp") or dapp != "-"
    is_blanket_lo = (is_lo_only and not has_explicit_port and dst_any and src_is_any and sport in ("", "any") and sapp == "-")
    if action == "allow":
        if not has_iface and dst_any and src_is_any and sport == "any" and sapp == "-" and port_matches(dport, port):
            if blk_idx is None:
                sys.exit(1)
            break
        elif port_matches(dport, port):
            if blk_idx is None:
                if not is_blanket_lo:
                    if seen_scoped_allow is None:
                        seen_scoped_allow = offset + idx
                    pre_sens_raws.append(raw_idx)
            else:
                unsafe_after_blk = True
    elif action == "limit":
        if not has_iface and dst_any and src_is_any and sport == "any" and sapp == "-" and port_matches(dport, port):
            if blk_idx is None:
                sys.exit(1)
            unsafe_after_blk = True
        elif port_matches(dport, port):
            if blk_idx is None:
                if seen_scoped_allow is None:
                    seen_scoped_allow = offset + idx
                pre_sens_raws.append(raw_idx)
            else:
                unsafe_after_blk = True
    elif action in ("deny", "reject"):
        if port_matches(dport, port):
            if has_iface or not dst_any:
                if blk_idx is None:
                    print(f"UNSAFE_SCOPED:{offset + idx}")
                    sys.exit(2)
                unsafe_after_blk = True
            elif sport != "any" or sapp != "-":
                if blk_idx is not None:
                    unsafe_after_blk = True
                else:
                    pre_sens_raws.append(raw_idx)
            elif is_f2b_ban:
                if blk_idx is None and cip and src_matches(cip, src):
                    print(f"SELF_F2B:{offset + idx}")
                    sys.exit(3)
                if blk_idx is not None:
                    unsafe_after_blk = True
                else:
                    pre_sens_raws.append(raw_idx)
            elif not src_is_any:
                if blk_idx is None and cip and src_matches(cip, src):
                    print(f"SELF_DENY:{offset + idx}")
                    sys.exit(3)
                if blk_idx is not None:
                    unsafe_after_blk = True
                else:
                    pre_sens_raws.append(raw_idx)
            else:
                if blk_idx is None:
                    if seen_scoped_allow is not None:
                        print(f"UNSAFE_SCOPED_ALLOW:{seen_scoped_allow}")
                        sys.exit(2)
                    blk_idx = offset + idx
                    blk_raw = raw_idx
                    blk_ins_raw = ins_raw
                    blk_dedup = idx
if blk_idx is not None:
    if unsafe_after_blk:
        print(f"UNSAFE_PRECEDING:{blk_idx}")
        sys.exit(2)
    actual_ins_raw = blk_ins_raw if blk_ins_raw <= count else blk_dedup
    if any(actual_ins_raw <= sr < blk_raw for sr in pre_sens_raws):
        print(f"UNSAFE_PRECEDING:{blk_idx}")
        sys.exit(2)
    print(offset + actual_ins_raw)
    sys.exit(0)
sys.exit(1)
PY
}

_ufw_stage_files() {
  local stage_dir="$1" st_f st_k
  local -a targets=("${UFW_CONF_DIR}/user.rules" "${UFW_CONF_DIR}/user6.rules" "$UFW_DEFAULT_CONF" "${UFW_CONF_DIR}/ufw.conf")
  [ -n "$stage_dir" ] && [ -d "$stage_dir" ] || return 1
  for st_f in "${targets[@]}"; do
    st_k="${st_f//\//_}"
    if [ -f "$st_f" ] || [ -L "$st_f" ]; then
      cp -a "$st_f" "${stage_dir}/${st_k}" || return 1
    else
      : > "${stage_dir}/${st_k}.absent" || return 1
    fi
  done
  return 0
}

_ufw_restore_staged_files() {
  local stage_dir="$1" reload_if_active="${2:-0}" st_f st_k ok_all=1
  local -a targets=("${UFW_CONF_DIR}/user.rules" "${UFW_CONF_DIR}/user6.rules" "$UFW_DEFAULT_CONF" "${UFW_CONF_DIR}/ufw.conf")
  [ -n "$stage_dir" ] && [ -d "$stage_dir" ] || return 1
  for st_f in "${targets[@]}"; do
    st_k="${st_f//\//_}"
    if [ -f "${stage_dir}/${st_k}" ] || [ -L "${stage_dir}/${st_k}" ]; then
      restore_file_atomic "${stage_dir}/${st_k}" "$st_f" 2>/dev/null || { warn "还原 ${st_f} 失败"; ok_all=0; }
    elif [ -f "${stage_dir}/${st_k}.absent" ]; then
      if ! rm -f "$st_f" 2>/dev/null; then
        warn "移除暂存前不存在的 ${st_f} 失败"
        ok_all=0
      fi
    fi
  done
  if [ "$reload_if_active" -eq 1 ]; then
    ufw reload >/dev/null 2>&1 || { warn "重载 UFW 规则失败，请手动执行 ufw reload 并核对 ufw status numbered"; ok_all=0; }
  fi
  [ "$ok_all" -eq 1 ]
}

_ufw_insert_or_update_allow() {
  local port="$1" fam="$2" src_cidr="0.0.0.0/0" blk="" blk_rc=0
  [ "$fam" = "v6" ] && src_cidr="::/0"
  if ufw_is_active; then
    blk="$(_ufw_first_blocking_num "$port" "$fam")" || blk_rc=$?
    if [ "$blk_rc" -eq 2 ]; then
      if [[ "$blk" == UNSAFE_SCOPED:* ]]; then
        warn "检测到 UFW 规则 [#${blk#UNSAFE_SCOPED:}] 含网卡（on <iface>）或目标 IP 限制并拒绝 ${port}/tcp（${fam}）；直接前置放行 ${src_cidr} 会绕过该作用域限制，已中止操作（请手动核对 ufw status numbered）"
      elif [[ "$blk" == UNSAFE_SCOPED_ALLOW:* ]]; then
        warn "检测到 UFW 规则 [#${blk#UNSAFE_SCOPED_ALLOW:}] 已存在带来源/网卡/目标 IP 限制的 ${port}/tcp（${fam}）放行规则；已拒绝自动扩宽为 ${src_cidr}，请手动确认"
      else
        warn "检测到 UFW 规则 [#${blk#UNSAFE_PRECEDING:}] 阻挡 ${port}/tcp（${fam}）且其下方存在 Fail2ban 封禁、来源/网卡/目标限制拒绝、应用规则或 LIMIT 限速规则；直接前置放行 ${src_cidr} 会绕过既有规则，已中止操作（请先删除或调整规则 #${blk#UNSAFE_PRECEDING:} 后重试）"
      fi
      return 1
    elif [ "$blk_rc" -eq 3 ]; then
      if [[ "$blk" == SELF_DENY:* ]]; then
        warn "检测到 UFW 规则 [#${blk#SELF_DENY:}] 中存在匹配当前 SSH 来源 IP 的手动拒绝/黑名单规则，为防绕过封禁已中止前置放行 ${src_cidr}（请先确认并调整该规则后重试）"
      else
        warn "检测到 UFW 规则 [#${blk#SELF_F2B:}] 中存在匹配当前 SSH 来源 IP 的 Fail2ban 封禁规则，为防断连或绕过封禁已中止操作（请先解除当前 IP 封禁后重试）"
      fi
      return 1
    fi
    [[ "$blk" =~ ^[1-9][0-9]*$ ]] || return 1
    _ufw_did_mutate=1
    _UFW_ALLOW_MUTATED=1
    ufw insert "$blk" allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || return 1
    if ufw_has_blocking_rule "$port" "$fam"; then
      ufw delete allow proto tcp from "$src_cidr" to any port "$port" >/dev/null 2>&1 || true
      blk_rc=0; blk="$(_ufw_first_blocking_num "$port" "$fam")" || blk_rc=$?
      if [ "$blk_rc" -ne 0 ] || [[ ! "$blk" =~ ^[1-9][0-9]*$ ]]; then
        warn "重算 UFW 插入位置失败（${blk:-none}），已中止以免绕过既有封禁或限速规则"
        return 1
      fi
      ufw insert "$blk" allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || return 1
      ufw_has_blocking_rule "$port" "$fam" && return 1
    fi
    return 0
  fi

  blk_rc=0; blk="$(_ufw_inactive_first_blocking_num "$port" "$fam")" || blk_rc=$?
  if [ "$blk_rc" -eq 2 ]; then
    if [[ "$blk" == UNSAFE_SCOPED:* ]]; then
      warn "检测到 UFW 离线规则 [#${blk#UNSAFE_SCOPED:}] 含网卡（on <iface>）或目标 IP 限制并拒绝 ${port}/tcp（${fam}）；直接前置放行 ${src_cidr} 会绕过该作用域限制，已中止操作（请手动核对规则）"
    elif [[ "$blk" == UNSAFE_SCOPED_ALLOW:* ]]; then
      warn "检测到 UFW 离线规则 [#${blk#UNSAFE_SCOPED_ALLOW:}] 已存在带来源/网卡/目标 IP 限制的 ${port}/tcp（${fam}）放行规则；已拒绝自动扩宽为 ${src_cidr}，请手动确认"
    else
      warn "检测到 UFW 离线规则 [#${blk#UNSAFE_PRECEDING:}] 阻挡 ${port}/tcp（${fam}）且其下方存在 Fail2ban 封禁、来源/网卡/目标限制拒绝或 LIMIT 限速规则；直接前置放行 ${src_cidr} 会绕过既有规则，已中止操作（请先删除或调整该规则后重试）"
    fi
    return 1
  elif [ "$blk_rc" -eq 3 ]; then
    if [[ "$blk" == SELF_DENY:* ]]; then
      warn "检测到 UFW 离线规则 [#${blk#SELF_DENY:}] 中存在匹配当前 SSH 来源 IP 的手动拒绝/黑名单规则，为防绕过封禁已中止前置放行 ${src_cidr}（请先确认并调整该规则后重试）"
    else
      warn "检测到 UFW 离线规则 [#${blk#SELF_F2B:}] 中存在匹配当前 SSH 来源 IP 的 Fail2ban 封禁规则，为防断连或绕过封禁已中止操作（请先解除当前 IP 封禁后重试）"
    fi
    return 1
  fi
  if [ "$blk_rc" -eq 0 ] && [[ "$blk" =~ ^[1-9][0-9]*$ ]]; then
    _ufw_did_mutate=1
    _UFW_ALLOW_MUTATED=1
    ufw insert "$blk" allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || return 1
    if ufw_has_blocking_rule "$port" "$fam"; then
      ufw delete allow proto tcp from "$src_cidr" to any port "$port" >/dev/null 2>&1 || true
      blk_rc=0; blk="$(_ufw_inactive_first_blocking_num "$port" "$fam")" || blk_rc=$?
      if [ "$blk_rc" -ne 0 ] || [[ ! "$blk" =~ ^[1-9][0-9]*$ ]]; then
        warn "重算 UFW 离线插入位置失败（${blk:-none}），已中止以免绕过既有封禁或限速规则"
        return 1
      fi
      ufw insert "$blk" allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || return 1
      ufw_has_blocking_rule "$port" "$fam" && return 1
    fi
    return 0
  fi

  local ufw_added=""
  ufw_added="$(LC_ALL=C ufw show added 2>/dev/null || true)"
  if LC_ALL=C awk '
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function tokenize(s, arr,    nt, len, pos, ch, q, tok) {
      nt = 0; len = length(s); pos = 1
      while (pos <= len) {
        while (pos <= len && substr(s, pos, 1) ~ /[[:space:]]/) pos++
        if (pos > len || substr(s, pos, 1) == "#") break
        tok = ""; q = ""
        while (pos <= len) {
          ch = substr(s, pos, 1)
          if (q != "") {
            if (ch == q) { q = ""; pos++; continue }
            tok = tok ch; pos++
          } else if (ch == "'"'"'" || ch == "\"") {
            q = ch; pos++
          } else if (ch ~ /[[:space:]]/) {
            break
          } else {
            tok = tok ch; pos++
          }
        }
        nt++; arr[nt] = tok
      }
      return nt
    }
    BEGIN { hit = 0 }
    {
      orig = trim($0)
      if (tolower(orig) !~ /^ufw[[:space:]]+/) next
      n = tokenize(orig, ot)
      if (n < 2) next
      for (k = 1; k <= n; k++) t[k] = tolower(ot[k])
      act = t[2]
      i = 3
      if (act == "route" && n >= 3) { act = t[3]; i = 4 }
      if (act == "limit") { hit = 1; next }
      if (act != "allow" && act != "deny" && act != "reject") next
      sec = ""; src = ""; dst = ""; has_iface = 0; src_restricted = 0
      while (i <= n) {
        w = t[i]
        if (w == "comment") {
          cval = ""
          for (cj = i + 1; cj <= n; cj++) cval = (cval == "" ? ot[cj] : cval " " ot[cj])
          if (tolower(trim(cval)) ~ /^by[[:space:]]+fail2ban([[:space:]]|'\''|$)/) {
            hit = 1
          }
          break
        }
        if (w == "in" || w == "out" || w == "log" || w == "log-all") { i++; continue }
        if (w == "proto") { i += 2; continue }
        if (w == "on") { has_iface = 1; i += 2; continue }
        if (w == "from") { sec = "from"; src = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
        if (w == "to") { sec = "to"; dst = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
        if (w == "port" || w == "app") {
          if (sec == "from") src_restricted = 1
          i += 2; continue
        }
        i++
      }
      src_non_any = (src != "" && src != "any" && src != "anywhere" && src != "0.0.0.0/0" && src != "::/0") ? 1 : 0
      dst_non_any = (dst != "" && dst != "any" && dst != "anywhere" && dst != "0.0.0.0/0" && dst != "::/0") ? 1 : 0
      if (has_iface || src_restricted || src_non_any || dst_non_any) {
        hit = 1
      }
    }
    END { exit !hit }
  ' <<< "$ufw_added"; then
    warn "未能解析 UFW 离线规则编号，且检测到既有 Fail2ban 封禁、来源/网卡/目标限制规则、作用域放行或 LIMIT 限速规则；为防 prepend 置顶放行绕过或扩宽既有规则，已中止操作（请检查 ufw show added 或手动放行后重试）"
    return 1
  fi

  if [ "$fam" = "v6" ]; then
    warn "未能解析 UFW 离线 IPv6 规则编号，已使用 prepend 置顶放行 ${port}/tcp（如存在既有 Fail2ban/黑名单规则请手动检查顺序）"
    _ufw_did_mutate=1
    _UFW_ALLOW_MUTATED=1
    ufw prepend allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || return 1
    if ufw_has_blocking_rule "$port" "$fam"; then
      ufw delete allow proto tcp from "$src_cidr" to any port "$port" >/dev/null 2>&1 || true
      ufw prepend allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || return 1
      ufw_has_blocking_rule "$port" "$fam" && return 1
    fi
  else
    warn "未能解析 UFW 离线规则编号，已使用 prepend 置顶放行 ${port}/tcp（如存在既有 Fail2ban/黑名单规则请手动检查顺序）"
    _ufw_did_mutate=1
    _UFW_ALLOW_MUTATED=1
    ufw prepend allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 \
      || ufw insert 1 allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 \
      || return 1
    if ufw_has_blocking_rule "$port" "$fam"; then
      ufw delete allow proto tcp from "$src_cidr" to any port "$port" >/dev/null 2>&1 || true
      ufw prepend allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 \
        || ufw insert 1 allow proto tcp from "$src_cidr" to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 \
        || return 1
      ufw_has_blocking_rule "$port" "$fam" && return 1
    fi
  fi
  return 0
}

ufw_allow_ssh_port() {
  local port="$1" scope="${2:-both}" need_v4_pre=0 need_v6_pre=0
  local u_stage="" was_active=0 _ufw_did_mutate=0
  _UFW_ALLOW_MUTATED=0
  if [ "$scope" != "v6" ]; then
    ufw_has_blocking_rule "$port" v4 && need_v4_pre=1
  fi
  if [ "$scope" != "v4" ] && ufw_ipv6_enabled; then
    ufw_has_blocking_rule "$port" v6 && need_v6_pre=1
  fi
  if [ -z "$(detect_ssh_client_ip)" ]; then
    if { [ "$scope" != "v6" ] && [ "$need_v4_pre" -eq 0 ] && ufw_has_blocking_rule "$port" v4 1; } \
      || { [ "$scope" != "v4" ] && ufw_ipv6_enabled && [ "$need_v6_pre" -eq 0 ] && ufw_has_blocking_rule "$port" v6 1; }; then
      warn "未检测到当前 SSH 客户端来源 IP（如通过 sudo -i 或控制台执行），且 UFW 存在按来源 IP/网段限制的拒绝规则，请保持当前窗口并在退出前核对 ufw status numbered"
    fi
  fi
  ufw_is_active && was_active=1
  u_stage="$(mktemp -d)" || return 1
  _UFW_ALLOW_STAGE_DIR="$u_stage"
  if ! _ufw_stage_files "$u_stage"; then
    rm -rf "$u_stage"
    _UFW_ALLOW_STAGE_DIR=""
    return 1
  fi
  if [ "$scope" = "both" ] && [ "$need_v4_pre" -eq 0 ] && [ "$need_v6_pre" -eq 0 ]; then
    _ufw_did_mutate=1
    _UFW_ALLOW_MUTATED=1
    if ! ufw allow "${port}/tcp" comment 'Foxvps SSH' >/dev/null; then
      if _ufw_restore_staged_files "$u_stage" "$was_active"; then
        _UFW_ALLOW_MUTATED=0
      fi
      rm -rf "$u_stage"
      _UFW_ALLOW_STAGE_DIR=""
      return 1
    fi
    rm -rf "$u_stage"
    _UFW_ALLOW_STAGE_DIR=""
    return 0
  fi

  if [ "$scope" != "v6" ]; then
    local v4_ok=1
    if [ "$need_v4_pre" -eq 1 ]; then
      _ufw_insert_or_update_allow "$port" v4 || v4_ok=0
    else
      _ufw_did_mutate=1
      _UFW_ALLOW_MUTATED=1
      ufw allow proto tcp from 0.0.0.0/0 to any port "$port" comment 'Foxvps SSH' >/dev/null || v4_ok=0
    fi
    if [ "$v4_ok" -eq 0 ]; then
      if [ "$_ufw_did_mutate" -eq 1 ] && _ufw_restore_staged_files "$u_stage" "$was_active"; then
        _UFW_ALLOW_MUTATED=0
      fi
      rm -rf "$u_stage"
      _UFW_ALLOW_STAGE_DIR=""
      return 1
    fi
  fi

  if [ "$scope" != "v4" ] && ufw_ipv6_enabled; then
    local v6_ok=1
    if [ "$need_v6_pre" -eq 1 ]; then
      _ufw_insert_or_update_allow "$port" v6 || v6_ok=0
    else
      _ufw_did_mutate=1
      _UFW_ALLOW_MUTATED=1
      ufw allow proto tcp from ::/0 to any port "$port" comment 'Foxvps SSH' >/dev/null 2>&1 || v6_ok=0
    fi
    if [ "$v6_ok" -eq 0 ]; then
      if [ "$_ufw_did_mutate" -eq 1 ] && _ufw_restore_staged_files "$u_stage" "$was_active"; then
        _UFW_ALLOW_MUTATED=0
      fi
      rm -rf "$u_stage"
      _UFW_ALLOW_STAGE_DIR=""
      return 1
    fi
  fi
  rm -rf "$u_stage"
  _UFW_ALLOW_STAGE_DIR=""
  return 0
}

_ufw_plan_ssh_port_scope() {
  local port="$1" need_v4=0 need_v6=0 scoped_v4_rc=0 scoped_v6_rc=1 v6_on=0
  local cip="" cip_is_v4=0 cip_is_v6=0 blk_v4=0 blk_v6=0
  cip="$(normalize_client_ip "$(detect_ssh_client_ip)")"
  if [ -n "$cip" ]; then
    if [[ "$cip" == *:* ]]; then cip_is_v6=1; else cip_is_v4=1; fi
  fi
  ufw_has_scoped_allow "$port" v4 || scoped_v4_rc=$?
  if ufw_ipv6_enabled; then
    v6_on=1
    scoped_v6_rc=0
    ufw_has_scoped_allow "$port" v6 || scoped_v6_rc=$?
  fi
  if ! ufw_has_anywhere_allow "$port" v4 || ufw_has_blocking_rule "$port" v4; then
    ufw_has_blocking_rule "$port" v4 && blk_v4=1
    if [ "$scoped_v4_rc" -eq 2 ]; then
      warn "检测到 SSH 端口 ${port}/tcp（IPv4）已存在作用域放行规则但未覆盖当前 SSH 连接，为防断连或自动扩宽已中止操作（请手动核对 ufw status numbered）" >&2
      return 1
    elif [ "$scoped_v4_rc" -eq 0 ]; then
      info "检测到 SSH 端口 ${port}/tcp（IPv4）已存在作用域放行规则，保留现有规则不自动扩宽" >&2
    elif [ "$scoped_v6_rc" -eq 0 ]; then
      if [ "$cip_is_v4" -eq 1 ]; then
        warn "检测到 IPv6 存在作用域 SSH 放行且当前 SSH 连接为 IPv4（无覆盖当前连接的 IPv4 放行规则），为防断连已中止操作（请手动核对 ufw status numbered）" >&2
        return 1
      fi
      if [ "$blk_v4" -eq 1 ]; then
        info "检测到 IPv6 已存在作用域放行且 IPv4 存在显式拒绝规则，保留 IPv4 拒绝限制不自动放行 0.0.0.0/0" >&2
      else
        info "检测到 SSH 端口 ${port}/tcp（IPv6）已存在作用域放行规则，未自动开放 IPv4 0.0.0.0/0" >&2
      fi
    else
      need_v4=1
    fi
  fi
  if [ "$v6_on" -eq 1 ]; then
    if ! ufw_has_anywhere_allow "$port" v6 || ufw_has_blocking_rule "$port" v6; then
      ufw_has_blocking_rule "$port" v6 && blk_v6=1
      if [ "$scoped_v6_rc" -eq 2 ]; then
        warn "检测到 SSH 端口 ${port}/tcp（IPv6）已存在作用域放行规则但未覆盖当前 SSH 连接，为防断连或自动扩宽已中止操作（请手动核对 ufw status numbered）" >&2
        return 1
      elif [ "$scoped_v6_rc" -eq 0 ]; then
        info "检测到 SSH 端口 ${port}/tcp（IPv6）已存在作用域放行规则，保留现有规则不自动扩宽" >&2
      elif [ "$scoped_v4_rc" -eq 0 ]; then
        if [ "$cip_is_v6" -eq 1 ]; then
          warn "检测到 IPv4 存在作用域 SSH 放行且当前 SSH 连接为 IPv6（无覆盖当前连接的 IPv6 放行规则），为防断连已中止操作（请手动核对 ufw status numbered）" >&2
          return 1
        fi
        if [ "$blk_v6" -eq 1 ]; then
          info "检测到 IPv4 已存在作用域放行且 IPv6 存在显式拒绝规则，保留 IPv6 拒绝限制不自动放行 ::/0" >&2
        else
          info "检测到 SSH 端口 ${port}/tcp（IPv4）已存在作用域放行规则，未自动开放 IPv6 ::/0" >&2
        fi
      else
        need_v6=1
      fi
    fi
  fi
  if [ "$need_v4" -eq 1 ] && [ "$need_v6" -eq 1 ]; then
    printf 'both\n'
  elif [ "$need_v4" -eq 1 ]; then
    printf 'v4\n'
  elif [ "$need_v6" -eq 1 ]; then
    printf 'v6\n'
  else
    printf 'SKIP\n'
  fi
  return 0
}

cmd_ufw() {
  need_root; need_apt; take_lock
  local extra_ports="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --ports) [ $# -ge 2 ] || die "$1 需要参数值"; extra_ports="$2"; shift 2 ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ -n "$extra_ports" ]; then
    case "$extra_ports" in
      *$'\n'*|*$'\r'*) die "--ports 不能包含换行符" ;;
    esac
  fi

  command -v ufw >/dev/null 2>&1 || apt_install ufw

  local was_active=0
  ufw_is_active && was_active=1

  local ssh_ports cur_conn_port="" p allowed_ssh=0
  ssh_ports="$(detect_ssh_ports)"
  if [ -n "${SSH_CONNECTION:-}" ]; then
    cur_conn_port="$(awk '{print $4}' <<< "$SSH_CONNECTION" 2>/dev/null || true)"
    if is_valid_port "$cur_conn_port"; then
      ssh_ports="$(printf '%s\n%s\n' "${ssh_ports// /$'\n'}" "$cur_conn_port" | grep -E '^[0-9]+$' | sort -nu | tr '\n' ' ')"
      ssh_ports="${ssh_ports% }"
    fi
  fi

  require_confirm "将先放行 SSH 端口 (${ssh_ports}) 再启用 UFW，是否继续？" y "$yes"
  take_snapshot

  local ufw_stage_tmp="" ufw_mutated=0
  _UFW_ALLOW_MUTATED=0
  _UFW_ALLOW_STAGE_DIR=""
  ufw_stage_tmp="$(mktemp -d)" || { cleanup_snapshot_if_idle; die "创建 UFW 回滚临时目录失败"; }
  if ! _ufw_stage_files "$ufw_stage_tmp"; then
    rm -rf "$ufw_stage_tmp"
    cleanup_snapshot_if_idle
    die "暂存 UFW 配置文件失败，已中止"
  fi

  _rollback_cmd_ufw_attempt() {
    local rb_ok=1
    if [ -n "${_UFW_ALLOW_STAGE_DIR:-}" ]; then
      rm -rf "$_UFW_ALLOW_STAGE_DIR"
      _UFW_ALLOW_STAGE_DIR=""
    fi
    if { [ "${ufw_mutated:-0}" -eq 1 ] || [ "${_UFW_ALLOW_MUTATED:-0}" -eq 1 ]; } && [ -n "${ufw_stage_tmp:-}" ] && [ -d "${ufw_stage_tmp:-}" ]; then
      if [ "$was_active" -eq 0 ]; then
        if ufw_is_active; then
          if ! ufw --force disable >/dev/null 2>&1; then
            warn "回滚停用 UFW 失败（内核规则可能仍生效），未覆盖 ${UFW_CONF_DIR}/ufw.conf 并保留暂存目录（${ufw_stage_tmp}）"
            rb_ok=0
          fi
        fi
        if [ "$rb_ok" -eq 1 ]; then
          if ! _ufw_restore_staged_files "$ufw_stage_tmp" 0; then
            warn "还原 UFW 暂存配置失败，已保留暂存目录（${ufw_stage_tmp}）以便手动恢复"
            rb_ok=0
          fi
        fi
      else
        if ! _ufw_restore_staged_files "$ufw_stage_tmp" 1; then
          warn "还原 UFW 暂存配置失败，已保留暂存目录（${ufw_stage_tmp}）以便手动恢复"
          rb_ok=0
        fi
      fi
    fi
    _UFW_ALLOW_MUTATED=0
    if [ "$rb_ok" -eq 1 ]; then
      [ -n "${ufw_stage_tmp:-}" ] && rm -rf "$ufw_stage_tmp"
      cleanup_snapshot_if_idle
    fi
    [ "$rb_ok" -eq 1 ]
  }
  trap 'trap "" INT TERM; _rollback_cmd_ufw_attempt; unset -f _rollback_cmd_ufw_attempt; exit 130' INT
  trap 'trap "" INT TERM; _rollback_cmd_ufw_attempt; unset -f _rollback_cmd_ufw_attempt; exit 143' TERM

  local p_scope="" rb_msg=""
  for p in $ssh_ports; do
    if is_valid_port "$p"; then
      p_scope=""
      if ! p_scope="$(_ufw_plan_ssh_port_scope "$p")"; then
        rb_msg="已回滚本次 UFW 改动"
        trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
        die "检测到 SSH 端口 ${p}/tcp 的跨族或作用域防火墙冲突，已中止启用（${rb_msg}）"
      fi
      if [ "$p_scope" != "SKIP" ]; then
        if ! ufw_allow_ssh_port "$p" "$p_scope"; then
          rb_msg="已回滚本次 UFW 改动"
          trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
          die "UFW 放行 SSH 端口 ${p} 失败，已中止启用（${rb_msg}）"
        fi
        ufw_mutated=1
      fi
      allowed_ssh=$(( allowed_ssh + 1 ))
    fi
  done
  if [ "$allowed_ssh" -lt 1 ]; then
    rb_msg="已回滚本次 UFW 改动"
    trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
    die "未能放行任何有效 SSH 端口，已中止启用 UFW（${rb_msg}）"
  fi
  ufw_mutated=1
  if ! ufw default deny incoming >/dev/null; then
    rb_msg="已回滚本次 UFW 改动"
    trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
    die "设置 UFW 默认入站策略失败（${rb_msg}）"
  fi
  if ! ufw default allow outgoing >/dev/null; then
    rb_msg="已回滚本次 UFW 改动"
    trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
    die "设置 UFW 默认出站策略失败（${rb_msg}）"
  fi

  if [ -n "$extra_ports" ]; then
    local -a port_list=()
    local cust_spec=""
    IFS=',' read -r -a port_list <<< "$extra_ports"
    for p in "${port_list[@]}"; do
      p="${p#"${p%%[![:space:]]*}"}"
      p="${p%"${p##*[![:space:]]}"}"
      [ -n "$p" ] || continue
      cust_spec=""
      if [[ "$p" =~ ^[0-9]+$ ]] && is_valid_port "$p"; then
        cust_spec="$(( 10#$p ))/tcp"
      elif [[ "$p" =~ ^([0-9]+)/(tcp|udp)$ ]] && is_valid_port "${BASH_REMATCH[1]}"; then
        cust_spec="$(( 10#${BASH_REMATCH[1]} ))/${BASH_REMATCH[2]}"
      else
        warn "跳过无效端口格式: ${p}"
        continue
      fi
      ufw_mutated=1
      if ! ufw allow "$cust_spec" comment 'Foxvps Custom' >/dev/null; then
        warn "放行端口失败: ${cust_spec}"
      fi
    done
  fi

  local ipv6_disabled_mismatch=0
  if [ ! -d /proc/sys/net/ipv6 ] && [ -r "$UFW_DEFAULT_CONF" ] && ! _ufw_default_ipv6_is_no; then
    ipv6_disabled_mismatch=1
    warn "检测到内核已禁用 IPv6（缺少 /proc/sys/net/ipv6），但 ${UFW_DEFAULT_CONF} 未设置 IPV6=no；若启用失败请先改为 IPV6=no 后重试"
  fi
  ufw_mutated=1
  if ! ufw --force enable >/dev/null; then
    rb_msg="已回滚本次 UFW 改动"
    trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
    if [ "$ipv6_disabled_mismatch" -eq 1 ]; then
      die "UFW 启用失败（内核已禁用 IPv6，请先将 ${UFW_DEFAULT_CONF} 中的 IPV6 改为 no 后重试；${rb_msg}）"
    fi
    die "UFW 启用失败（${rb_msg}）"
  fi
  if [ "$was_active" -eq 0 ]; then
    if ! { mkdir -p "$STATE_DIR" && : > "$UFW_OWNED"; }; then
      rb_msg="已回滚本次 UFW 改动"
      trap "" INT TERM; _rollback_cmd_ufw_attempt || rb_msg="回滚未完全成功，请按上方提示检查 UFW 状态"; unset -f _rollback_cmd_ufw_attempt; trap - INT TERM
      die "写入归属标记 ${UFW_OWNED} 失败（${rb_msg}）"
    fi
  fi
  trap 'rm -rf "${ufw_stage_tmp:-}"; exit 130' INT
  trap 'rm -rf "${ufw_stage_tmp:-}"; exit 143' TERM
  unset -f _rollback_cmd_ufw_attempt
  [ -n "$ufw_stage_tmp" ] && rm -rf "$ufw_stage_tmp"
  trap - INT TERM
  ok "UFW 已启用（SSH 端口 ${ssh_ports} 已放行；云后台安全组需同步放行）"
  ufw status
}

# ── 6. ssh-port（兼容 Ubuntu 24.04/26.04 ssh.socket 与 Debian ssh/sshd）─────
_use_ssh_socket() {
  systemctl is-active --quiet ssh.socket 2>/dev/null \
    || { systemctl is-failed --quiet ssh.socket 2>/dev/null \
         && ! systemctl is-active --quiet ssh.service 2>/dev/null \
         && ! systemctl is-active --quiet sshd.service 2>/dev/null; }
}

restart_ssh_daemon() {
  local prefer_sock="${1:-0}"
  systemctl daemon-reload 9>&-
  if [ "$prefer_sock" -eq 1 ] || _use_ssh_socket; then
    systemctl reset-failed ssh.socket 9>&- 2>/dev/null || true
    systemctl stop ssh.service 9>&- 2>/dev/null || true
    systemctl restart ssh.socket 9>&-
  else
    systemctl restart ssh 9>&- 2>/dev/null || systemctl restart sshd 9>&- 2>/dev/null
  fi
}

_ssh_socket_listens_port() {
  local port="$1" req_v4="${2:-0}" sock_cur="" cur_bv6="" sys_v6only="0" v6_is_only=0
  local sline stok stok_l sp="" has_any=0 has_v4=0
  local -a sock_toks=()
  sock_cur="$(LC_ALL=C systemctl show -p Listen --value ssh.socket 2>/dev/null || true)"
  [ -n "$sock_cur" ] || return 1
  cur_bv6="$(LC_ALL=C systemctl show -p BindIPv6Only --value ssh.socket 2>/dev/null || true)"
  [ -r /proc/sys/net/ipv6/bindv6only ] && sys_v6only="$(tr -d '[:space:]' < /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
  if [ "$cur_bv6" = "ipv6-only" ] || { [ "$cur_bv6" != "both" ] && [ "$sys_v6only" = "1" ]; }; then
    v6_is_only=1
  fi
  while IFS= read -r sline || [ -n "$sline" ]; do
    [ -n "$sline" ] || continue
    read -r -a sock_toks <<< "$sline"
    for stok in "${sock_toks[@]}"; do
      [[ "$stok" == "("* ]] && continue
      stok_l="$(ascii_lower "$stok")"
      if [[ "$stok_l" =~ ^127\. ]] || [[ "$stok_l" =~ ^\[?::1\]?: ]] || [[ "$stok_l" =~ ^\[?::ffff:127\. ]]; then
        continue
      fi
      sp=""
      if [[ "$stok" =~ ^[0-9]+$ ]]; then
        sp="$(( 10#$stok ))"
        [ "$sp" -eq "$port" ] && { has_any=1; has_v4=1; }
      elif [[ "$stok" =~ ^\*:([0-9]+)$ ]] || [[ "$stok" =~ ^0\.0\.0\.0:([0-9]+)$ ]] || [[ "$stok" =~ ^[^:\[]+:([0-9]+)$ ]]; then
        sp="$(( 10#${BASH_REMATCH[1]} ))"
        [ "$sp" -eq "$port" ] && { has_any=1; has_v4=1; }
      elif [[ "$stok" =~ ^\[::\]:([0-9]+)$ ]]; then
        sp="$(( 10#${BASH_REMATCH[1]} ))"
        if [ "$sp" -eq "$port" ]; then
          has_any=1
          [ "$v6_is_only" -eq 0 ] && has_v4=1
        fi
      elif [[ "$stok" =~ ^\[.+\]:([0-9]+)$ ]]; then
        sp="$(( 10#${BASH_REMATCH[1]} ))"
        [ "$sp" -eq "$port" ] && has_any=1
      fi
    done
  done <<< "$sock_cur"
  if [ "$req_v4" -eq 1 ]; then
    [ "$has_v4" -eq 1 ]
  else
    [ "$has_any" -eq 1 ]
  fi
}

_is_host_big_endian() {
  local elf_hdr="" arch="" bo=""
  if command -v od >/dev/null 2>&1 && [ -r /proc/self/exe ]; then
    elf_hdr="$(LC_ALL=C od -An -tx1 -N6 /proc/self/exe 2>/dev/null | LC_ALL=C tr -d '[:space:]' | LC_ALL=C tr 'A-F' 'a-f' || true)"
    case "$elf_hdr" in
      7f454c46??02) return 0 ;;
      7f454c46??01) return 1 ;;
    esac
  fi
  if command -v dpkg >/dev/null 2>&1; then
    arch="$(LC_ALL=C dpkg --print-architecture 2>/dev/null | LC_ALL=C tr -d '[:space:]' || true)"
    if [ -n "$arch" ]; then
      case "$arch" in
        s390x|s390|powerpc|ppc64|sparc|sparc64|mips|mips64|m68k|hppa) return 0 ;;
        *) return 1 ;;
      esac
    fi
  fi
  if command -v python3 >/dev/null 2>&1; then
    bo="$(LC_ALL=C python3 -c 'import sys; print(sys.byteorder)' 2>/dev/null || true)"
    case "$bo" in
      big) return 0 ;;
      little) return 1 ;;
    esac
  fi
  if command -v lscpu >/dev/null 2>&1; then
    bo="$(LC_ALL=C lscpu 2>/dev/null | LC_ALL=C awk -F: 'tolower($1) ~ /byte order/{print tolower($2); exit}' || true)"
    case "$bo" in
      *big*) return 0 ;;
      *little*) return 1 ;;
    esac
  fi
  case "$(uname -m 2>/dev/null || true)" in
    s390x|s390|ppc|ppc64|sparc*|mips|mips64|m68k|hppa*) return 0 ;;
  esac
  return 1
}

ssh_listening_on_port() {
  local port="$1" need_v4="${2:-0}" bind_v6only_unit="" sys_v6only="0" sock_active=0 sock_dual_ok=0
  local trusted_pids=""
  if systemctl is-active --quiet ssh.socket 2>/dev/null && _ssh_socket_listens_port "$port" 0; then
    sock_active=1
    _ssh_socket_listens_port "$port" 1 && sock_dual_ok=1
    bind_v6only_unit="$(LC_ALL=C systemctl show -p BindIPv6Only --value ssh.socket 2>/dev/null || true)"
  fi
  [ -r /proc/sys/net/ipv6/bindv6only ] && sys_v6only="$(tr -d '[:space:]' < /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
  trusted_pids="$(_ssh_trusted_pids)"
  if command -v ss >/dev/null 2>&1; then
    LC_ALL=C ss -tlnp 2>/dev/null | awk -v p=":${port}" -v need_v4="$need_v4" -v bv6="$bind_v6only_unit" -v sv6="$sys_v6only" -v tpids="$trusted_pids" -v sock_act="$sock_active" -v sock_dual_ok="$sock_dual_ok" '
      {
        addr = $4
        if (addr !~ p"$") next
        if (tolower(addr) ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/) next
        rest = $0
        is_trusted_p1 = 0
        is_trusted_sshd = 0
        while (match(rest, /"[^"]+",pid=[0-9]+/)) {
          tok = substr(rest, RSTART, RLENGTH)
          rest = substr(rest, RSTART + RLENGTH)
          q2 = index(substr(tok, 2), "\"")
          comm = substr(tok, 2, q2 - 1)
          pid = substr(tok, q2 + 7)
          if (sock_act == 1 && pid == "1" && (comm == "systemd" || comm == "init")) is_trusted_p1 = 1
          if (comm == "sshd" && index(tpids, " " pid " ") > 0) is_trusted_sshd = 1
        }
        if (!is_trusted_sshd && !is_trusted_p1) next
        if (addr ~ /^(\[::\]|\*):/) {
          found_v6 = 1
          if (is_trusted_p1 && sock_dual_ok == 1 && (bv6 == "both" || (bv6 != "ipv6-only" && sv6 == "0"))) sock_dual = 1
        } else if (addr ~ /^\[/) {
          found_v6 = 1
        } else {
          found_v4 = 1
        }
      }
      END {
        if (need_v4 == 1) exit !(found_v4 || sock_dual)
        exit !(found_v4 || found_v6)
      }
    '
    return $?
  elif command -v netstat >/dev/null 2>&1; then
    local ns_out=""
    ns_out="$(LC_ALL=C netstat -tlnpW 2>/dev/null)" || ns_out="$(LC_ALL=C netstat -tlnp 2>/dev/null || true)"
    printf '%s\n' "$ns_out" | awk -v p=":${port}" -v need_v4="$need_v4" -v bv6="$bind_v6only_unit" -v sv6="$sys_v6only" -v tpids="$trusted_pids" -v sock_act="$sock_active" -v sock_dual_ok="$sock_dual_ok" '
      $6 == "LISTEN" && $7 ~ /^[0-9]+\// {
        addr = $4
        if (addr !~ p"$") next
        if (tolower(addr) ~ /^(127\.|::1:|::ffff:127\.)/) next
        slash = index($7, "/")
        pid = substr($7, 1, slash - 1)
        prog = substr($7, slash + 1)
        is_trusted_p1 = (sock_act == 1 && pid == "1" && (prog == "systemd" || prog == "init")) ? 1 : 0
        is_trusted_sshd = ((prog == "sshd" || prog ~ /^sshd:/) && index(tpids, " " pid " ") > 0) ? 1 : 0
        if (!is_trusted_sshd && !is_trusted_p1) next
        if (addr ~ /^(:::|\*:)/) {
          found_v6 = 1
          if (is_trusted_p1 && sock_dual_ok == 1 && (bv6 == "both" || (bv6 != "ipv6-only" && sv6 == "0"))) sock_dual = 1
        } else if (addr ~ /^(0\.0\.0\.0:|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:)/) {
          found_v4 = 1
        } else {
          found_v6 = 1
        }
      }
      END {
        if (need_v4 == 1) exit !(found_v4 || sock_dual)
        exit !(found_v4 || found_v6)
      }
    '
    return $?
  fi
  warn "未安装 iproute2 (ss)，已回退使用 /proc/net/tcp* 与 systemd 状态核对端口 :${port}"
  if ! systemctl is-active --quiet ssh.socket 2>/dev/null \
    && ! systemctl is-active --quiet ssh 2>/dev/null \
    && ! systemctl is-active --quiet sshd 2>/dev/null; then
    return 1
  fi
  local owned_inodes=" " pid1_inodes=" " spid="" fd="" flink="" ino=""
  if [ "$sock_active" -eq 1 ]; then
    for fd in /proc/1/fd/*; do
      [ -L "$fd" ] || continue
      flink="$(readlink "$fd" 2>/dev/null || true)"
      if [[ "$flink" =~ ^socket:\[([0-9]+)\]$ ]]; then
        ino="${BASH_REMATCH[1]}"
        [[ "$pid1_inodes" == *" ${ino} "* ]] || pid1_inodes+="${ino} "
        [[ "$owned_inodes" == *" ${ino} "* ]] || owned_inodes+="${ino} "
      fi
    done
  fi
  for spid in $trusted_pids; do
    [[ "$spid" =~ ^[1-9][0-9]*$ ]] || continue
    [ -r "/proc/${spid}/status" ] || continue
    [ "$(awk '/^Uid:/{print $2, $3; exit}' "/proc/${spid}/status" 2>/dev/null || true)" = "0 0" ] || continue
    for fd in "/proc/${spid}/fd"/*; do
      [ -L "$fd" ] || continue
      flink="$(readlink "$fd" 2>/dev/null || true)"
      if [[ "$flink" =~ ^socket:\[([0-9]+)\]$ ]]; then
        ino="${BASH_REMATCH[1]}"
        [[ "$owned_inodes" == *" ${ino} "* ]] || owned_inodes+="${ino} "
      fi
    done
  done
  [ -n "${owned_inodes// /}" ] || return 1
  local hex_p found_v4=0 found_v6=0 sock_dual=0 is_be=0 lo6_pat='^00000000000000000000000001000000:'
  if _is_host_big_endian; then
    is_be=1
    lo6_pat='^00000000000000000000000000000001:'
  fi
  hex_p="$(printf '%04X' "$port")"
  if [ -r /proc/net/tcp ] && awk -v hp=":${hex_p}" -v be="$is_be" -v inodes="$owned_inodes" 'NR>1 && $4=="0A" && $2 ~ hp"$" && index(inodes, " " $10 " ") > 0 && (be ? substr($2,1,2)!="7F" : substr($2,7,2)!="7F") {hit=1} END{exit !hit}' /proc/net/tcp; then
    found_v4=1
  fi
  if [ -r /proc/net/tcp6 ]; then
    if awk -v hp=":${hex_p}" -v lo6="$lo6_pat" -v be="$is_be" -v inodes="$owned_inodes" '
      NR>1 && $4=="0A" && $2 ~ hp"$" && index(inodes, " " $10 " ") > 0 && $2 !~ lo6 {
        a = toupper($2)
        is_v4lo = be ? (substr(a,1,26)=="00000000000000000000FFFF7F") : (substr(a,1,24)=="0000000000000000FFFF0000" && substr(a,31,2)=="7F")
        if (!is_v4lo) hit=1
      }
      END{exit !hit}
    ' /proc/net/tcp6; then
      found_v6=1
      if [ -n "${pid1_inodes// /}" ] && awk -v hp=":${hex_p}" -v p1inodes="$pid1_inodes" 'NR>1 && $4=="0A" && $2 ~ ("^00000000000000000000000000000000" hp "$") && index(p1inodes, " " $10 " ") > 0 {hit=1} END{exit !hit}' /proc/net/tcp6; then
        if [ "$sock_active" -eq 1 ] && [ "$sock_dual_ok" -eq 1 ] && { [ "$bind_v6only_unit" = "both" ] || { [ "$bind_v6only_unit" != "ipv6-only" ] && [ "$sys_v6only" = "0" ]; }; }; then
          sock_dual=1
        fi
      fi
    fi
  fi
  if [ "$need_v4" -eq 1 ]; then
    [ "$found_v4" -eq 1 ] || [ "$sock_dual" -eq 1 ]
  else
    [ "$found_v4" -eq 1 ] || [ "$found_v6" -eq 1 ]
  fi
}

restore_ssh_port_files() {
  local port_tmp="$1" had_conf="$2" had_sock="$3" had_leg_sock="${4:-0}"
  _RB_SSH_PORT_OK=1
  _RB_SSH_SOCK_OK=1
  if [ "$had_conf" -eq 1 ] && { [ -f "${port_tmp}/port.conf" ] || [ -L "${port_tmp}/port.conf" ]; }; then
    if ! restore_file_atomic "${port_tmp}/port.conf" "$SSH_PORT_CONF"; then
      warn "恢复 ${SSH_PORT_CONF} 失败"
      _RB_SSH_PORT_OK=0
    fi
  else
    if ! rm -f "$SSH_PORT_CONF"; then
      warn "移除 ${SSH_PORT_CONF} 失败"
      _RB_SSH_PORT_OK=0
    fi
  fi
  if [ "$had_sock" -eq 1 ] && { [ -f "${port_tmp}/sock.conf" ] || [ -L "${port_tmp}/sock.conf" ]; }; then
    if ! restore_file_atomic "${port_tmp}/sock.conf" "$SSH_SOCKET_DROPIN"; then
      warn "恢复 ${SSH_SOCKET_DROPIN} 失败"
      _RB_SSH_SOCK_OK=0
    fi
  else
    if ! rm -f "$SSH_SOCKET_DROPIN"; then
      warn "移除 ${SSH_SOCKET_DROPIN} 失败"
      _RB_SSH_SOCK_OK=0
    fi
  fi
  if [ "$had_leg_sock" -eq 1 ] && { [ -f "${port_tmp}/sock_leg.conf" ] || [ -L "${port_tmp}/sock_leg.conf" ]; }; then
    if ! restore_file_atomic "${port_tmp}/sock_leg.conf" "$SSH_SOCKET_DROPIN_LEGACY"; then
      warn "恢复 ${SSH_SOCKET_DROPIN_LEGACY} 失败"
      _RB_SSH_SOCK_OK=0
    fi
  elif [ "$had_leg_sock" -eq 0 ]; then
    if ! rm -f "$SSH_SOCKET_DROPIN_LEGACY"; then
      warn "移除 ${SSH_SOCKET_DROPIN_LEGACY} 失败"
      _RB_SSH_SOCK_OK=0
    fi
  fi
  [ "$_RB_SSH_PORT_OK" -eq 1 ] && [ "$_RB_SSH_SOCK_OK" -eq 1 ]
}

ufw_has_anywhere_allow() {
  local port="$1" family="${2:-v4}" exact_tcp="${3:-0}" matches="" kind val raw_status="" on_apps=""
  if ! ufw_is_active; then
    matches="$(LC_ALL=C ufw show added 2>/dev/null | LC_ALL=C awk -v p="$port" -v fam="$family" -v exact="$exact_tcp" '
      function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
      function is_v4_addr(s) { return (s ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) }
      function is_v6_addr(s) { return (s ~ /:/ && s !~ /^[0-9]+:[0-9]+(\/(tcp|udp))?$/) }
      function is_port_spec(s,    n, arr, k) {
        sub(/\/tcp$/, "", s)
        if (s == "") return 0
        n = split(s, arr, ",")
        for (k = 1; k <= n; k++) if (arr[k] !~ /^[0-9]+(:[0-9]+)?$/) return 0
        return 1
      }
      function port_matches_spec(to_s, tp,    tl, n, k, parts, rng) {
        tl = tolower(trim(to_s))
        if (tl == "" || tl == "anywhere" || tl == "any") return 1
        if (tl ~ /[[:space:]]/) return 0
        if (tl ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
        sub(/\/tcp$/, "", tl)
        if (tl == "" || tl == "anywhere" || tl == "any") return 1
        n = split(tl, parts, ",")
        for (k = 1; k <= n; k++) {
          if (parts[k] ~ /^[0-9]+$/ && (parts[k] + 0) == (tp + 0)) return 1
          if (parts[k] ~ /^[0-9]+:[0-9]+$/) {
            split(parts[k], rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
          }
        }
        return 0
      }
      function tokenize(s, arr,    nt, len, pos, ch, q, tok) {
        nt = 0; len = length(s); pos = 1
        while (pos <= len) {
          while (pos <= len && substr(s, pos, 1) ~ /[[:space:]]/) pos++
          if (pos > len || substr(s, pos, 1) == "#") break
          tok = ""; q = ""
          while (pos <= len) {
            ch = substr(s, pos, 1)
            if (q != "") {
              if (ch == q) { q = ""; pos++; continue }
              tok = tok ch; pos++
            } else if (ch == "'"'"'" || ch == "\"") {
              q = ch; pos++
            } else if (ch ~ /[[:space:]]/) {
              break
            } else {
              tok = tok ch; pos++
            }
          }
          nt++; arr[nt] = tok
        }
        return nt
      }
      {
        orig = trim($0)
        if (tolower(orig) !~ /^ufw[[:space:]]+(allow|limit)[[:space:]]+/) next
        n = tokenize(orig, ot)
        for (k = 1; k <= n; k++) t[k] = tolower(ot[k])
        act = t[2]
        if (exact == 1 && act != "allow") next
        src = ""; dst = ""; proto = ""; port_spec = ""; app_name = ""; app_orig = ""
        src_port_spec = ""; src_app = ""; sec = ""
        has_iface = 0; skip_rule = 0; port_tok_cnt = 0; free_tok = ""; free_orig = ""
        i = 3
        while (i <= n) {
          w = t[i]
          if (w == "comment") { break }
          if (w == "out" || w == "route") { skip_rule = 1; break }
          if (w == "in" || w == "log" || w == "log-all") { i++; continue }
          if (w == "on") { has_iface = 1; i += 2; continue }
          if (w == "proto") { proto = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "from") { sec = "from"; src = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "to") { sec = "to"; dst = (i + 1 <= n ? t[i + 1] : ""); i += 2; continue }
          if (w == "port") {
            if (sec == "from") src_port_spec = (i + 1 <= n ? t[i + 1] : "")
            else { port_spec = (i + 1 <= n ? t[i + 1] : ""); port_tok_cnt++ }
            i += 2; continue
          }
          if (w == "app") {
            if (sec == "from") src_app = (i + 1 <= n ? t[i + 1] : "")
            else { app_name = (i + 1 <= n ? t[i + 1] : ""); app_orig = (i + 1 <= n ? ot[i + 1] : ""); port_tok_cnt++ }
            i += 2; continue
          }
          free_tok = (free_tok == "" ? w : free_tok " " w)
          free_orig = (free_orig == "" ? ot[i] : free_orig " " ot[i])
          port_tok_cnt++
          i++
        }
        if (skip_rule || has_iface) next
        if (proto != "" && proto != "tcp" && proto != "any") next
        if (src_port_spec != "" || src_app != "") next
        applies_v4 = 1; applies_v6 = 1
        if (is_v4_addr(src) || is_v4_addr(dst)) applies_v6 = 0
        if (is_v6_addr(src) || is_v6_addr(dst)) applies_v4 = 0
        if (fam == "v4" && !applies_v4) next
        if (fam == "v6" && !applies_v6) next
        if (fam == "v4" && src != "" && src != "any" && src != "anywhere" && src != "0.0.0.0/0") next
        if (fam == "v6" && src != "" && src != "any" && src != "anywhere" && src != "::/0") next
        if (fam == "v4" && dst != "" && dst != "any" && dst != "anywhere" && dst != "0.0.0.0/0") next
        if (fam == "v6" && dst != "" && dst != "any" && dst != "anywhere" && dst != "::/0") next
        if (exact == 1) {
          target = ""
          if (port_spec != "") target = (proto == "tcp" ? port_spec "/tcp" : port_spec)
          else if (app_name != "") target = app_name
          else if (port_tok_cnt > 0) target = free_tok
          if (target == (p "/tcp")) print "MATCH"
        } else {
          if (port_spec != "") {
            if (port_matches_spec(port_spec, p)) print "MATCH"
          } else if (app_name != "") {
            print "APP\037" app_orig
          } else if (port_tok_cnt == 0) {
            print "MATCH"
          } else if (port_matches_spec(free_orig, p)) {
            print "MATCH"
          } else if (free_tok !~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/ && !is_port_spec(free_tok)) {
            print "APP\037" free_orig
          }
        }
      }
    ')"
  else
    if _ufw_can_use_user_rules "$family"; then
      matches="$(_ufw_emit_tuple_events anywhere "$port" "$family" "$exact_tcp")"
    else
    raw_status="$(LC_ALL=C ufw status 2>/dev/null || true)"
    on_apps="$(_ufw_find_on_apps "$raw_status" "$family")"
    matches="$(printf '%s\n' "$raw_status" | LC_ALL=C UFW_ON_APPS="$on_apps" awk -v p="$port" -v fam="$family" -v exact="$exact_tcp" '
      BEGIN {
        known_on_app[""] = 0
        n_oa = split(ENVIRON["UFW_ON_APPS"], oa_arr, "\n")
        for (k = 1; k <= n_oa; k++) if (oa_arr[k] != "") known_on_app[oa_arr[k]] = 1
      }
      function trim(s) {
        sub(/^[[:space:]]+/, "", s)
        sub(/[[:space:]]+$/, "", s)
        return s
      }
      function is_port_spec(s,    n, arr, k) {
        sub(/\/tcp$/, "", s)
        if (s == "") return 0
        n = split(s, arr, ",")
        for (k = 1; k <= n; k++) if (arr[k] !~ /^[0-9]+(:[0-9]+)?$/) return 0
        return 1
      }
      function is_ipv4(a,    n, oct, k) {
        n = split(a, oct, ".")
        if (n != 4) return 0
        for (k = 1; k <= 4; k++) {
          if (oct[k] !~ /^[0-9]+$/ || length(oct[k]) > 3) return 0
          if ((oct[k] + 0) > 255) return 0
        }
        return 1
      }
      function is_ipv6(a,    dc, parts, lgroups, rgroups, nl, nr, k, has_v4, g) {
        if (a == "" || index(a, ":::") > 0) return 0
        if (a ~ /^:[^:]/ || a ~ /[^:]:$/) return 0
        dc = index(a, "::")
        if (dc > 0) {
          if (index(substr(a, dc + 2), "::") > 0) return 0
          parts[1] = substr(a, 1, dc - 1)
          parts[2] = substr(a, dc + 2)
          nl = (parts[1] == "") ? 0 : split(parts[1], lgroups, ":")
          nr = (parts[2] == "") ? 0 : split(parts[2], rgroups, ":")
        } else {
          nl = split(a, lgroups, ":")
          nr = 0
        }
        has_v4 = 0
        if (nr > 0 && index(rgroups[nr], ".") > 0) {
          if (!is_ipv4(rgroups[nr])) return 0
          has_v4 = 1; nr--
        } else if (dc == 0 && nl > 0 && index(lgroups[nl], ".") > 0) {
          if (!is_ipv4(lgroups[nl])) return 0
          has_v4 = 1; nl--
        }
        for (k = 1; k <= nl; k++) {
          g = lgroups[k]
          if (g !~ /^[0-9a-f]+$/ || length(g) > 4) return 0
        }
        for (k = 1; k <= nr; k++) {
          g = rgroups[k]
          if (g !~ /^[0-9a-f]+$/ || length(g) > 4) return 0
        }
        if (dc > 0) return ((nl + nr + (has_v4 ? 2 : 0)) < 8)
        return ((nl + (has_v4 ? 2 : 0)) == 8)
      }
      function is_ip_cidr(s,    sl, addr, pfx) {
        s = tolower(trim(s))
        sub(/\/tcp$/, "", s)
        if (s == "0.0.0.0/0" || s == "::/0" || s == "anywhere" || s == "any") return 0
        sl = index(s, "/")
        if (sl > 0) {
          addr = substr(s, 1, sl - 1)
          pfx = substr(s, sl + 1)
          if (pfx !~ /^[0-9]+$/ || length(pfx) > 3) return 0
          if (is_ipv4(addr)) return ((pfx + 0) <= 32)
          if (is_ipv6(addr)) return ((pfx + 0) <= 128)
          return 0
        }
        if (is_ipv4(s)) return 1
        if (is_ipv6(s)) return 1
        return 0
      }
      function is_known_on_app(tp,    sp, first, first_l, rest) {
        if (tp != "" && (tp in known_on_app) && known_on_app[tp] == 1) return 1
        sp = match(tp, /[[:space:]]+/)
        if (sp > 0) {
          first = substr(tp, 1, RSTART - 1)
          sub(/\/[Tt][Cc][Pp]$/, "", first)
          first_l = tolower(first)
          rest = trim(substr(tp, RSTART + RLENGTH))
          if ((is_ip_cidr(first) || first_l == "anywhere" || first_l == "any" || first == "0.0.0.0/0" || first == "::/0") && rest != "" && (rest in known_on_app) && known_on_app[rest] == 1) return 1
        }
        return 0
      }
      function port_matches_spec(to_s, tp,    tl, n, k, parts, rng) {
        tl = tolower(trim(to_s))
        if (tl == "" || tl == "anywhere" || tl == "any") return 1
        if (tl ~ /[[:space:]]/) return 0
        if (tl ~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) return 0
        sub(/\/tcp$/, "", tl)
        if (tl == "" || tl == "anywhere" || tl == "any") return 1
        n = split(tl, parts, ",")
        for (k = 1; k <= n; k++) {
          if (parts[k] ~ /^[0-9]+$/ && (parts[k] + 0) == (tp + 0)) return 1
          if (parts[k] ~ /^[0-9]+:[0-9]+$/) {
            split(parts[k], rng, ":")
            if ((rng[1] + 0) <= (tp + 0) && (tp + 0) <= (rng[2] + 0)) return 1
          }
        }
        return 0
      }
      function split_status_rule(line, res, has_dir_col,    rest, off, best_s, best_l, best_hd, pat, p_idx, m_s, m_l, gap, from_raw, hp, cf, chd, seg, cw) {
        for (p_idx = 1; p_idx <= 3; p_idx++) {
          if (p_idx == 1) pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
          else if (p_idx == 2) pat = "[[:space:]][[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]][[:space:]]+"
          else pat = "[[:space:]]+(ALLOW|DENY|REJECT|LIMIT)([[:space:]]+(IN|OUT|FWD))?[[:space:]]+"
          rest = line; off = 0; best_s = 0; best_l = 0; best_hd = 0
          while (match(rest, pat)) {
            m_s = off + RSTART; m_l = RLENGTH
            if (substr(line, 1, m_s - 1) ~ /[[:space:]]#/) break
            gap = ""
            if (best_s > 0 && m_s > best_s + best_l) {
              gap = substr(line, best_s + best_l, m_s - (best_s + best_l))
              if (index(gap, "#") > 0) break
              if (p_idx <= 2 && trim(gap) != "") break
            }
            seg = substr(line, m_s, m_l)
            sub(/^[[:space:]]+/, "", seg)
            cw = length(seg)
            if (p_idx == 1 && cw < 12) {
              off = m_s + m_l - 2
              rest = substr(line, off + 1)
              continue
            }
            cf = substr(line, m_s + m_l)
            hp = index(cf, "#")
            if (hp > 0) cf = substr(cf, 1, hp - 1)
            gsub(/\((log|log-all)\)/, "", cf)
            cf = trim(cf)
            chd = (seg ~ /[[:space:]]+(IN|OUT|FWD)[[:space:]]+$/) ? 1 : 0
            if (cf != "" && !(best_s > 0 && best_hd == 1 && chd == 0 && (has_dir_col == 1 || trim(gap) != ""))) {
              best_s = m_s; best_l = m_l; best_hd = chd
            }
            off = (p_idx == 2) ? (m_s + m_l - 3) : (m_s + m_l - 2)
            rest = substr(line, off + 1)
          }
          if (best_s > 0) break
        }
        if (best_s == 0) return 0
        res["to"] = substr(line, 1, best_s - 1)
        res["act"] = trim(substr(line, best_s, best_l))
        from_raw = substr(line, best_s + best_l)
        res["comment"] = ""
        hp = index(from_raw, "#")
        if (hp > 0) {
          res["comment"] = trim(tolower(substr(from_raw, hp + 1)))
          from_raw = substr(from_raw, 1, hp - 1)
        }
        res["from"] = from_raw
        return 1
      }
      /^--/ { in_rules = 1; next }
      !in_rules { next }
      {
        line = trim($0)
        if (line == "") next
        if (!split_status_rule(line, sr, 0)) next
        to_part = sr["to"]
        act_str = sr["act"]
        from_part = sr["from"]
        rfam = (to_part ~ /\(v6\)/ || from_part ~ /\(v6\)/) ? "v6" : "v4"
        if (rfam != fam) next
        if (act_str ~ /(OUT|FWD)$/) next
        act = act_str; sub(/[[:space:]].*$/, "", act)
        if (exact == 1 ? (act != "ALLOW") : (act != "ALLOW" && act != "LIMIT")) next
        gsub(/\(v6\)/, "", to_part); to_part = trim(to_part); to_l = tolower(to_part)
        gsub(/\(v6\)/, "", from_part); gsub(/\((log|log-all)\)/, "", from_part); from_part = trim(from_part); from_l = tolower(from_part)
        if (from_part ~ /[[:space:]]+on[[:space:]]+[^[:space:]]+$/ && !is_known_on_app(from_part)) next
        if (to_part ~ /[[:space:]]+on[[:space:]]+[^[:space:]]+$/ && !is_known_on_app(to_part)) next
        if (from_l ~ /\/(udp|icmp|icmpv6|esp|ah|gre|igmp)$/) next
        if (from_l == "anywhere/tcp") from_l = "anywhere"
        if (fam == "v4" && from_l != "anywhere" && from_l != "0.0.0.0/0") next
        if (fam == "v6" && from_l != "anywhere" && from_l != "::/0") next
        if (exact == 1) {
          if (to_l == (p "/tcp")) print "MATCH"
        } else {
          n_dt = split(to_part, dt_arr, /[[:space:]]+/)
          dst_tok = (n_dt >= 1 ? dt_arr[1] : "")
          sub(/\/[Tt][Cc][Pp]$/, "", dst_tok)
          if (n_dt >= 1 && is_ip_cidr(dst_tok)) next
          if (port_matches_spec(to_part, p)) print "MATCH"
          else if (to_l !~ /(^|\/)(udp|icmp|icmpv6|esp|ah|gre|igmp)$/ && !is_port_spec(to_l)) print "APP\037" to_part
        }
      }
    ')"
    fi
  fi
  [ -n "$matches" ] || return 1
  while IFS=$'\037' read -r kind val; do
    [ -n "$kind" ] || continue
    if [ "$kind" = "MATCH" ]; then
      return 0
    elif [ "$kind" = "APP" ] && [ "$exact_tcp" -eq 0 ]; then
      _ufw_app_covers_port "$val" "$port" assume_no && return 0
    fi
  done <<< "$matches"
  return 1
}

_ssh_socket_is_v6_only() {
  local sock_cur cur_bv6 sys_v6only="0" v6_is_only=0 sline stok stok_l seen_v6=0
  local -a sock_toks=()
  sock_cur="$(LC_ALL=C systemctl show -p Listen --value ssh.socket 2>/dev/null || true)"
  cur_bv6="$(LC_ALL=C systemctl show -p BindIPv6Only --value ssh.socket 2>/dev/null || true)"
  [ -r /proc/sys/net/ipv6/bindv6only ] && sys_v6only="$(tr -d '[:space:]' < /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
  if [ "$cur_bv6" = "ipv6-only" ] || { [ "$cur_bv6" != "both" ] && [ "$sys_v6only" = "1" ]; }; then
    v6_is_only=1
  fi
  while IFS= read -r sline || [ -n "$sline" ]; do
    [ -n "$sline" ] || continue
    read -r -a sock_toks <<< "$sline"
    for stok in "${sock_toks[@]}"; do
      [[ "$stok" == "("* ]] && continue
      stok_l="$(ascii_lower "$stok")"
      if [[ "$stok_l" =~ ^127\. ]] || [[ "$stok_l" =~ ^\[?::1\]?: ]] || [[ "$stok_l" =~ ^\[?::ffff:127\. ]]; then
        continue
      fi
      if [[ "$stok" =~ ^[0-9]+$ ]] || [[ "$stok" =~ ^\*:[0-9]+$ ]] || [[ "$stok" =~ ^0\.0\.0\.0:[0-9]+$ ]] || [[ "$stok" =~ ^[^:\[]+:[0-9]+$ ]]; then
        return 1
      elif [[ "$stok" =~ ^\[::\]:[0-9]+$ ]]; then
        [ "$v6_is_only" -eq 1 ] && seen_v6=1 || return 1
      elif [[ "$stok" =~ ^\[.+\]:[0-9]+$ ]]; then
        seen_v6=1
      fi
    done
  done <<< "$sock_cur"
  [ "$seen_v6" -eq 1 ]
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

  warn "云服务器（华为云/阿里云/腾讯云/AWS/甲骨文等）请先在网页后台安全组放行对应 TCP 端口，再修改 SSH 端口"
  if [ -z "$port" ] && [ -t 0 ]; then
    warn "NAT 共享 IPv4 机器不要改 SSH 端口，否则端口映射失效"
    read -r -p "输入新的 SSH 端口（22 或 1024-65535，回车取消）: " port || die "已取消"
    [ -n "$port" ] || die "已取消"
  fi
  [[ "$port" =~ ^[0-9]{1,6}$ ]] || die "端口必须是整数"
  port="$(( 10#$port ))"
  if [ "$port" -ne 22 ] && { [ "$port" -lt 1024 ] || [ "$port" -gt 65535 ]; }; then
    die "端口范围应为 22 或 1024-65535"
  fi

  require_confirm "确认将 SSH 端口改为 ${port}？" n "$yes"
  take_snapshot

  local old_ports had_conf=0 had_sock=0 had_leg_sock=0 port_tmp=""
  local other_ports="" need_sock_dropin=0 ufw_staged=0 ufw_mutated=0 need_v4=0
  local created_port_bak=0 created_sock_bak=0 ssh_mutated=0 sock_was_active=0
  _use_ssh_socket && sock_was_active=1
  old_ports="$(detect_ssh_ports)"
  port_tmp="$(mktemp -d)" || { cleanup_snapshot_if_idle; die "创建临时备份目录失败"; }

  _UFW_ALLOW_MUTATED=0
  _UFW_ALLOW_STAGE_DIR=""
  _rollback_ssh_port_attempt() {
    local port_ok=1 sock_ok=1 ufw_ok=1
    if [ -n "${_UFW_ALLOW_STAGE_DIR:-}" ]; then
      rm -rf "$_UFW_ALLOW_STAGE_DIR"
      _UFW_ALLOW_STAGE_DIR=""
    fi
    if [ "${ssh_mutated:-0}" -eq 1 ]; then
      _RB_SSH_PORT_OK=1
      _RB_SSH_SOCK_OK=1
      restore_ssh_port_files "$port_tmp" "$had_conf" "$had_sock" "$had_leg_sock" || true
      port_ok="${_RB_SSH_PORT_OK:-0}"
      sock_ok="${_RB_SSH_SOCK_OK:-0}"
    fi
    if { [ "${ufw_mutated:-0}" -eq 1 ] || [ "${_UFW_ALLOW_MUTATED:-0}" -eq 1 ]; } && [ "${ufw_staged:-0}" -eq 1 ]; then
      if _ufw_restore_staged_files "${port_tmp}/ufw" 1; then
        info "已同步还原修改前的 UFW 规则并重载"
      else
        warn "还原修改前的 UFW 规则失败，请手动检查 ufw status numbered"
        ufw_ok=0
      fi
    fi
    _UFW_ALLOW_MUTATED=0
    if [ "${created_port_bak:-0}" -eq 1 ] && [ "$port_ok" -eq 1 ]; then
      rm -f "$SSH_PORT_BACKUP" "${SSH_PORT_BACKUP}.absent"
    fi
    if [ "${created_sock_bak:-0}" -eq 1 ] && [ "$sock_ok" -eq 1 ]; then
      rm -f "$SSH_SOCKET_BACKUP" "${SSH_SOCKET_BACKUP}.absent" "${SSH_SOCKET_BACKUP}.legacy"
    fi
    if [ "$port_ok" -eq 1 ] && [ "$sock_ok" -eq 1 ] && [ "$ufw_ok" -eq 1 ]; then
      [ -n "${port_tmp:-}" ] && rm -rf "$port_tmp"
      cleanup_snapshot_if_idle
    else
      warn "SSH 端口回滚未完全成功，已保留临时备份目录（${port_tmp:-无}）及相关备份以便手动恢复"
    fi
  }
  trap 'trap "" INT TERM; _rollback_ssh_port_attempt; [ "${ssh_mutated:-0}" -eq 1 ] && { restart_ssh_daemon "${sock_was_active:-0}" || true; }; unset -f _rollback_ssh_port_attempt; exit 130' INT
  trap 'trap "" INT TERM; _rollback_ssh_port_attempt; [ "${ssh_mutated:-0}" -eq 1 ] && { restart_ssh_daemon "${sock_was_active:-0}" || true; }; unset -f _rollback_ssh_port_attempt; exit 143' TERM

  if [ -f "$SSH_PORT_CONF" ] || [ -L "$SSH_PORT_CONF" ]; then
    had_conf=1; cp -a "$SSH_PORT_CONF" "${port_tmp}/port.conf" || { trap "" INT TERM; rm -rf "$port_tmp"; cleanup_snapshot_if_idle; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "备份 ${SSH_PORT_CONF} 失败"; }
  fi
  if [ -f "$SSH_SOCKET_DROPIN" ] || [ -L "$SSH_SOCKET_DROPIN" ]; then
    had_sock=1; cp -a "$SSH_SOCKET_DROPIN" "${port_tmp}/sock.conf" || { trap "" INT TERM; rm -rf "$port_tmp"; cleanup_snapshot_if_idle; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "备份 ${SSH_SOCKET_DROPIN} 失败"; }
  fi
  if [ -f "$SSH_SOCKET_DROPIN_LEGACY" ] || [ -L "$SSH_SOCKET_DROPIN_LEGACY" ]; then
    had_leg_sock=1; cp -a "$SSH_SOCKET_DROPIN_LEGACY" "${port_tmp}/sock_leg.conf" || { trap "" INT TERM; rm -rf "$port_tmp"; cleanup_snapshot_if_idle; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "备份 ${SSH_SOCKET_DROPIN_LEGACY} 失败"; }
  fi

  local check_v4_fallback=0 trusted_pids_nv4="" sock_v4_ports=" " _op_nv4
  trusted_pids_nv4="$(_ssh_trusted_pids)"
  if [ "$sock_was_active" -eq 1 ]; then
    for _op_nv4 in $old_ports; do
      is_valid_port "$_op_nv4" && _ssh_socket_listens_port "$_op_nv4" 1 && sock_v4_ports+="${_op_nv4} "
    done
  fi
  if command -v ss >/dev/null 2>&1 && LC_ALL=C ss -tlnp 2>/dev/null | awk -v ps=" ${old_ports} " -v tpids="$trusted_pids_nv4" -v sock_act="$sock_was_active" -v sv4p="$sock_v4_ports" '
    {
      addr = $4
      if (tolower(addr) ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/) next
      is_v6_wild = (addr ~ /^\[::\]:/) ? 1 : 0
      if (addr ~ /^\[/ && !is_v6_wild) next
      n = split(addr, a, ":"); p = a[n] + 0
      if (index(ps, " " p " ") == 0) next
      rest = $0
      ok = 0
      while (match(rest, /"[^"]+",pid=[0-9]+/)) {
        tok = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        q2 = index(substr(tok, 2), "\"")
        comm = substr(tok, 2, q2 - 1)
        pid = substr(tok, q2 + 7)
        if (sock_act == 1 && pid == "1" && (comm == "systemd" || comm == "init") && index(sv4p, " " p " ") > 0) ok = 1
        if (!is_v6_wild && comm == "sshd" && index(tpids, " " pid " ") > 0) ok = 1
      }
      if (ok) found = 1
    }
    END { exit !found }
  '; then
    need_v4=1
  elif [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_CLIENT:-}" ]; then
    local conn_ip_nv4
    conn_ip_nv4="$(detect_ssh_client_ip)"
    if [ -n "$conn_ip_nv4" ] && ! is_loopback_ip "$conn_ip_nv4" && ! printf '%s' "$conn_ip_nv4" | grep -q ':'; then
      need_v4=1
    else
      check_v4_fallback=1
    fi
  else
    check_v4_fallback=1
  fi
  if [ "$check_v4_fallback" -eq 1 ] && command -v ip >/dev/null 2>&1 && [ -n "$(LC_ALL=C ip -4 addr show scope global 2>/dev/null || true)" ]; then
    if [ "$sock_was_active" -eq 1 ] && _ssh_socket_is_v6_only; then
      need_v4=0
    else
      local sshd_cfg_nv4 af_val v6_only_listen=0
      sshd_cfg_nv4="$(sshd_dump_config)"
      af_val="$(printf '%s\n' "$sshd_cfg_nv4" | awk '$1=="addressfamily"{print $2; exit}')"
      if [ "$af_val" != "inet6" ]; then
        if printf '%s\n' "$sshd_cfg_nv4" | LC_ALL=C awk '
          $1=="listenaddress" {
            if (tolower($2) ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/) next
            cnt++
            if ($2 ~ /^\[/ || $2 ~ /^::/) v6++
          }
          END { exit !(cnt > 0 && v6 == cnt) }
        '; then
          v6_only_listen=1
        fi
        [ "$v6_only_listen" -eq 0 ] && need_v4=1
      fi
    fi
  fi

  mkdir -p "$BACKUP_DIR"
  if [ ! -e "$SSH_PORT_BACKUP" ] && [ ! -L "$SSH_PORT_BACKUP" ] && [ ! -e "${SSH_PORT_BACKUP}.absent" ]; then
    if [ "$had_conf" -eq 1 ]; then
      backup_file_atomic "$SSH_PORT_CONF" "$SSH_PORT_BACKUP" || { trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "保存首次 SSH 端口备份失败"; }
    else
      : > "${SSH_PORT_BACKUP}.absent" || { trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "保存首次 SSH 端口空标记失败"; }
    fi
    created_port_bak=1
  fi
  if [ ! -e "$SSH_SOCKET_BACKUP" ] && [ ! -L "$SSH_SOCKET_BACKUP" ] && [ ! -e "${SSH_SOCKET_BACKUP}.absent" ]; then
    if [ "$had_sock" -eq 1 ]; then
      rm -f "${SSH_SOCKET_BACKUP}.legacy" || { trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "清理残留 ${SSH_SOCKET_BACKUP}.legacy 失败"; }
      backup_file_atomic "$SSH_SOCKET_DROPIN" "$SSH_SOCKET_BACKUP" || { trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "保存首次 ssh.socket 备份失败"; }
    elif [ "$had_leg_sock" -eq 1 ]; then
      { backup_file_atomic "$SSH_SOCKET_DROPIN_LEGACY" "$SSH_SOCKET_BACKUP" && : > "${SSH_SOCKET_BACKUP}.legacy"; } \
        || { trap "" INT TERM; rm -f "$SSH_SOCKET_BACKUP" "${SSH_SOCKET_BACKUP}.legacy"; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "保存首次 ssh.socket 旧备份失败"; }
    else
      rm -f "${SSH_SOCKET_BACKUP}.legacy" || { trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "清理残留 ${SSH_SOCKET_BACKUP}.legacy 失败"; }
      : > "${SSH_SOCKET_BACKUP}.absent" || { trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM; die "保存首次 ssh.socket 空标记失败"; }
    fi
    created_sock_bak=1
  fi

  local -a ssh_cfg_files=()
  local scf
  while IFS= read -r scf; do
    [ -n "$scf" ] || continue
    [ "$scf" = "$SSH_PORT_CONF" ] && continue
    [ -e "$SSH_PORT_CONF" ] && [ "$scf" -ef "$SSH_PORT_CONF" ] && continue
    ssh_cfg_files+=("$scf")
  done < <(_sshd_list_config_files)
  if [ "${#ssh_cfg_files[@]}" -gt 0 ]; then
    other_ports="$(LC_ALL=C grep -inHE '^[[:space:]]*Port([[:space:]]*=[[:space:]]*|[[:space:]]+)"?[0-9]+' "${ssh_cfg_files[@]}" 2>/dev/null || true)"
  fi
  if [ -n "$other_ports" ]; then
    warn "检测到其他 SSH 配置包含显式 Port 指令（可能累加多端口或覆盖 22）:"
    printf '%s\n' "$other_ports" >&2
  fi

  if ufw_is_active; then
    local ufw_scope=""
    if ! ufw_scope="$(_ufw_plan_ssh_port_scope "$port")"; then
      trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
      die "检测到 SSH 端口 ${port}/tcp 的跨族或作用域防火墙冲突，已中止修改（请手动核对 ufw status numbered）"
    fi
    if [ "$ufw_scope" = "SKIP" ]; then
      info "UFW 已存在未被遮蔽的 ${port}/tcp 放行规则，或已保留现有作用域/显式拒绝限制，跳过新增放行"
    else
      if ! mkdir -p "${port_tmp}/ufw" || ! _ufw_stage_files "${port_tmp}/ufw"; then
        trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
        die "暂存 UFW 规则文件失败，已中止修改"
      fi
      ufw_staged=1
      if ! ufw_allow_ssh_port "$port" "$ufw_scope"; then
        trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
        die "UFW 放行新端口 ${port} 失败"
      fi
      ufw_mutated=1
      ok "已在 UFW 放行 ${port}/tcp（${ufw_scope}）"
    fi
  fi

  if _use_ssh_socket; then
    if [ ! -x /usr/lib/systemd/system-generators/sshd-socket-generator ] \
      || [ -e /etc/systemd/system-generators/sshd-socket-generator ] || [ -L /etc/systemd/system-generators/sshd-socket-generator ] \
      || [ -e /run/systemd/system-generators/sshd-socket-generator ] || [ -L /run/systemd/system-generators/sshd-socket-generator ] \
      || [ -e /usr/local/lib/systemd/system-generators/sshd-socket-generator ] || [ -L /usr/local/lib/systemd/system-generators/sshd-socket-generator ] \
      || [ -e /etc/systemd/system/ssh.socket ] || [ -L /etc/systemd/system/ssh.socket ] \
      || [ -e /run/systemd/system/ssh.socket ] || [ -L /run/systemd/system/ssh.socket ] \
      || [ -e /usr/local/lib/systemd/system/ssh.socket ] || [ -L /usr/local/lib/systemd/system/ssh.socket ]; then
      need_sock_dropin=1
    else
      local sd df
      for sd in /etc/systemd/system/ssh.socket.d /run/systemd/system/ssh.socket.d /usr/local/lib/systemd/system/ssh.socket.d /usr/lib/systemd/system/ssh.socket.d; do
        [ -d "$sd" ] || continue
        for df in "$sd"/*.conf; do
          [ -e "$df" ] || [ -L "$df" ] || continue
          if [ "$df" != "$SSH_SOCKET_DROPIN" ] && [ "$df" != "$SSH_SOCKET_DROPIN_LEGACY" ]; then
            need_sock_dropin=1
          fi
        done
      done
    fi
  fi

  ssh_mutated=1
  mkdir -p /etc/ssh/sshd_config.d /run/sshd
  if [ "$port" -eq 22 ] && [ -z "$other_ports" ]; then
    rm -f "$SSH_PORT_CONF"
  else
    if ! printf 'Port %s\n' "$port" | write_file_atomic "$SSH_PORT_CONF" 644; then
      trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
      die "写入 ${SSH_PORT_CONF} 失败"
    fi
  fi
  [ "$had_leg_sock" -eq 1 ] && rm -f "$SSH_SOCKET_DROPIN_LEGACY"
  if [ "$need_sock_dropin" -eq 1 ]; then
    mkdir -p "$(dirname "$SSH_SOCKET_DROPIN")"
    local sock_cur cur_bv6="" sys_v6only="0" v6_is_only=0
    local sock_has_any_dual=0 sock_has_v4_wild=0 sock_has_v6_only_wild=0
    local sock_v4_ips="" sock_v6_ips="" sline stok ip_part
    local -a sock_toks=()
    sock_cur="$(LC_ALL=C systemctl show -p Listen --value ssh.socket 2>/dev/null || true)"
    cur_bv6="$(LC_ALL=C systemctl show -p BindIPv6Only --value ssh.socket 2>/dev/null || true)"
    [ -r /proc/sys/net/ipv6/bindv6only ] && sys_v6only="$(tr -d '[:space:]' < /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)"
    if [ "$cur_bv6" = "ipv6-only" ] || { [ "$cur_bv6" != "both" ] && [ "$sys_v6only" = "1" ]; }; then
      v6_is_only=1
    fi
    while IFS= read -r sline || [ -n "$sline" ]; do
      [ -n "$sline" ] || continue
      read -r -a sock_toks <<< "$sline"
      for stok in "${sock_toks[@]}"; do
        [[ "$stok" == "("* ]] && continue
        if [[ "$stok" =~ ^[0-9]+$ ]] || [[ "$stok" =~ ^\*:[0-9]+$ ]]; then
          sock_has_any_dual=1
        elif [[ "$stok" =~ ^0\.0\.0\.0:[0-9]+$ ]]; then
          sock_has_v4_wild=1
        elif [[ "$stok" =~ ^\[::\]:[0-9]+$ ]]; then
          if [ "$v6_is_only" -eq 1 ]; then
            sock_has_v6_only_wild=1
          else
            sock_has_any_dual=1
          fi
        elif [[ "$stok" =~ ^(\[.+\]):[0-9]+$ ]]; then
          ip_part="${BASH_REMATCH[1]}"
          sock_v6_ips+="${ip_part}"$'\n'
        elif [[ "$stok" =~ ^([^:]+):[0-9]+$ ]]; then
          ip_part="${BASH_REMATCH[1]}"
          sock_v4_ips+="${ip_part}"$'\n'
        fi
      done
    done <<< "$sock_cur"
    if [ "$sock_has_any_dual" -eq 1 ] || { [ "$sock_has_v4_wild" -eq 0 ] && [ "$sock_has_v6_only_wild" -eq 0 ] && [ -z "$sock_v4_ips" ] && [ -z "$sock_v6_ips" ]; }; then
      if [ -d /proc/sys/net/ipv6 ]; then
        if ! write_file_atomic "$SSH_SOCKET_DROPIN" 644 << EOF
[Socket]
BindIPv6Only=both
ListenStream=
ListenStream=${port}
EOF
        then
          trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
          die "写入 ${SSH_SOCKET_DROPIN} 失败"
        fi
      else
        if ! write_file_atomic "$SSH_SOCKET_DROPIN" 644 << EOF
[Socket]
ListenStream=
ListenStream=0.0.0.0:${port}
EOF
        then
          trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
          die "写入 ${SSH_SOCKET_DROPIN} 失败"
        fi
      fi
    else
      if ! {
        printf '[Socket]\n'
        if [ "$sock_has_v6_only_wild" -eq 1 ]; then
          printf 'BindIPv6Only=ipv6-only\n'
        fi
        printf 'ListenStream=\n'
        if [ "$sock_has_v4_wild" -eq 1 ]; then
          printf 'ListenStream=0.0.0.0:%s\n' "$port"
        elif [ -n "$sock_v4_ips" ]; then
          while IFS= read -r ip_part; do
            [ -n "$ip_part" ] && printf 'ListenStream=%s:%s\n' "$ip_part" "$port"
          done < <(printf '%s' "$sock_v4_ips" | awk '!seen[$0]++')
        fi
        if [ "$sock_has_v6_only_wild" -eq 1 ]; then
          printf 'ListenStream=[::]:%s\n' "$port"
        elif [ -n "$sock_v6_ips" ]; then
          while IFS= read -r ip_part; do
            [ -n "$ip_part" ] && printf 'ListenStream=%s:%s\n' "$ip_part" "$port"
          done < <(printf '%s' "$sock_v6_ips" | awk '!seen[$0]++')
        fi
      } | write_file_atomic "$SSH_SOCKET_DROPIN" 644; then
        trap "" INT TERM; _rollback_ssh_port_attempt; unset -f _rollback_ssh_port_attempt; trap - INT TERM
        die "写入 ${SSH_SOCKET_DROPIN} 失败"
      fi
    fi
  elif [ "$had_sock" -eq 1 ]; then
    rm -f "$SSH_SOCKET_DROPIN"
  fi

  if ! sshd -t 2>&1; then
    warn "sshd 配置语法校验失败，正在自动还原..."
    trap "" INT TERM
    _rollback_ssh_port_attempt
    unset -f _rollback_ssh_port_attempt
    trap - INT TERM
    die "SSH 端口未修改"
  fi

  if ! restart_ssh_daemon "$sock_was_active"; then
    warn "重启 SSH 服务失败，正在自动还原旧端口配置..."
    trap "" INT TERM
    _rollback_ssh_port_attempt
    restart_ssh_daemon "$sock_was_active" || true
    unset -f _rollback_ssh_port_attempt
    trap - INT TERM
    die "SSH 端口修改失败，已尝试还原"
  fi
  sleep 1

  if ssh_listening_on_port "$port" "$need_v4"; then
    trap 'rm -rf "${port_tmp:-}"; exit 130' INT
    trap 'rm -rf "${port_tmp:-}"; exit 143' TERM
    unset -f _rollback_ssh_port_attempt
    rm -rf "$port_tmp"
    trap - INT TERM
    ok "SSH 已在端口 ${port} 监听"
  else
    warn "未检测到 sshd/systemd 在预期地址端口 :${port}（need_v4=${need_v4}）监听，正在自动还原旧配置..."
    trap "" INT TERM
    _rollback_ssh_port_attempt
    restart_ssh_daemon "$sock_was_active" || true
    unset -f _rollback_ssh_port_attempt
    trap - INT TERM
    die "SSH 端口修改未生效，已自动还原"
  fi

  if systemctl is-active --quiet fail2ban 2>/dev/null || systemctl is-enabled --quiet fail2ban 2>/dev/null; then
    local synced_ports
    synced_ports="$(detect_ssh_ports | tr ' ' ',')"
    synced_ports="${synced_ports:-$port}"
    if [ -f "$F2B_OWNED" ] && [ -f "$F2B_CONF" ]; then
      if sync_fail2ban_sshd_ports "$synced_ports"; then
        ok "已同步更新 Fail2ban [sshd] port 配置为 ${synced_ports}"
      else
        warn "同步 Fail2ban [sshd] 端口为 ${synced_ports} 失败，请手动运行 foxvps fail2ban --port ${synced_ports}"
      fi
    else
      local f2b_state="已启用开机自启"
      systemctl is-active --quiet fail2ban 2>/dev/null && f2b_state="正在运行"
      warn "检测到 Fail2ban ${f2b_state}但 ${F2B_CONF} 非 Foxvps 托管，未自动修改；请手动更新 Fail2ban [sshd] port 为 ${synced_ports} 并重启 fail2ban"
    fi
  fi

  warn "请保持当前窗口不断开，另开新终端测试: ssh -p ${port} root@你的VPS_IP"
  if [ "$old_ports" != "$port" ] && ufw_is_active; then
    local del_hint="22"
    is_uint "$old_ports" && del_hint="$old_ports"
    info "确认新端口登录成功后，再手动删除旧端口规则（例: ufw delete allow ${del_hint}/tcp）"
  fi
}

# ── 7. ssh-key（可选：导入公钥 / 防锁死关闭密码登录）────────────────────────
ak_has_cloudinit_stub() {
  local ak="${1:-/root/.ssh/authorized_keys}"
  [ -f "$ak" ] && [ ! -L "$ak" ] || return 1
  LC_ALL=C grep -qiE 'command="[^"]*(Please login as the user|exit 142)' "$ak" 2>/dev/null
}

extract_ssh_key_blob() {
  local line="$1"
  printf '%s\n' "$line" | LC_ALL=C awk '
    NF >= 2 \
      && $1 ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)$/ \
      && $2 ~ /^[A-Za-z0-9+\/]+(=|==)?$/ \
      && substr($2, 1, 4) == "AAAA" \
      && length($2) >= 32 \
      && (length($2) % 4) == 0 {
        print $2
        exit
      }
  ' || true
}

_ssh_match_pattern() {
  local str="$1" pat="$2" re="^" len i=0 ch
  len="${#pat}"
  while [ "$i" -lt "$len" ]; do
    ch="${pat:$i:1}"
    case "$ch" in
      '*') re+=".*" ;;
      '?') re+="." ;;
      '['|']'|'('|')'|'{'|'}'|'.'|'+'|'^'|'$'|'|'|'\') re+="\\${ch}" ;;
      *)   re+="$ch" ;;
    esac
    i=$(( i + 1 ))
  done
  re+="$"
  [[ "$str" =~ $re ]]
}

ssh_host_matches_single() {
  local ip hpat="$2" mode="${3:-allow}" rc=0
  local ip_base="" ip_zone="" pat_base="" pat_zone="" addr_part="" pfx=""
  ip="$(normalize_client_ip "$1")"
  [ "$hpat" = "*" ] && return 0
  if [ -z "$ip" ]; then
    [ "$mode" = "deny" ] && return 0 || return 1
  fi
  if [[ "$ip" == *%* ]]; then
    ip_base="${ip%%\%*}"
    ip_zone="${ip#*\%}"
  else
    ip_base="$ip"
  fi
  pat_base="$hpat"
  if [[ "$pat_base" == */* ]]; then
    pfx="${pat_base#*/}"
    addr_part="${pat_base%%/*}"
    if [[ "$addr_part" == *%* ]]; then
      pat_zone="${addr_part#*\%}"
      pat_base="${addr_part%%\%*}/${pfx}"
    fi
  elif [[ "$pat_base" == *%* ]]; then
    pat_zone="${pat_base#*\%}"
    pat_base="${pat_base%%\%*}"
  fi
  if [ -n "$pat_zone" ]; then
    if [ -n "$ip_zone" ]; then
      [ "$ip_zone" = "$pat_zone" ] || return 1
    elif [ "$mode" = "allow" ]; then
      return 1
    fi
  fi
  if [[ "$pat_base" == */* ]] || { [[ "$pat_base" == *:* ]] && [[ "$pat_base" != *[\*\?]* ]]; }; then
    if command -v python3 >/dev/null 2>&1; then
    python3 -c '
import ipaddress, sys
try:
    raw_addr = ipaddress.ip_address(sys.argv[1])
    addr = getattr(raw_addr, "ipv4_mapped", None) or raw_addr
    net = ipaddress.ip_network(sys.argv[2], strict=False)
except (ValueError, TypeError):
    sys.exit(2)
# OpenSSH canohost.c:ipv64_normalise_mapped + addr.c:addr_netmatch:
# IPv4-mapped IPv6 peers normalize to AF_INET and never match any AF_INET6 address/CIDR (::/0..::/96, ::ffff:...).
hit = (addr.version == net.version and addr in net)
sys.exit(0 if hit else 1)
' "$ip_base" "$pat_base" >/dev/null 2>&1 || rc=$?
      case "$rc" in
        0) return 0 ;;
        1) return 1 ;;
        *) [ "$mode" = "deny" ] && return 0 || return 1 ;;
      esac
    else
      if [[ "$ip_base" != *:* ]] && [[ "$pat_base" == *:* ]]; then
        return 1
      fi
      if [[ "$ip_base" == *:* ]] && [[ "$pat_base" != *:* ]] && [[ "$pat_base" =~ ^[0-9.]+/[0-9]+$ ]]; then
        return 1
      fi
      if [[ "$pat_base" != */* ]] && [[ "$pat_base" == *:* ]] && [[ "$ip_base" == *:* ]]; then
        local w_ip="" w_pat=""
        if w_ip="$(_ipv6_expand_words_awk "$ip_base")" && w_pat="$(_ipv6_expand_words_awk "$pat_base")"; then
          [ "$w_ip" = "$w_pat" ] && return 0 || return 1
        fi
      fi
      [ "$mode" = "deny" ] && return 0 || return 1
    fi
  fi
  if [[ "$pat_base" =~ [a-zA-Z] ]] && [[ "$pat_base" != *:* ]]; then
    [ "$mode" = "deny" ] && return 0 || return 1
  fi
  if [[ "$pat_base" == *:* ]] && [[ "$ip_base" == *:* ]] && ! command -v python3 >/dev/null 2>&1; then
    [ "$mode" = "deny" ] && return 0 || return 1
  fi
  _ssh_match_pattern "$(ascii_lower "$ip_base")" "$(ascii_lower "$pat_base")"
}

ssh_host_matches_list() {
  local ip="$1" hlist="$2" mode="${3:-allow}" pos=0 neg=0 neg_mode sub
  local -a parts=()
  IFS=',' read -r -a parts <<< "$hlist"
  if [ "$mode" = "allow" ]; then
    neg_mode="deny"
  else
    neg_mode="allow"
  fi
  for sub in "${parts[@]}"; do
    # Matches OpenSSH match_pattern_list() (strsep on ','): do not trim whitespace so " !ip" is not treated as negation.
    [ -n "$sub" ] || continue
    if [[ "$sub" == !* ]]; then
      sub="${sub#!}"
      if ssh_host_matches_single "$ip" "$sub" "$neg_mode"; then
        neg=1
      fi
    elif ssh_host_matches_single "$ip" "$sub" "$mode"; then
      pos=1
    fi
  done
  [ "$pos" -eq 1 ] && [ "$neg" -eq 0 ]
}

_split_ak_options() {
  local s="$1" len i=0 ch in_q=0 rest first_tok
  _AK_OPTS=""
  _AK_KEY=""
  s="${s#"${s%%[![:space:]]*}"}"
  first_tok="${s%%[[:space:]]*}"
  case "$first_tok" in
    ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)
      _AK_KEY="$s"
      return 0
      ;;
  esac
  len="${#s}"
  while [ "$i" -lt "$len" ]; do
    ch="${s:$i:1}"
    # Matches OpenSSH misc.c:opt_dequote(): only \" is escaped inside quotes; \\ is literal.
    if [ "$in_q" -eq 1 ] && [ "$ch" = "\\" ] && [ $(( i + 1 )) -lt "$len" ] && [ "${s:$(( i + 1 )):1}" = '"' ]; then
      i=$(( i + 2 ))
      continue
    elif [ "$ch" = '"' ]; then
      in_q=$(( 1 - in_q ))
    elif [ "$in_q" -eq 0 ] && [[ "$ch" =~ [[:space:]] ]]; then
      _AK_OPTS="${s:0:$i}"
      rest="${s:$i}"
      _AK_KEY="${rest#"${rest%%[![:space:]]*}"}"
      return 0
    fi
    i=$(( i + 1 ))
  done
  _AK_OPTS="$s"
  return 0
}

_ak_unquote_opt_val() {
  local raw="$1" len i=1 ch out="" closed=0
  _AK_UNQUOTED=""
  len="${#raw}"
  [ "$len" -ge 2 ] || return 1
  [ "${raw:0:1}" = '"' ] || return 1
  # Matches OpenSSH misc.c:opt_dequote(): only \" is escaped inside quotes; \\ is literal.
  while [ "$i" -lt "$len" ]; do
    ch="${raw:$i:1}"
    if [ "$ch" = "\\" ] && [ $(( i + 1 )) -lt "$len" ] && [ "${raw:$(( i + 1 )):1}" = '"' ]; then
      out+='"'
      i=$(( i + 2 ))
      continue
    elif [ "$ch" = '"' ]; then
      [ "$i" -eq $(( len - 1 )) ] || return 1
      closed=1
      break
    else
      out+="$ch"
      i=$(( i + 1 ))
    fi
  done
  [ "$closed" -eq 1 ] || return 1
  _AK_UNQUOTED="$out"
  return 0
}

_ak_expiry_is_valid_future() {
  local raw="$1" ts now use_utc=0 _AK_UNQUOTED=""
  _ak_unquote_opt_val "$raw" || return 1
  raw="$_AK_UNQUOTED"
  # Matches OpenSSH misc.c:parse_absolute_time(): accepts trailing Z or UTC (case-insensitive).
  if [[ "$raw" =~ [Zz]$ ]]; then
    use_utc=1
    raw="${raw%?}"
  elif [[ "$raw" =~ [Uu][Tt][Cc]$ ]]; then
    use_utc=1
    raw="${raw%???}"
  fi
  if [[ "$raw" =~ ^[0-9]{8}$ ]]; then
    ts="${raw}000000"
  elif [[ "$raw" =~ ^[0-9]{12}$ ]]; then
    ts="${raw}00"
  elif [[ "$raw" =~ ^[0-9]{14}$ ]]; then
    ts="$raw"
  else
    return 1
  fi
  local fmt_dt="${ts:0:4}-${ts:4:2}-${ts:6:2} ${ts:8:2}:${ts:10:2}:${ts:12:2}" parsed=""
  if LC_ALL=C date -u -d "2000-01-01 00:00:00" +%Y >/dev/null 2>&1; then
    if [ "$use_utc" -eq 1 ]; then
      parsed="$(LC_ALL=C date -u -d "$fmt_dt" +%Y%m%d%H%M%S 2>/dev/null || true)"
    else
      parsed="$(LC_ALL=C date -d "$fmt_dt" +%Y%m%d%H%M%S 2>/dev/null || true)"
    fi
    [ "$parsed" = "$ts" ] || return 1
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import datetime, sys; datetime.datetime.strptime(sys.argv[1], "%Y%m%d%H%M%S")' "$ts" >/dev/null 2>&1 || return 1
  else
    return 1
  fi
  if [ "$use_utc" -eq 1 ]; then
    now="$(date -u +%Y%m%d%H%M%S 2>/dev/null || echo 99999999999999)"
  else
    now="$(date +%Y%m%d%H%M%S 2>/dev/null || echo 99999999999999)"
  fi
  [[ "$ts" > "$now" ]]
}

_user_can_read_file() {
  local u="$1" f="$2" uid gid
  [ "$u" = "root" ] && { [ -r "$f" ]; return $?; }
  if command -v setpriv >/dev/null 2>&1; then
    uid="$(id -u "$u" 2>/dev/null || true)"
    gid="$(id -g "$u" 2>/dev/null || true)"
    [ -n "$uid" ] && [ -n "$gid" ] && setpriv --reuid="$uid" --regid="$gid" --init-groups test -r "$f" 9>&- 2>/dev/null && return 0
    return 1
  elif command -v runuser >/dev/null 2>&1; then
    runuser -u "$u" -- test -r "$f" 9>&- 2>/dev/null
  elif command -v su >/dev/null 2>&1; then
    su -s /bin/sh "$u" -c 'test -r "$1"' _ "$f" 9>&- 2>/dev/null
  else
    return 1
  fi
}

_ak_permit_is_valid() {
  local spec="$1" allow_bare="${2:-0}" host="" port="" rest="" p_nz=""
  [ -n "$spec" ] || return 1
  # Matches OpenSSH auth-options.c:handle_permit() + misc.c:hpdelim2() + a2port()
  if [ "$allow_bare" -eq 1 ] && [[ "$spec" != *:* ]]; then
    spec="*:${spec}"
  fi
  if [[ "$spec" == \[* ]]; then
    [[ "$spec" == *\]* ]] || return 1
    host="${spec%%\]*}]"
    rest="${spec#"$host"}"
    case "$rest" in
      :*|/*) port="${rest:1}" ;;
      *) return 1 ;;
    esac
  else
    case "$spec" in
      *:*|*/*)
        local idx_c=-1 idx_s=-1 _pc _ps
        if [[ "$spec" == *:* ]]; then _pc="${spec%%:*}"; idx_c="${#_pc}"; fi
        if [[ "$spec" == */* ]]; then _ps="${spec%%/*}"; idx_s="${#_ps}"; fi
        if [ "$idx_c" -ge 0 ] && { [ "$idx_s" -lt 0 ] || [ "$idx_c" -lt "$idx_s" ]; }; then
          host="${spec:0:$idx_c}"
          port="${spec:$(( idx_c + 1 ))}"
        else
          host="${spec:0:$idx_s}"
          port="${spec:$(( idx_s + 1 ))}"
        fi
        ;;
      *) return 1 ;;
    esac
  fi
  [ "${#host}" -lt 1025 ] || return 1
  [ -n "$port" ] || return 1
  if [ "$port" = "*" ]; then
    return 0
  fi
  local port_s=""
  port_s="${port#"${port%%[![:space:]]*}"}"
  port_s="${port_s#+}"
  if [[ "$port_s" =~ ^[0-9]+$ ]]; then
    p_nz="${port_s#${port_s%%[!0]*}}"
    [ -n "$p_nz" ] || return 1
    [ "${#p_nz}" -le 5 ] && [ "$(( 10#$p_nz ))" -ge 1 ] && [ "$(( 10#$p_nz ))" -le 65535 ]
    return $?
  fi
  if [[ "$port" =~ ^[A-Za-z0-9._+-]+$ ]] && command -v getent >/dev/null 2>&1; then
    local svc_line svc_port
    svc_line="$(LC_ALL=C getent services "${port}/tcp" 2>/dev/null || true)"
    svc_port="$(printf '%s\n' "$svc_line" | awk 'NR==1 { split($2, a, "/"); print a[1] }')"
    if [[ "$svc_port" =~ ^[0-9]+$ ]] && [ "${#svc_port}" -le 5 ] && [ "$(( 10#$svc_port ))" -ge 1 ] && [ "$(( 10#$svc_port ))" -le 65535 ]; then
      return 0
    fi
  fi
  return 1
}

has_valid_authorized_key() {
  local ak="${1:-/root/.ssh/authorized_keys}" client_ip="${2:-}" use_shared_shadow="${3:-0}"
  local line blob shadowed=" " key_ok=0 _AK_OPTS="" _AK_KEY="" _AK_UNQUOTED=""
  local i len ch in_q cur opt opt_l val is_restricted has_cmd allow_pty skip_line seen_from seen_cmd seen_principals from_mismatch from_val=""
  [ "$use_shared_shadow" -eq 1 ] && shadowed="${_AK_SHADOWED:- }"
  [ -f "$ak" ] && [ ! -L "$ak" ] && [ -s "$ak" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    _split_ak_options "$line"
    [ -n "$_AK_KEY" ] || continue
    case "${_AK_KEY%%[[:space:]]*}" in
      ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) ;;
      *) continue ;;
    esac
    blob="$(extract_ssh_key_blob "$_AK_KEY")"
    [ -n "$blob" ] || continue
    is_restricted=0; has_cmd=0; allow_pty=1; skip_line=0; seen_from=0; seen_cmd=0; seen_principals=0; from_mismatch=0; from_val=""
    if [ -n "$_AK_OPTS" ]; then
      local -a _ak_opts=()
      len="${#_AK_OPTS}"; i=0; in_q=0; cur=""
      while [ "$i" -lt "$len" ]; do
        ch="${_AK_OPTS:$i:1}"
        if [ "$in_q" -eq 1 ] && [ "$ch" = "\\" ] && [ $(( i + 1 )) -lt "$len" ] && [ "${_AK_OPTS:$(( i + 1 )):1}" = '"' ]; then
          cur+='\"'
          i=$(( i + 2 ))
          continue
        elif [ "$ch" = '"' ]; then
          cur+="$ch"; in_q=$(( 1 - in_q ))
        elif [ "$ch" = ',' ] && [ "$in_q" -eq 0 ]; then
          _ak_opts+=("$cur"); cur=""
        else
          cur+="$ch"
        fi
        i=$(( i + 1 ))
      done
      _ak_opts+=("$cur")
      if [ "$in_q" -ne 0 ]; then
        skip_line=1
      else
        for opt in "${_ak_opts[@]}"; do
          [ -n "$opt" ] || { skip_line=1; break; }
          opt_l="$(ascii_lower "$opt")"
          # Allowlist matches upstream OpenSSH auth-options.c:sshauthopt_parse()
          case "$opt_l" in
            command=*)
              if [ "$seen_cmd" -eq 1 ]; then
                skip_line=1; break
              fi
              seen_cmd=1
              _AK_UNQUOTED=""
              if _ak_unquote_opt_val "${opt#*=}"; then
                has_cmd=1
              else
                skip_line=1; break
              fi
              ;;
            no-pty|restrict)
              allow_pty=0
              ;;
            pty)
              allow_pty=1
              ;;
            cert-authority)
              skip_line=1; break
              ;;
            no-port-forwarding|port-forwarding|no-agent-forwarding|agent-forwarding|no-x11-forwarding|x11-forwarding|no-user-rc|user-rc|no-touch-required|touch-required|verify-required|no-verify-required)
              ;;
            expiry-time=*)
              # OpenSSH auth-options.c takes min(expiry-time), so every expiry-time= must be valid and in the future
              if ! _ak_expiry_is_valid_future "${opt#*=}"; then
                skip_line=1; break
              fi
              ;;
            from=*)
              if [ "$seen_from" -eq 1 ]; then
                skip_line=1; break
              fi
              seen_from=1
              val="${opt#*=}"
              _AK_UNQUOTED=""
              if ! _ak_unquote_opt_val "$val"; then
                skip_line=1; break
              fi
              from_val="$_AK_UNQUOTED"
              if ! ssh_host_matches_list "$client_ip" "$from_val" allow; then
                from_mismatch=1
              fi
              ;;
            principals=*)
              if [ "$seen_principals" -eq 1 ]; then
                skip_line=1; break
              fi
              seen_principals=1
              _AK_UNQUOTED=""
              if ! _ak_unquote_opt_val "${opt#*=}"; then
                skip_line=1; break
              fi
              ;;
            environment=*)
              _AK_UNQUOTED=""
              # Matches OpenSSH misc.c:valid_env_name()
              if ! _ak_unquote_opt_val "${opt#*=}" || [[ ! "$_AK_UNQUOTED" =~ ^[A-Za-z0-9_]+= ]]; then
                skip_line=1; break
              fi
              ;;
            permitopen=*)
              _AK_UNQUOTED=""
              if ! _ak_unquote_opt_val "${opt#*=}" || ! _ak_permit_is_valid "$_AK_UNQUOTED" 0; then
                skip_line=1; break
              fi
              ;;
            permitlisten=*)
              _AK_UNQUOTED=""
              if ! _ak_unquote_opt_val "${opt#*=}" || ! _ak_permit_is_valid "$_AK_UNQUOTED" 1; then
                skip_line=1; break
              fi
              ;;
            tunnel=*)
              _AK_UNQUOTED=""
              if ! _ak_unquote_opt_val "${opt#*=}"; then
                skip_line=1; break
              fi
              if [ "$(ascii_lower "$_AK_UNQUOTED")" != "any" ]; then
                local _tun_s="" _tun_nz=""
                # Matches OpenSSH misc.c:a2tun() via strtonum(0..SSH_TUNID_MAX) / strtoll():
                # leading ASCII whitespace, optional '+', or '-0' (all-zero negative), range 0..2147483645.
                _tun_s="${_AK_UNQUOTED#"${_AK_UNQUOTED%%[![:space:]]*}"}"
                if [[ "$_tun_s" == -* ]]; then
                  _tun_s="${_tun_s#-}"
                  if [[ ! "$_tun_s" =~ ^0+$ ]]; then
                    skip_line=1; break
                  fi
                else
                  _tun_s="${_tun_s#+}"
                  if [[ ! "$_tun_s" =~ ^[0-9]+$ ]]; then
                    skip_line=1; break
                  fi
                  _tun_nz="${_tun_s#${_tun_s%%[!0]*}}"
                  [ -n "$_tun_nz" ] || _tun_nz="0"
                  # OpenSSH misc.h: SSH_TUNID_MAX = SSH_TUNID_ANY - 2 = 2147483645 (2147483646=ERR, 2147483647=ANY)
                  if [ "${#_tun_nz}" -gt 10 ] || [ "$(( 10#$_tun_nz ))" -gt 2147483645 ]; then
                    skip_line=1; break
                  fi
                fi
              fi
              ;;
            *)
              skip_line=1; break
              ;;
          esac
        done
      fi
      if [ "$has_cmd" -eq 1 ] || [ "$allow_pty" -eq 0 ]; then
        is_restricted=1
      fi
    fi
    if [ "$skip_line" -eq 1 ]; then
      continue
    fi
    if [ "$from_mismatch" -eq 1 ]; then
      # Shadow conservatively when from= could still match client_ip (e.g. empty IP, hostname, CIDR/wildcard without python3, zone-scoped IPv6).
      if [ "$is_restricted" -eq 1 ] && ssh_host_matches_list "$client_ip" "$from_val" deny; then
        shadowed+="${blob} "
      fi
      continue
    fi
    if [ "$is_restricted" -eq 1 ]; then
      shadowed+="${blob} "
      continue
    fi
    case "$shadowed" in
      *" ${blob} "*) continue ;;
    esac
    if command -v ssh-keygen >/dev/null 2>&1; then
      if printf '%s\n' "$_AK_KEY" | ssh-keygen -lf - >/dev/null 2>&1; then
        key_ok=1
        break
      fi
    else
      key_ok=1
      break
    fi
  done < "$ak"
  [ "$use_shared_shadow" -eq 1 ] && _AK_SHADOWED="$shadowed"
  [ "$key_ok" -eq 1 ]
}

cmd_ssh_key() {
  need_root; take_lock
  local pubkey="" disable_pw=0 yes=0 target_user="root" user_explicit=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --pubkey) [ $# -ge 2 ] || die "$1 需要参数值"; pubkey="$2"; shift 2 ;;
      --user) [ $# -ge 2 ] || die "$1 需要参数值"; target_user="$2"; user_explicit=1; shift 2 ;;
      --disable-password) disable_pw=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  local cfg_root permit_root="" root_stub=0
  cfg_root="$(sshd_dump_config)"
  permit_root="$(printf '%s\n' "$cfg_root" | awk '$1=="permitrootlogin"{print $2; exit}')"
  ak_has_cloudinit_stub /root/.ssh/authorized_keys && root_stub=1

  if [ "$user_explicit" -eq 0 ] && [ "$target_user" = "root" ] \
    && { [ "$permit_root" = "no" ] || [ "$permit_root" = "forced-commands-only" ] || [ "$root_stub" -eq 1 ]; }; then
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
      target_user="$SUDO_USER"
      info "检测到 root 登录受限（PermitRootLogin=${permit_root:-?}，cloud-init 占位=${root_stub}），已自动切换目标用户为 ${target_user}"
    elif [ "$disable_pw" -eq 1 ] || [ -n "$pubkey" ]; then
      die "检测到 root 登录受限（PermitRootLogin=${permit_root:-?} 或含 cloud-init 禁用占位），请显式传入 --user <可登录用户名>"
    fi
  fi

  local pw_entry target_home ssh_dir ak_file
  pw_entry="$(getent passwd "$target_user" 2>/dev/null || true)"
  [ -n "$pw_entry" ] || die "用户不存在: ${target_user}"
  target_home="$(printf '%s' "$pw_entry" | cut -d: -f6)"
  [ -n "$target_home" ] && [ -d "$target_home" ] && [ ! -L "$target_home" ] || die "用户主目录无效或为符号链接: ${target_home}"
  ssh_dir="${target_home}/.ssh"
  ak_file="${ssh_dir}/authorized_keys"

  if [ -n "$pubkey" ]; then
    case "$pubkey" in
      *$'\n'*|*$'\r'*) die "公钥不能包含换行符" ;;
      -*) die "公钥不能以 '-' 开头" ;;
    esac
    if command -v ssh-keygen >/dev/null 2>&1; then
      printf '%s\n' "$pubkey" | ssh-keygen -lf - >/dev/null 2>&1 || die "公钥格式校验失败（ssh-keygen 拒绝），请确认是 .pub 文件里的整行内容"
    else
      [ -n "$(extract_ssh_key_blob "$pubkey")" ] || die "公钥格式无效，应为 id_ed25519.pub 等文件里的整行内容"
    fi
    [ ! -L "$ssh_dir" ] || die "拒绝写入: ${ssh_dir} 是符号链接"
    [ ! -L "$ak_file" ] || die "拒绝写入: ${ak_file} 是符号链接"
    if [ "$target_user" = "root" ]; then
      mkdir -p "$ssh_dir" && chmod 700 "$ssh_dir" \
        || die "创建或设置 ${ssh_dir} 权限失败（可能为只读文件系统或权限受限）"
      [ -f "$ak_file" ] || : > "$ak_file" || die "创建 ${ak_file} 失败（可能为只读文件系统或磁盘已满）"
      chmod 600 "$ak_file" || die "设置 ${ak_file} 权限失败"
      if PK="$pubkey" LC_ALL=C awk '{sub(/\r$/, ""); if ($0 == ENVIRON["PK"]) hit=1} END{exit !hit}' "$ak_file" 2>/dev/null; then
        info "该公钥已存在于 ${ak_file}"
      else
        append_line_safe "$ak_file" "$pubkey" && chmod 600 "$ak_file" \
          || die "写入 ${ak_file} 失败（可能为只读文件系统、磁盘已满或文件被 chattr +i 锁定）"
        ok "已写入公钥到 ${ak_file}"
      fi
    else
      local write_rc=0
      runuser -u "$target_user" -- sh -c '
        set -eu
        umask 077
        d="$1"; f="$2"; k="$3"
        [ ! -L "$d" ] || { echo "SYMLINK_DIR" >&2; exit 2; }
        mkdir -p "$d"
        chmod 700 "$d"
        [ ! -L "$f" ] || { echo "SYMLINK_FILE" >&2; exit 2; }
        [ -f "$f" ] || : > "$f"
        chmod 600 "$f"
        if PK="$k" LC_ALL=C awk '\''{sub(/\r$/, ""); if ($0 == ENVIRON["PK"]) hit=1} END{exit !hit}'\'' "$f"; then
          exit 10
        fi
        if [ -s "$f" ] && [ "$(tail -c 1 "$f" | wc -l | tr -d " ")" -eq 0 ]; then
          printf "\n" >> "$f"
        fi
        printf "%s\n" "$k" >> "$f"
        chmod 600 "$f"
      ' _ "$ssh_dir" "$ak_file" "$pubkey" 9>&- || write_rc=$?
      case "$write_rc" in
        0)  ok "已安全降权写入公钥到 ${ak_file}" ;;
        10) info "该公钥已存在于 ${ak_file}" ;;
        *)  die "写入 ${ak_file} 失败（可能存在符号链接或目录权限异常）" ;;
      esac
    fi
  fi

  if [ "$disable_pw" -eq 1 ]; then
    _ssh_user_host_matches() {
      local user="$1" client_ip="$2" pat="$3" mode="${4:-allow}" upat hpat
      if [[ "$pat" == *@* ]]; then
        upat="${pat%%@*}"
        hpat="${pat#*@}"
        _ssh_match_pattern "$user" "$upat" || return 1
        ssh_host_matches_list "$client_ip" "$hpat" "$mode"
        return $?
      else
        _ssh_match_pattern "$user" "$pat"
      fi
    }
    _expand_ssh_ak_path() {
      local tok="$1" home="$2" user="$3" uid="$4" out="" i=0 len=0 ch nxt
      len="${#tok}"
      while [ "$i" -lt "$len" ]; do
        ch="${tok:$i:1}"
        if [ "$ch" = "%" ] && [ $(( i + 1 )) -lt "$len" ]; then
          nxt="${tok:$(( i + 1 )):1}"
          case "$nxt" in
            %) out+="%"; i=$(( i + 2 )); continue ;;
            h) out+="$home"; i=$(( i + 2 )); continue ;;
            u) out+="$user"; i=$(( i + 2 )); continue ;;
            U) out+="$uid"; i=$(( i + 2 )); continue ;;
          esac
        fi
        out+="$ch"
        i=$(( i + 1 ))
      done
      printf '%s' "$out"
    }
    _check_strict_modes_path() {
      local path="$1" allow_uid="$2" puid pmode
      [ -e "$path" ] || return 1
      [ ! -L "$path" ] || return 1
      puid="$(stat -c '%u' "$path" 2>/dev/null || echo -1)"
      pmode="$(stat -c '%a' "$path" 2>/dev/null || echo 777)"
      if [ "$puid" -ne "$allow_uid" ] && [ "$puid" -ne 0 ]; then
        return 1
      fi
      (( (8#$pmode & 8#022) == 0 )) || return 1
      return 0
    }
    _check_strict_modes_tree() {
      local target="$1" home="$2" allow_uid="$3" cur parent
      local norm_home="${home%/}"
      [ -n "$norm_home" ] || norm_home="/"
      _check_strict_modes_path "$target" "$allow_uid" || return 1
      cur="$target"
      while true; do
        parent="$(dirname "$cur")"
        _check_strict_modes_path "$parent" "$allow_uid" || return 1
        # Matches OpenSSH misc.c:safe_path() (comparehome): stops walking ancestors once pw_dir is checked.
        if [ "$parent" = "$norm_home" ] || [ "$parent" = "/" ] || [ "$parent" = "$cur" ]; then
          break
        fi
        cur="$parent"
      done
      return 0
    }

    local probe_addr="203.0.113.1" client_ip="" ctx_valid_ak="" valid_ak=""
    client_ip="$(detect_ssh_client_ip)"
    [ -n "$client_ip" ] && probe_addr="$client_ip"

    local -a ma_files=()
    local maf
    while IFS= read -r maf; do
      [ -n "$maf" ] && ma_files+=("$maf")
    done < <(_sshd_list_config_files)
    if [ "${#ma_files[@]}" -gt 0 ] && LC_ALL=C awk '
      {
        line = tolower($0)
        sub(/\r$/, "", line)
        sub(/^[[:space:]]+/, "", line)
        if (line ~ /^#/) next
        if (line ~ /^match([[:space:]]*=[[:space:]]*|[[:space:]]+)/) {
          sub(/#.*$/, "", line)
          if (line ~ /(^|[[:space:]=,])address([[:space:]]*=[[:space:]]*|[[:space:]]+)/) hit = 1
        }
      }
      END { exit !hit }
    ' "${ma_files[@]}" 2>/dev/null; then
      warn "检测到 sshd 配置存在 Match Address 规则，请确认公网来源 IP 仍允许 ${target_user} 使用公钥登录"
    fi

    _verify_ssh_context() {
      local p_ip="$1" chk_cip="$2" ctx_label="$3"
      local cfg_u pr_u pk_u auth_methods strict_m ak_cfg deny_users allow_users deny_groups allow_groups
      local target_uid target_groups pat grp
      local -a am_toks=() ak_raw_toks=() ak_candidates=()
      local am_ok=0 am_item tok resolved
      ctx_valid_ak=""

      if ! cfg_u="$(LC_ALL=C sshd -T -C "user=${target_user},host=remote.invalid,addr=${p_ip}" 2>/dev/null)" || [ -z "$cfg_u" ]; then
        unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
        die "[${ctx_label}] 无法通过 sshd -T -C 校验用户 ${target_user} 的生效 SSH 配置，已拒绝关闭密码登录（防锁死）"
      fi
      pr_u="$(printf '%s\n' "$cfg_u" | awk '$1=="permitrootlogin"{print $2; exit}')"
      pk_u="$(printf '%s\n' "$cfg_u" | awk '$1=="pubkeyauthentication"{print $2; exit}')"
      auth_methods="$(printf '%s\n' "$cfg_u" | LC_ALL=C awk '$1=="authenticationmethods"{for(i=2;i<=NF;i++) printf "%s%s",(i>2?" ":""),tolower($i); exit}')"
      strict_m="$(printf '%s\n' "$cfg_u" | awk '$1=="strictmodes"{print $2; exit}')"
      ak_cfg="$(printf '%s\n' "$cfg_u" | awk '$1=="authorizedkeysfile"{for(i=2;i<=NF;i++) printf "%s%s",(i>2?" ":""),$i; exit}')"
      deny_users="$(printf '%s\n' "$cfg_u" | awk '$1=="denyusers"{for(i=2;i<=NF;i++) print $i}')"
      allow_users="$(printf '%s\n' "$cfg_u" | awk '$1=="allowusers"{for(i=2;i<=NF;i++) print $i}')"
      deny_groups="$(printf '%s\n' "$cfg_u" | awk '$1=="denygroups"{for(i=2;i<=NF;i++) print $i}')"
      allow_groups="$(printf '%s\n' "$cfg_u" | awk '$1=="allowgroups"{for(i=2;i<=NF;i++) print $i}')"

      if [ "$target_user" = "root" ] && { [ "$pr_u" = "no" ] || [ "$pr_u" = "forced-commands-only" ]; }; then
        unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
        die "[${ctx_label}] PermitRootLogin=${pr_u}，不能仅凭 root 关闭密码登录（请传 --user <可登录用户>）"
      fi
      if [ "$pk_u" = "no" ]; then
        unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
        die "[${ctx_label}] PubkeyAuthentication=no，请先开启公钥认证后再关闭密码登录"
      fi
      if [ -n "$auth_methods" ]; then
        read -r -a am_toks <<< "$auth_methods"
        for am_item in "${am_toks[@]}"; do
          if [ "$am_item" = "any" ] || [ "$am_item" = "publickey" ]; then
            am_ok=1
            break
          fi
        done
        if [ "$am_ok" -ne 1 ]; then
          unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
          die "[${ctx_label}] 检测到 AuthenticationMethods=${auth_methods}（要求多因素或非单公钥认证），关闭密码/键盘交互认证会导致 SSH 锁死，已拒绝操作"
        fi
      fi
      if [ -n "$deny_users" ]; then
        while IFS= read -r pat; do
          [ -n "$pat" ] || continue
          if _ssh_user_host_matches "$target_user" "$chk_cip" "$pat" deny; then
            unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
            die "[${ctx_label}] 检测到 DenyUsers 规则 (${pat}) 禁止用户 ${target_user} 登录，已拒绝关闭密码登录"
          fi
        done <<< "$deny_users"
      fi
      if [ -n "$allow_users" ]; then
        local allow_pos=0 allow_neg=0
        while IFS= read -r pat; do
          [ -n "$pat" ] || continue
          if [[ "$pat" == !* ]]; then
            if _ssh_user_host_matches "$target_user" "$chk_cip" "${pat#!}" deny; then
              allow_neg=1
            fi
          elif _ssh_user_host_matches "$target_user" "$chk_cip" "$pat" allow; then
            allow_pos=1
          fi
        done <<< "$allow_users"
        if [ "$allow_neg" -eq 1 ] || [ "$allow_pos" -ne 1 ]; then
          unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
          die "[${ctx_label}] 检测到 AllowUsers 限制且未匹配当前用户/来源或命中否定规则 (${target_user}@${chk_cip:-unknown})，已拒绝关闭密码登录"
        fi
      fi
      target_groups="$(id -Gn "$target_user" 2>/dev/null || true)"
      if [ -n "$deny_groups" ] && [ -n "$target_groups" ]; then
        while IFS= read -r pat; do
          [ -n "$pat" ] || continue
          for grp in $target_groups; do
            if _ssh_match_pattern "$grp" "$pat"; then
              unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
              die "[${ctx_label}] 检测到 DenyGroups 规则 (${pat}) 命中用户组 ${grp}，已拒绝关闭密码登录"
            fi
          done
        done <<< "$deny_groups"
      fi
      if [ -n "$allow_groups" ]; then
        local grp_pos=0 grp_neg=0
        while IFS= read -r pat; do
          [ -n "$pat" ] || continue
          for grp in $target_groups; do
            if [[ "$pat" == !* ]]; then
              if _ssh_match_pattern "$grp" "${pat#!}"; then
                grp_neg=1
              fi
            elif _ssh_match_pattern "$grp" "$pat"; then
              grp_pos=1
            fi
          done
        done <<< "$allow_groups"
        if [ "$grp_neg" -eq 1 ] || [ "$grp_pos" -ne 1 ]; then
          unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
          die "[${ctx_label}] 检测到 AllowGroups 限制且未匹配用户 ${target_user} 的用户组或命中否定规则，已拒绝关闭密码登录"
        fi
      fi

      target_uid="$(id -u "$target_user" 2>/dev/null || echo -1)"
      [ -n "$ak_cfg" ] || ak_cfg=".ssh/authorized_keys .ssh/authorized_keys2"
      read -r -a ak_raw_toks <<< "$ak_cfg"
      for tok in "${ak_raw_toks[@]}"; do
        [ -n "$tok" ] && [ "$tok" != "none" ] || continue
        resolved="$(_expand_ssh_ak_path "$tok" "$target_home" "$target_user" "$target_uid")"
        [[ "$resolved" == /* ]] || resolved="${target_home}/${resolved}"
        ak_candidates+=("$resolved")
      done
      local _AK_SHADOWED=" "
      for resolved in "${ak_candidates[@]}"; do
        [ -f "$resolved" ] && [ ! -L "$resolved" ] && [ -s "$resolved" ] || continue
        if ! _user_can_read_file "$target_user" "$resolved"; then
          warn "[${ctx_label}] 检测到用户 ${target_user} 无法读取 ${resolved}（或无法穿越父目录，例如文件/目录为 root:root 0600/0700），跳过该文件"
          continue
        fi
        if [ "$strict_m" != "no" ]; then
          if ! _check_strict_modes_tree "$resolved" "$target_home" "$target_uid"; then
            warn "[${ctx_label}] 检测到 ${resolved} 或其父目录属主/权限不满足 OpenSSH StrictModes（需归属 ${target_user}/root 且无组/其他写权限），跳过该文件"
            continue
          fi
        fi
        if has_valid_authorized_key "$resolved" "$chk_cip" 1; then
          ctx_valid_ak="$resolved"
          break
        fi
      done
      if [ -z "$ctx_valid_ak" ]; then
        unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context
        die "[${ctx_label}] 未检测到满足 OpenSSH StrictModes 且有效的公钥文件（已排除受限/过期/来源不匹配或带 command= 的条目），已拒绝关闭密码登录（防锁死）"
      fi
    }

    _verify_ssh_context "$probe_addr" "$client_ip" "当前来源(${probe_addr})"
    valid_ak="$ctx_valid_ak"
    if is_loopback_ip "$probe_addr"; then
      _verify_ssh_context "203.0.113.1" "203.0.113.1" "远端公网探测(203.0.113.1)"
    fi
    unset -f _ssh_user_host_matches _expand_ssh_ak_path _check_strict_modes_path _check_strict_modes_tree _verify_ssh_context

    warn "关闭密码登录前，请确认你已在新窗口通过密钥成功登录（用户: ${target_user}，公钥: ${valid_ak}）"
    require_confirm "确认关闭 SSH 密码登录（含键盘交互认证）？" n "$yes"
    take_snapshot

    local had_auth=0 auth_tmp="" created_auth_bak=0 auth_mutated=0 auth_reloaded=0 auth_sock_was_active=0
    _use_ssh_socket && auth_sock_was_active=1
    auth_tmp="$(mktemp -d)" || { cleanup_snapshot_if_idle; die "创建临时备份目录失败"; }
    if [ -f "$SSH_AUTH_CONF" ] || [ -L "$SSH_AUTH_CONF" ]; then
      had_auth=1
      if ! cp -a "$SSH_AUTH_CONF" "${auth_tmp}/auth.conf"; then
        rm -rf "$auth_tmp"
        cleanup_snapshot_if_idle
        die "备份 ${SSH_AUTH_CONF} 失败"
      fi
    fi

    _rollback_ssh_auth_attempt() {
      local auth_ok=1
      if [ "${auth_mutated:-0}" -eq 1 ]; then
        if [ "${had_auth:-0}" -eq 1 ] && { [ -f "${auth_tmp}/auth.conf" ] || [ -L "${auth_tmp}/auth.conf" ]; }; then
          if ! restore_file_atomic "${auth_tmp}/auth.conf" "$SSH_AUTH_CONF"; then
            warn "还原 ${SSH_AUTH_CONF} 失败"
            auth_ok=0
          fi
        else
          if ! rm -f "$SSH_AUTH_CONF"; then
            warn "移除 ${SSH_AUTH_CONF} 失败"
            auth_ok=0
          fi
        fi
      fi
      if [ "$auth_ok" -eq 1 ]; then
        if [ "${created_auth_bak:-0}" -eq 1 ]; then
          rm -f "$SSH_AUTH_BACKUP" "${SSH_AUTH_BACKUP}.absent"
        fi
        [ -n "${auth_tmp:-}" ] && rm -rf "$auth_tmp"
        cleanup_snapshot_if_idle
      else
        warn "SSH 认证配置回滚未完全成功，已保留临时备份目录（${auth_tmp:-无}）及相关备份以便手动恢复"
      fi
    }
    trap 'trap "" INT TERM; _rollback_ssh_auth_attempt; [ "${auth_reloaded:-0}" -eq 1 ] && { systemctl reload ssh 9>&- 2>/dev/null || systemctl reload sshd 9>&- 2>/dev/null || restart_ssh_daemon "${auth_sock_was_active:-0}" || true; }; unset -f _rollback_ssh_auth_attempt; exit 130' INT
    trap 'trap "" INT TERM; _rollback_ssh_auth_attempt; [ "${auth_reloaded:-0}" -eq 1 ] && { systemctl reload ssh 9>&- 2>/dev/null || systemctl reload sshd 9>&- 2>/dev/null || restart_ssh_daemon "${auth_sock_was_active:-0}" || true; }; unset -f _rollback_ssh_auth_attempt; exit 143' TERM

    mkdir -p "$BACKUP_DIR" /etc/ssh/sshd_config.d /run/sshd
    if [ ! -e "$SSH_AUTH_BACKUP" ] && [ ! -L "$SSH_AUTH_BACKUP" ] && [ ! -e "${SSH_AUTH_BACKUP}.absent" ]; then
      if [ "$had_auth" -eq 1 ]; then
        backup_file_atomic "$SSH_AUTH_CONF" "$SSH_AUTH_BACKUP" || { trap "" INT TERM; _rollback_ssh_auth_attempt; unset -f _rollback_ssh_auth_attempt; trap - INT TERM; die "保存首次 SSH 认证配置备份失败"; }
      else
        : > "${SSH_AUTH_BACKUP}.absent" || { trap "" INT TERM; _rollback_ssh_auth_attempt; unset -f _rollback_ssh_auth_attempt; trap - INT TERM; die "保存首次 SSH 认证配置空标记失败"; }
      fi
      created_auth_bak=1
    fi

    auth_mutated=1
    if ! write_file_atomic "$SSH_AUTH_CONF" 644 << 'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
    then
      trap "" INT TERM; _rollback_ssh_auth_attempt; unset -f _rollback_ssh_auth_attempt; trap - INT TERM
      die "写入 ${SSH_AUTH_CONF} 失败"
    fi
    if ! sshd -t 2>&1; then
      trap "" INT TERM; _rollback_ssh_auth_attempt; unset -f _rollback_ssh_auth_attempt; trap - INT TERM
      die "sshd 配置语法校验失败，已还原"
    fi
    auth_reloaded=1
    if ! (systemctl reload ssh 9>&- 2>/dev/null || systemctl reload sshd 9>&- 2>/dev/null || restart_ssh_daemon "$auth_sock_was_active"); then
      trap "" INT TERM; _rollback_ssh_auth_attempt; unset -f _rollback_ssh_auth_attempt
      (systemctl reload ssh 9>&- 2>/dev/null || systemctl reload sshd 9>&- 2>/dev/null || restart_ssh_daemon "$auth_sock_was_active") || true
      trap - INT TERM
      die "重载 SSH 失败，已还原原配置并尝试恢复 SSH 服务"
    fi
    local eff eff_ok=1 eff_remote=""
    eff="$(LC_ALL=C sshd -T -C "user=${target_user},host=remote.invalid,addr=${probe_addr}" 2>/dev/null | grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) ' || true)"
    printf '%s\n' "$eff"
    if ! printf '%s\n' "$eff" | grep -qx 'passwordauthentication no' \
      || { printf '%s\n' "$eff" | grep -q '^kbdinteractiveauthentication ' && ! printf '%s\n' "$eff" | grep -qx 'kbdinteractiveauthentication no'; }; then
      eff_ok=0
    fi
    if [ "$eff_ok" -eq 1 ] && is_loopback_ip "$probe_addr"; then
      eff_remote="$(LC_ALL=C sshd -T -C "user=${target_user},host=remote.invalid,addr=203.0.113.1" 2>/dev/null | grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) ' || true)"
      if ! printf '%s\n' "$eff_remote" | grep -qx 'passwordauthentication no' \
        || { printf '%s\n' "$eff_remote" | grep -q '^kbdinteractiveauthentication ' && ! printf '%s\n' "$eff_remote" | grep -qx 'kbdinteractiveauthentication no'; }; then
        eff_ok=0
        printf '%s\n' "$eff_remote"
      fi
    fi
    local neutral_user="nobody" neutral_addr="198.51.100.1" eff_neutral=""
    [ "$target_user" = "nobody" ] && neutral_user="foxvps-probe"
    [ "$probe_addr" = "198.51.100.1" ] && neutral_addr="203.0.113.1"
    if [ "$eff_ok" -eq 1 ]; then
      eff_neutral="$(LC_ALL=C sshd -T -C "user=${neutral_user},host=remote.invalid,addr=${neutral_addr}" 2>/dev/null | grep -E '^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication) ' || true)"
      if ! printf '%s\n' "$eff_neutral" | grep -qx 'passwordauthentication no' \
        || { printf '%s\n' "$eff_neutral" | grep -q '^kbdinteractiveauthentication ' && ! printf '%s\n' "$eff_neutral" | grep -qx 'kbdinteractiveauthentication no'; }; then
        eff_ok=0
        [ -n "$eff_neutral" ] && printf '%s\n' "$eff_neutral"
      fi
    fi
    if [ "$eff_ok" -eq 1 ] && _sshd_global_password_enabled; then
      eff_ok=0
    fi
    if [ "$eff_ok" -eq 1 ]; then
      trap 'rm -rf "${auth_tmp:-}"; exit 130' INT
      trap 'rm -rf "${auth_tmp:-}"; exit 143' TERM
      unset -f _rollback_ssh_auth_attempt
      rm -rf "$auth_tmp"
      trap - INT TERM
      if _sshd_has_match_password_yes; then
        ok "已为全局/目标用户 (${target_user}) 关闭密码登录"
        warn "检测到 SSH 配置中的 Match 段仍存在 PasswordAuthentication/KbdInteractiveAuthentication/ChallengeResponseAuthentication yes，其他用户或来源网段可能仍允许密码登录；请检查: LC_ALL=C grep -rniE 'PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication' /etc/ssh/"
      else
        ok "密码登录已关闭，仅允许密钥登录"
      fi
    else
      trap "" INT TERM
      _rollback_ssh_auth_attempt
      (systemctl reload ssh 9>&- 2>/dev/null || systemctl reload sshd 9>&- 2>/dev/null || restart_ssh_daemon "$auth_sock_was_active") || true
      unset -f _rollback_ssh_auth_attempt
      trap - INT TERM
      warn "生效值仍允许密码或键盘交互认证，已自动还原 ${SSH_AUTH_CONF}；请检查: LC_ALL=C grep -rniE 'PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication' /etc/ssh/"
      return 1
    fi
  elif [ -z "$pubkey" ]; then
    info "本机生成 Ed25519 密钥: ssh-keygen -t ed25519"
    info "macOS/Linux 上传公钥: ssh-copy-id -i ~/.ssh/id_ed25519.pub -p <端口> ${target_user}@<IP>"
  fi
}

# ── 8. fail2ban（自动识别 systemd 后端、UFW/nftables 与 SSH 端口）────────────
cmd_fail2ban() {
  need_root; need_apt; take_lock
  local port_arg="auto" maxretry=3 findtime="10m" bantime="24h"
  while [ $# -gt 0 ]; do
    case "$1" in
      --port) [ $# -ge 2 ] || die "$1 需要参数值"; port_arg="$2"; shift 2 ;;
      --maxretry) [ $# -ge 2 ] || die "$1 需要参数值"; maxretry="$2"; shift 2 ;;
      --findtime) [ $# -ge 2 ] || die "$1 需要参数值"; findtime="$2"; shift 2 ;;
      --bantime) [ $# -ge 2 ] || die "$1 需要参数值"; bantime="$2"; shift 2 ;;
      *) die "未知参数: $1" ;;
    esac
  done

  is_uint "$maxretry" && [ "$maxretry" -ge 1 ] || die "--maxretry 必须是 >=1 的正整数"
  [[ "$findtime" =~ ^[0-9]+[smhdw]?$ ]] || die "--findtime 格式无效（示例: 10m、1h）"
  [[ "$bantime" =~ ^(-1|[0-9]+[smhdw]?)$ ]] || die "--bantime 格式无效（示例: 24h、7d）"
  if [ "$port_arg" != "auto" ] && [ "$port_arg" != "ssh" ]; then
    case "$port_arg" in
      *$'\n'*|*$'\r'*) die "--port 不能包含换行符" ;;
    esac
    if [[ "$port_arg" == ,* ]] || [[ "$port_arg" == *, ]] || [[ "$port_arg" == *,,* ]]; then
      die "--port 格式无效（示例: auto、22 或 22,22222）"
    fi
    local -a f2b_ps=()
    local fp norm_ports=""
    IFS=',' read -r -a f2b_ps <<< "$port_arg"
    [ "${#f2b_ps[@]}" -gt 0 ] || die "--port 格式无效（示例: auto、22 或 22,22222）"
    for fp in "${f2b_ps[@]}"; do
      fp="${fp#"${fp%%[![:space:]]*}"}"
      fp="${fp%"${fp##*[![:space:]]}"}"
      is_valid_port "$fp" || die "--port 包含无效端口: ${fp}（范围 1-65535）"
      norm_ports="${norm_ports},$(( 10#$fp ))"
    done
    port_arg="${norm_ports#,}"
  fi

  local -a pkgs=()
  command -v fail2ban-client >/dev/null 2>&1 || pkgs+=(fail2ban)
  python3 -c 'import systemd.journal' >/dev/null 2>&1 || pkgs+=(python3-systemd)
  local banact banall
  if ufw_is_active; then
    banact="ufw"; banall="ufw"
  else
    banact="nftables"; banall="nftables[type=allports]"
    command -v nft >/dev/null 2>&1 || pkgs+=(nftables)
  fi
  take_snapshot
  local created_f2b_bak=0 was_f2b_owned=0 f2b_mutated=0 f2b_committed=0
  [ -f "$F2B_OWNED" ] && was_f2b_owned=1
  _rollback_f2b_attempt() {
    [ "${f2b_committed:-0}" -eq 1 ] && return 0
    local rb_ok=1
    if [ "${f2b_mutated:-0}" -eq 1 ]; then
      if [ "${created_f2b_bak:-0}" -eq 1 ] && { [ -f "$F2B_BACKUP" ] || [ -L "$F2B_BACKUP" ]; }; then
        if ! (restore_file_atomic "$F2B_BACKUP" "$F2B_CONF" && rm -f "$F2B_BACKUP"); then
          warn "回滚还原 ${F2B_CONF} 失败（保留原备份 ${F2B_BACKUP}）"
          rb_ok=0
        fi
      elif [ "${was_f2b_owned:-0}" -eq 0 ]; then
        if ! rm -f "$F2B_CONF"; then
          warn "回滚移除 ${F2B_CONF} 失败"
          rb_ok=0
        fi
      fi
    elif [ "${created_f2b_bak:-0}" -eq 1 ]; then
      if ! rm -f "$F2B_BACKUP"; then
        warn "清理临时备份 ${F2B_BACKUP} 失败"
        rb_ok=0
      fi
    fi
    [ "$rb_ok" -eq 1 ] && cleanup_snapshot_if_idle
  }
  trap 'trap "" INT TERM; _rollback_f2b_attempt; unset -f _rollback_f2b_attempt' EXIT
  trap 'trap "" INT TERM; trap - EXIT; _rollback_f2b_attempt; unset -f _rollback_f2b_attempt; exit 130' INT
  trap 'trap "" INT TERM; trap - EXIT; _rollback_f2b_attempt; unset -f _rollback_f2b_attempt; exit 143' TERM

  if [ "${#pkgs[@]}" -gt 0 ]; then
    apt_install "${pkgs[@]}"
  fi

  local f2b_port
  if [ "$port_arg" = "auto" ]; then
    f2b_port="$(detect_ssh_ports | tr ' ' ',')"
    f2b_port="${f2b_port:-22}"
  else
    f2b_port="$port_arg"
  fi

  if { [ -f "$F2B_CONF" ] || [ -L "$F2B_CONF" ]; } && [ ! -f "$F2B_BACKUP" ] && [ ! -L "$F2B_BACKUP" ] && [ ! -f "$F2B_OWNED" ]; then
    if ! backup_file_atomic "$F2B_CONF" "$F2B_BACKUP"; then
      trap "" INT TERM; _rollback_f2b_attempt; trap - EXIT INT TERM; unset -f _rollback_f2b_attempt
      die "备份原 ${F2B_CONF} 失败，已中止修改"
    fi
    created_f2b_bak=1
  fi
  if ! mkdir -p "$(dirname "$F2B_CONF")" "$STATE_DIR"; then
    trap "" INT TERM; _rollback_f2b_attempt; trap - EXIT INT TERM; unset -f _rollback_f2b_attempt
    die "创建 Fail2ban 配置或状态目录失败"
  fi
  f2b_mutated=1
  if ! write_file_atomic "$F2B_CONF" 644 << EOF
[sshd]
enabled = true
backend = systemd
banaction = ${banact}
banaction_allports = ${banall}
port = ${f2b_port}
maxretry = ${maxretry}
findtime = ${findtime}
bantime = ${bantime}
EOF
  then
    trap "" INT TERM; _rollback_f2b_attempt; trap - EXIT INT TERM; unset -f _rollback_f2b_attempt
    die "写入 ${F2B_CONF} 失败"
  fi
  if ! { mkdir -p "$STATE_DIR" && : > "$F2B_OWNED"; }; then
    trap "" INT TERM; _rollback_f2b_attempt; trap - EXIT INT TERM; unset -f _rollback_f2b_attempt
    die "写入归属标记 ${F2B_OWNED} 失败，已回滚 Fail2ban 配置"
  fi
  trap "" INT TERM
  f2b_committed=1
  trap - EXIT INT TERM
  unset -f _rollback_f2b_attempt

  systemctl enable fail2ban 9>&- >/dev/null 2>&1 || true
  systemctl restart fail2ban 9>&- || die "启动 fail2ban 失败，请运行 journalctl -u fail2ban -n 30 排查"
  local f2b_try=0 f2b_ready=0
  while [ "$f2b_try" -lt 8 ]; do
    if fail2ban-client status sshd >/dev/null 2>&1; then
      f2b_ready=1
      break
    fi
    f2b_try=$(( f2b_try + 1 ))
    sleep 1
  done
  if [ "$f2b_ready" -eq 1 ]; then
    ok "Fail2ban 已启动（backend=systemd, banaction=${banact}, port=${f2b_port}）"
    [ "$banact" = "ufw" ] && info "注意: banaction=ufw 默认封禁违规 IP 的全部端口（port 参数在切换为 nftables 时生效）；且封禁依赖 UFW 保持启用，若停用 UFW 请重新运行 foxvps fail2ban"
  else
    warn "fail2ban 服务已启动，但 sshd jail 在 8 秒内未就绪，请运行 fail2ban-client status sshd 与 journalctl -u fail2ban -n 20 排查"
    return 1
  fi
}

# ── 9. zram / swap ──────────────────────────────────────────────────────────
reapply_managed_sysctls() {
  local f
  for f in "$SYSCTL_BBR" "$SYSCTL_TCP" "$SYSCTL_MEM"; do
    [ -f "$f" ] && sysctl -p "$f" >/dev/null 2>&1 || true
  done
}

warn_sysctl_conf_conflicts() {
  [ -f /etc/sysctl.conf ] || return 0
  local hits="" k
  for k in "$@"; do
    if grep -qE "^[[:space:]]*${k//./\\.}[[:space:]]*=" /etc/sysctl.conf 2>/dev/null; then
      hits="${hits} ${k}"
    fi
  done
  if [ -n "$hits" ]; then
    warn "检测到 /etc/sysctl.conf 存在同名项:${hits}（在 Debian 12/Ubuntu 24.04 上 sysctl --system 会最后加载 /etc/sysctl.conf 并覆盖 /etc/sysctl.d/；Foxvps 已用 sysctl -p 重刷生效值，重启后建议确认）"
  fi
}

restore_vm_sysctl_from_snapshot() {
  sysctl --system >/dev/null 2>&1 || true
  if [ -f "$SNAPSHOT" ]; then
    local sw="" pc=""
    sw="$( (source "$SNAPSHOT"; printf '%s' "${SYSCTL_vm_swappiness:-}") 2>/dev/null || true )"
    pc="$( (source "$SNAPSHOT"; printf '%s' "${SYSCTL_vm_page_cluster:-}") 2>/dev/null || true )"
    [ -n "$sw" ] && sysctl -qw "vm.swappiness=${sw}" 2>/dev/null || true
    [ -n "$pc" ] && sysctl -qw "vm.page-cluster=${pc}" 2>/dev/null || true
  fi
  reapply_managed_sysctls
}

restart_zram_units() {
  systemctl daemon-reload 9>&-
  systemctl restart 'systemd-zram-setup@zram0.service' 9>&- >/dev/null 2>&1 || true
  if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0'; then
    systemctl start dev-zram0.swap 9>&- >/dev/null 2>&1 || systemctl start /dev/zram0 9>&- >/dev/null 2>&1 || true
  fi
}

cmd_zram() {
  need_root; take_lock
  local size_arg="auto" algo="zstd" algo_explicit=0 off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) [ $# -ge 2 ] || die "$1 需要参数值"; size_arg="$2"; shift 2 ;;
      --algo) [ $# -ge 2 ] || die "$1 需要参数值"; algo="$2"; algo_explicit=1; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    if [ ! -f "$ZRAM_OWNED" ] && [ ! -f "$ZRAM_BACKUP" ] && [ ! -L "$ZRAM_BACKUP" ]; then
      info "未检测到 Foxvps 配置的 ZRAM，已跳过（不触碰原有配置）"
      return 0
    fi
    systemctl stop dev-zram0.swap 9>&- >/dev/null 2>&1 || true
    systemctl stop 'systemd-zram-setup@zram0.service' 9>&- >/dev/null 2>&1 || true
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0'; then
      swapoff /dev/zram0 || die "swapoff /dev/zram0 失败（可能物理内存不足无法收回），配置与托管标记未删除"
    fi
    [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    local had_backup=0 had_mem_backup=0 mem_clean_ok=1
    if [ -f "$ZRAM_BACKUP" ] || [ -L "$ZRAM_BACKUP" ]; then
      had_backup=1
      restore_file_atomic "$ZRAM_BACKUP" "$ZRAM_CONF" \
        || die "恢复原 ${ZRAM_CONF} 失败（保留原备份与标记）"
    else
      rm -f "$ZRAM_CONF" || die "移除 ${ZRAM_CONF} 失败（保留归属标记 ${ZRAM_OWNED}）"
    fi
    if [ -f "$SYSCTL_MEM_BACKUP" ] || [ -L "$SYSCTL_MEM_BACKUP" ]; then
      had_mem_backup=1
      if ! restore_file_atomic "$SYSCTL_MEM_BACKUP" "$SYSCTL_MEM"; then
        warn "恢复原 ${SYSCTL_MEM} 失败（保留原备份 ${SYSCTL_MEM_BACKUP} 与归属标记 ${ZRAM_OWNED}）"
        mem_clean_ok=0
      fi
    elif [ -f "$SYSCTL_MEM" ] && grep -q 'foxvps-zram' "$SYSCTL_MEM" 2>/dev/null; then
      if ! rm -f "$SYSCTL_MEM"; then
        warn "移除 ${SYSCTL_MEM} 失败（保留归属标记 ${ZRAM_OWNED}）"
        mem_clean_ok=0
      fi
    fi
    systemctl daemon-reload 9>&-
    if [ "$had_backup" -eq 1 ]; then
      restart_zram_units
      swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0' \
        || warn "已恢复原 ${ZRAM_CONF}，但未能自动重新拉起 dev-zram0.swap，请手动检查"
    fi
    restore_vm_sysctl_from_snapshot
    if [ "$mem_clean_ok" -eq 1 ]; then
      if ! rm -f "$ZRAM_OWNED"; then
        if [ "$had_backup" -eq 1 ] || [ "$had_mem_backup" -eq 1 ]; then
          warn "清理归属标记 ${ZRAM_OWNED} 失败（保留原备份以便安全重试）"
        else
          warn "清理归属标记 ${ZRAM_OWNED} 失败（请排查后重试）"
        fi
        return 1
      fi
      if [ "$had_backup" -eq 1 ] && ! rm -f "$ZRAM_BACKUP"; then
        warn "清理原备份 ${ZRAM_BACKUP} 失败"
        return 1
      fi
      if [ "$had_mem_backup" -eq 1 ] && ! rm -f "$SYSCTL_MEM_BACKUP"; then
        warn "清理原备份 ${SYSCTL_MEM_BACKUP} 失败"
        return 1
      fi
      cleanup_snapshot_if_idle
      ok "ZRAM 已关闭并恢复内存参数（按系统默认/快照）"
      return 0
    fi
    warn "ZRAM 设备已停用，但内存参数文件 ${SYSCTL_MEM} 未完全清理，已保留归属标记与备份以便重试"
    return 1
  fi

  case "$algo" in
    zstd|lz4|lzo|lzo-rle|deflate|842) ;;
    *) die "--algo 仅支持 zstd / lz4 / lzo / lzo-rle / deflate / 842" ;;
  esac

  is_container_virt && die "容器虚拟化（$(detect_virt)）不支持自建 ZRAM"
  local disk_swap
  disk_swap="$(active_non_zram_swap)"
  [ -z "$disk_swap" ] || die "检测到已有磁盘 Swap (${disk_swap//$'\n'/ })。不建议将 ZRAM 直接叠在磁盘 Swap 上，请先关闭磁盘 Swap"
  if [ ! -e /dev/zram0 ] && [ ! -d /sys/module/zram ]; then
    modprobe zram 2>/dev/null || die "当前内核未提供 zram 模块，请改用传统磁盘 Swap"
  fi
  if [ -r /sys/block/zram0/comp_algorithm ]; then
    local avail_algos cand
    avail_algos="$(tr -d '[]' < /sys/block/zram0/comp_algorithm 2>/dev/null || true)"
    if [ -n "$avail_algos" ] && ! printf ' %s ' "$avail_algos" | grep -q " ${algo} "; then
      if [ "$algo_explicit" -eq 1 ]; then
        die "当前内核不支持压缩算法 ${algo}（可用: ${avail_algos}）"
      fi
      for cand in lz4 lzo-rle lzo; do
        if printf ' %s ' "$avail_algos" | grep -q " ${cand} "; then
          warn "当前内核不支持 ${algo} 压缩算法，自动改用 ${cand}"
          algo="$cand"
          break
        fi
      done
    fi
  fi

  local zram_size_expr="ram / 2"
  if [ "$size_arg" != "auto" ]; then
    is_uint "$size_arg" && [ "$size_arg" -ge 64 ] || die "--size 请填 auto 或 >=64 的 MB 整数（如 256、512）"
    zram_size_expr="$(( 10#$size_arg ))"
  fi

  need_apt
  if [ "$(dpkg-query -W -f='${Status}' systemd-zram-generator 2>/dev/null || true)" != "install ok installed" ]; then
    apt_install systemd-zram-generator
  fi
  take_snapshot

  local was_zram_owned=0 created_zram_bak=0 created_mem_bak=0 zram_prev_tmp="" zram_mutated=0
  local had_prev_zram_conf=0 had_prev_mem_conf=0
  [ -f "$ZRAM_OWNED" ] && was_zram_owned=1
  zram_prev_tmp="$(mktemp -d)" || { cleanup_snapshot_if_idle; die "创建临时目录失败"; }
  if [ -f "$ZRAM_CONF" ] || [ -L "$ZRAM_CONF" ]; then
    had_prev_zram_conf=1
    if ! cp -a "$ZRAM_CONF" "${zram_prev_tmp}/zram.conf"; then
      rm -rf "$zram_prev_tmp"
      cleanup_snapshot_if_idle
      die "备份现有 ${ZRAM_CONF} 失败，已中止"
    fi
  fi
  if [ -f "$SYSCTL_MEM" ] || [ -L "$SYSCTL_MEM" ]; then
    had_prev_mem_conf=1
    if ! cp -a "$SYSCTL_MEM" "${zram_prev_tmp}/mem.conf"; then
      rm -rf "$zram_prev_tmp"
      cleanup_snapshot_if_idle
      die "备份现有 ${SYSCTL_MEM} 失败，已中止"
    fi
  fi

  _restore_zram_prev() {
    local zram_ok=1 mem_ok=1
    if [ "${zram_mutated:-0}" -eq 1 ]; then
      if [ "${had_prev_zram_conf:-0}" -eq 1 ] && { [ -f "${zram_prev_tmp}/zram.conf" ] || [ -L "${zram_prev_tmp}/zram.conf" ]; }; then
        if ! restore_file_atomic "${zram_prev_tmp}/zram.conf" "$ZRAM_CONF"; then
          warn "还原 ${ZRAM_CONF} 失败"
          zram_ok=0
        fi
      else
        if ! rm -f "$ZRAM_CONF"; then
          warn "移除 ${ZRAM_CONF} 失败"
          zram_ok=0
        fi
      fi
      if [ "${had_prev_mem_conf:-0}" -eq 1 ] && { [ -f "${zram_prev_tmp}/mem.conf" ] || [ -L "${zram_prev_tmp}/mem.conf" ]; }; then
        if ! restore_file_atomic "${zram_prev_tmp}/mem.conf" "$SYSCTL_MEM"; then
          warn "还原 ${SYSCTL_MEM} 失败"
          mem_ok=0
        fi
      else
        if ! rm -f "$SYSCTL_MEM"; then
          warn "移除 ${SYSCTL_MEM} 失败"
          mem_ok=0
        fi
      fi
      if [ "${was_zram_owned:-0}" -eq 0 ] && [ "$zram_ok" -eq 1 ] && [ "$mem_ok" -eq 1 ]; then
        if ! rm -f "$ZRAM_OWNED"; then
          warn "回滚清理归属标记 ${ZRAM_OWNED} 失败（保留原备份以便安全恢复）"
          zram_ok=0
          mem_ok=0
        fi
      fi
      systemctl daemon-reload 9>&- 2>/dev/null || true
      [ -f "$ZRAM_CONF" ] && restart_zram_units
    fi
    if [ "${created_zram_bak:-0}" -eq 1 ] && [ "$zram_ok" -eq 1 ]; then
      rm -f "$ZRAM_BACKUP"
    fi
    if [ "${created_mem_bak:-0}" -eq 1 ] && [ "$mem_ok" -eq 1 ]; then
      rm -f "$SYSCTL_MEM_BACKUP"
    fi
    if [ "$zram_ok" -eq 1 ] && [ "$mem_ok" -eq 1 ]; then
      [ -n "${zram_prev_tmp:-}" ] && rm -rf "$zram_prev_tmp"
      cleanup_snapshot_if_idle
    else
      warn "ZRAM 回滚未完全成功，已保留临时备份目录（${zram_prev_tmp:-无}）及相关备份/标记以便手动恢复"
    fi
  }
  trap 'trap "" INT TERM; _restore_zram_prev; unset -f _restore_zram_prev; exit 130' INT
  trap 'trap "" INT TERM; _restore_zram_prev; unset -f _restore_zram_prev; exit 143' TERM

  if { [ -f "$ZRAM_CONF" ] || [ -L "$ZRAM_CONF" ]; } && [ ! -f "$ZRAM_BACKUP" ] && [ ! -L "$ZRAM_BACKUP" ] && [ ! -f "$ZRAM_OWNED" ]; then
    if ! backup_file_atomic "$ZRAM_CONF" "$ZRAM_BACKUP"; then
      trap "" INT TERM
      rm -rf "$zram_prev_tmp"
      unset -f _restore_zram_prev
      cleanup_snapshot_if_idle
      trap - INT TERM
      die "保存首次 ${ZRAM_CONF} 备份失败，已中止"
    fi
    created_zram_bak=1
  fi
  if { [ -f "$SYSCTL_MEM" ] || [ -L "$SYSCTL_MEM" ]; } && [ ! -f "$SYSCTL_MEM_BACKUP" ] && [ ! -L "$SYSCTL_MEM_BACKUP" ] && [ ! -f "$ZRAM_OWNED" ] && [ ! -f "$SWAP_OWNED" ]; then
    if ! backup_file_atomic "$SYSCTL_MEM" "$SYSCTL_MEM_BACKUP"; then
      trap "" INT TERM
      [ "$created_zram_bak" -eq 1 ] && rm -f "$ZRAM_BACKUP"
      rm -rf "$zram_prev_tmp"
      unset -f _restore_zram_prev
      cleanup_snapshot_if_idle
      trap - INT TERM
      die "保存首次 ${SYSCTL_MEM} 备份失败，已中止"
    fi
    created_mem_bak=1
  fi

  # 若已有旧 zram0，先停掉并确认 swapoff 成功后再重写参数，避免 busy 假成功
  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0' || [ -b /dev/zram0 ]; then
    zram_mutated=1
    systemctl stop dev-zram0.swap 9>&- >/dev/null 2>&1 || true
    systemctl stop 'systemd-zram-setup@zram0.service' 9>&- >/dev/null 2>&1 || true
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0'; then
      swapoff /dev/zram0 || { trap "" INT TERM; _restore_zram_prev; unset -f _restore_zram_prev; trap - INT TERM; die "无法关闭现有 /dev/zram0（可能内存不足），已中止重配以保持原状态"; }
    fi
    [ -w /sys/block/zram0/reset ] && echo 1 > /sys/block/zram0/reset 2>/dev/null || true
  fi

  zram_mutated=1
  if ! write_file_atomic "$ZRAM_CONF" 644 << EOF
[zram0]
zram-size = ${zram_size_expr}
compression-algorithm = ${algo}
swap-priority = 100
fs-type = swap
EOF
  then
    trap "" INT TERM; _restore_zram_prev; unset -f _restore_zram_prev; trap - INT TERM
    die "写入 ${ZRAM_CONF} 失败"
  fi
  if ! write_file_atomic "$SYSCTL_MEM" 644 << 'EOF'
# foxvps-zram
vm.swappiness = 100
vm.page-cluster = 0
EOF
  then
    trap "" INT TERM; _restore_zram_prev; unset -f _restore_zram_prev; trap - INT TERM
    die "写入 ${SYSCTL_MEM} 失败"
  fi
  if ! { mkdir -p "$STATE_DIR" && : > "$ZRAM_OWNED"; }; then
    trap "" INT TERM; _restore_zram_prev; unset -f _restore_zram_prev; trap - INT TERM
    die "写入归属标记 ${ZRAM_OWNED} 失败，已回滚 ZRAM 配置"
  fi

  restart_zram_units
  if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/dev/zram0'; then
    trap "" INT TERM
    _restore_zram_prev
    unset -f _restore_zram_prev
    if [ "$had_prev_mem_conf" -eq 1 ] && [ -f "$SYSCTL_MEM" ]; then
      sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || true
    else
      restore_vm_sysctl_from_snapshot
    fi
    trap - INT TERM
    if [ "$was_zram_owned" -eq 1 ] && [ "$had_prev_zram_conf" -eq 1 ]; then
      die "ZRAM 新配置启用失败，已自动恢复之前的 Foxvps ZRAM 配置"
    fi
    die "ZRAM 启用失败，已自动清理/还原配置，请改用 foxvps swap --size 2G"
  fi
  trap 'rm -rf "${zram_prev_tmp:-}"; exit 130' INT
  trap 'rm -rf "${zram_prev_tmp:-}"; exit 143' TERM
  rm -rf "$zram_prev_tmp"
  unset -f _restore_zram_prev
  trap - INT TERM

  sysctl --system >/dev/null 2>&1 || true
  reapply_managed_sysctls
  sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || sysctl -qw vm.swappiness=100 vm.page-cluster=0
  warn_sysctl_conf_conflicts vm.swappiness vm.page-cluster
  ok "ZRAM 已启用（${algo}，size=${zram_size_expr}，vm.swappiness=100）"
  zramctl 2>/dev/null || true
}

parse_size_mb() {
  local raw="$1"
  if [[ "$raw" =~ ^([0-9]{1,6})[Mm][Bb]?$ ]]; then echo "$(( 10#${BASH_REMATCH[1]} ))"
  elif [[ "$raw" =~ ^([0-9]{1,6})[Gg][Bb]?$ ]]; then echo "$(( 10#${BASH_REMATCH[1]} * 1024 ))"
  elif [[ "$raw" =~ ^[0-9]{1,6}$ ]]; then echo "$(( 10#$raw * 1024 ))"
  else return 1; fi
}

cmd_swap() {
  need_root; take_lock
  local size_raw="2G" swappiness=10 off=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --size) [ $# -ge 2 ] || die "$1 需要参数值"; size_raw="$2"; shift 2 ;;
      --swappiness) [ $# -ge 2 ] || die "$1 需要参数值"; swappiness="$2"; shift 2 ;;
      --off) off=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done

  if [ "$off" -eq 1 ]; then
    [ -f "$SWAP_OWNED" ] || die "未找到 ${SWAP_OWNED} 标记，为防止误删原有 Swap，已停止操作"
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
      swapoff "$SWAPFILE" || die "swapoff ${SWAPFILE} 失败（可能内存紧张无法收回）"
    fi
    if [ -f /etc/fstab ] && grep -qE '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
      if ! (
        fstab_tmp=""
        trap 'rm -f "${fstab_tmp:-}"' EXIT
        trap 'rm -f "${fstab_tmp:-}"; exit 130' INT
        trap 'rm -f "${fstab_tmp:-}"; exit 143' TERM
        fstab_tmp="$(mktemp)" || exit 1
        awk '!/^\/swapfile[[:space:]]/' /etc/fstab > "$fstab_tmp" 2>/dev/null && replace_file_atomic /etc/fstab "$fstab_tmp"
      ); then
        die "更新 /etc/fstab 失败，未删除 ${SWAPFILE}（避免残留失效挂载项）"
      fi
    fi
    rm -f "$SWAPFILE" || die "移除 ${SWAPFILE} 失败（保留归属标记 ${SWAP_OWNED}）"
    local had_mem_backup=0 mem_clean_ok=1
    if [ -f "$SYSCTL_MEM_BACKUP" ] || [ -L "$SYSCTL_MEM_BACKUP" ]; then
      had_mem_backup=1
      if ! restore_file_atomic "$SYSCTL_MEM_BACKUP" "$SYSCTL_MEM"; then
        warn "恢复原 ${SYSCTL_MEM} 失败（保留原备份 ${SYSCTL_MEM_BACKUP} 与归属标记 ${SWAP_OWNED}）"
        mem_clean_ok=0
      fi
    elif [ -f "$SYSCTL_MEM" ] && grep -q 'foxvps-swap' "$SYSCTL_MEM" 2>/dev/null; then
      if ! rm -f "$SYSCTL_MEM"; then
        warn "移除 ${SYSCTL_MEM} 失败（保留归属标记 ${SWAP_OWNED}）"
        mem_clean_ok=0
      fi
    fi
    restore_vm_sysctl_from_snapshot
    if [ "$mem_clean_ok" -eq 1 ]; then
      if ! rm -f "$SWAP_OWNED"; then
        if [ "$had_mem_backup" -eq 1 ]; then
          warn "清理归属标记 ${SWAP_OWNED} 失败（保留原备份 ${SYSCTL_MEM_BACKUP} 以便安全重试）"
        else
          warn "清理归属标记 ${SWAP_OWNED} 失败"
        fi
        return 1
      fi
      if [ "$had_mem_backup" -eq 1 ] && ! rm -f "$SYSCTL_MEM_BACKUP"; then
        warn "清理原备份 ${SYSCTL_MEM_BACKUP} 失败"
        return 1
      fi
      cleanup_snapshot_if_idle
      ok "已关闭并移除 Foxvps 创建的 ${SWAPFILE}，恢复内存参数"
      return 0
    fi
    warn "${SWAPFILE} 已移除，但内存参数文件 ${SYSCTL_MEM} 未完全清理，已保留归属标记以便重试"
    return 1
  fi

  is_container_virt && die "容器虚拟化（$(detect_virt)）通常无权挂载 Swap"
  [ -z "$(active_zram_swap)" ] || die "检测到 ZRAM 正在运行。不建议将 ZRAM 直接叠在磁盘 Swap 上，请先运行: foxvps zram --off"
  is_uint "$swappiness" && [ "$swappiness" -le 200 ] || die "--swappiness 应为 0-200 的整数"

  local size_mb
  size_mb="$(parse_size_mb "$size_raw")" || die "--size 格式无效，示例: 512M、1G、2G、4G（裸数字默认按 GB 解析）"
  if [ "$size_mb" -lt 256 ] || [ "$size_mb" -gt 16384 ]; then
    die "Swap 大小限制在 256M - 16G 之间（裸数字默认按 GB 解析，MB 请带单位如 512M）"
  fi

  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
    [ -f "$SWAP_OWNED" ] && { info "${SWAPFILE} 已启用（Foxvps 创建），跳过"; return 0; }
    die "${SWAPFILE} 已存在且非 Foxvps 创建，请勿覆盖"
  fi
  if [ -e "$SWAPFILE" ] || [ -L "$SWAPFILE" ]; then
    die "${SWAPFILE} 已存在但未启用，请先确认用途后再操作"
  fi

  local avail_mb
  avail_mb="$(detect_root_avail_mb)"
  [ "$avail_mb" -ge $(( size_mb + 1024 )) ] || die "根分区可用空间仅 ${avail_mb}MB，创建 ${size_mb}MB Swap 后余量不足 1GB"

  take_snapshot
  local created_mem_bak=0 mem_mutated=0 fstab_added=0
  if { [ -f "$SYSCTL_MEM" ] || [ -L "$SYSCTL_MEM" ]; } && [ ! -f "$SYSCTL_MEM_BACKUP" ] && [ ! -L "$SYSCTL_MEM_BACKUP" ] && [ ! -f "$ZRAM_OWNED" ] && [ ! -f "$SWAP_OWNED" ]; then
    if ! backup_file_atomic "$SYSCTL_MEM" "$SYSCTL_MEM_BACKUP"; then
      cleanup_snapshot_if_idle
      die "保存首次 ${SYSCTL_MEM} 备份失败，已中止"
    fi
    created_mem_bak=1
  fi
  info "创建 ${size_mb}MB Swap 文件（${SWAPFILE}）..."
  _cleanup_swap_interrupt() {
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
      swapoff "$SWAPFILE" >/dev/null 2>&1 || true
    fi
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE"; then
      mkdir -p "$STATE_DIR" 2>/dev/null || true
      : > "$SWAP_OWNED" 2>/dev/null || true
    else
      local swap_ok=1 mem_ok=1 fstab_ok=1
      if rm -f "$SWAPFILE"; then
        if ! rm -f "$SWAP_OWNED"; then
          warn "回滚清理归属标记 ${SWAP_OWNED} 失败（保留原备份以便安全恢复）"
          swap_ok=0
        fi
      else
        warn "回滚移除 ${SWAPFILE} 失败（保留归属标记 ${SWAP_OWNED}）"
        swap_ok=0
      fi
      if [ "${mem_mutated:-0}" -eq 1 ]; then
        if [ -f "$SYSCTL_MEM_BACKUP" ] || [ -L "$SYSCTL_MEM_BACKUP" ]; then
          if ! restore_file_atomic "$SYSCTL_MEM_BACKUP" "$SYSCTL_MEM"; then
            warn "回滚还原 ${SYSCTL_MEM} 失败（保留原备份 ${SYSCTL_MEM_BACKUP}）"
            mem_ok=0
          fi
        elif [ -f "$SYSCTL_MEM" ] && grep -q 'foxvps-swap' "$SYSCTL_MEM" 2>/dev/null; then
          if ! rm -f "$SYSCTL_MEM"; then
            warn "回滚移除 ${SYSCTL_MEM} 失败"
            mem_ok=0
          fi
        fi
      fi
      if [ "${created_mem_bak:-0}" -eq 1 ] && [ "$swap_ok" -eq 1 ] && [ "$mem_ok" -eq 1 ]; then
        rm -f "$SYSCTL_MEM_BACKUP"
      fi
      if [ "${fstab_added:-0}" -eq 1 ] && [ -f /etc/fstab ] && grep -qE '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
        if ! (
          _fs_tmp=""
          trap 'rm -f "${_fs_tmp:-}"' EXIT
          trap 'rm -f "${_fs_tmp:-}"; exit 130' INT
          trap 'rm -f "${_fs_tmp:-}"; exit 143' TERM
          _fs_tmp="$(mktemp)" || exit 1
          awk '!/^\/swapfile[[:space:]]/' /etc/fstab > "$_fs_tmp" 2>/dev/null && replace_file_atomic /etc/fstab "$_fs_tmp"
        ); then
          warn "回滚清理 /etc/fstab 中的 /swapfile 条目失败"
          fstab_ok=0
        fi
      fi
      if [ "$swap_ok" -eq 1 ] && [ "$mem_ok" -eq 1 ] && [ "$fstab_ok" -eq 1 ]; then
        cleanup_snapshot_if_idle
      fi
    fi
  }
  _abort_swap_pre_mount() {
    local reason="$1" rm_msg="已清理"
    trap "" INT TERM
    rm -f "$SWAPFILE" || rm_msg="清理 ${SWAPFILE} 失败，请手动删除"
    [ "$created_mem_bak" -eq 1 ] && rm -f "$SYSCTL_MEM_BACKUP"
    cleanup_snapshot_if_idle
    unset -f _cleanup_swap_interrupt _abort_swap_pre_mount
    trap - INT TERM
    die "${reason}（${rm_msg}）"
  }
  trap 'trap "" INT TERM; _cleanup_swap_interrupt; unset -f _cleanup_swap_interrupt _abort_swap_pre_mount; exit 130' INT
  trap 'trap "" INT TERM; _cleanup_swap_interrupt; unset -f _cleanup_swap_interrupt _abort_swap_pre_mount; exit 143' TERM
  if [ "$(detect_root_fstype)" = "btrfs" ]; then
    if command -v btrfs >/dev/null 2>&1; then
      btrfs filesystem mkswapfile --size "${size_mb}m" "$SWAPFILE" >/dev/null 2>&1 || {
        rm -f "$SWAPFILE" || _abort_swap_pre_mount "btrfs mkswapfile 失败且移除残留文件失败"
        install -m 600 /dev/null "$SWAPFILE" || _abort_swap_pre_mount "创建 ${SWAPFILE}（600 权限）失败"
        command -v chattr >/dev/null 2>&1 && chattr +C "$SWAPFILE" 2>/dev/null || warn "btrfs 未能执行 chattr +C"
        btrfs property set "$SWAPFILE" compression none 2>/dev/null || true
        dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb" status=none || _abort_swap_pre_mount "dd 创建失败"
      }
    else
      install -m 600 /dev/null "$SWAPFILE" || _abort_swap_pre_mount "创建 ${SWAPFILE}（600 权限）失败"
      command -v chattr >/dev/null 2>&1 && chattr +C "$SWAPFILE" 2>/dev/null || warn "btrfs 未能执行 chattr +C"
      dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb" status=none || _abort_swap_pre_mount "dd 创建失败"
    fi
  else
    install -m 600 /dev/null "$SWAPFILE" || _abort_swap_pre_mount "创建 ${SWAPFILE}（600 权限）失败"
    fallocate -l "${size_mb}M" "$SWAPFILE" 2>/dev/null \
      || dd if=/dev/zero of="$SWAPFILE" bs=1M count="$size_mb" status=none \
      || _abort_swap_pre_mount "创建 swapfile 失败"
  fi

  chmod 600 "$SWAPFILE" || _abort_swap_pre_mount "设置 ${SWAPFILE} 权限 600 失败"
  if ! mkswap "$SWAPFILE" >/dev/null 2>&1; then
    _abort_swap_pre_mount "mkswap 失败"
  fi
  if ! swapon "$SWAPFILE" 2>&1; then
    _abort_swap_pre_mount "swapon 失败"
  fi
  if ! grep -qE '^/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
    if append_line_safe /etc/fstab '/swapfile none swap sw 0 0' 2>/dev/null; then
      fstab_added=1
    else
      warn "写入 /etc/fstab 失败，重启后需手动挂载 ${SWAPFILE}"
    fi
  fi
  mem_mutated=1
  if ! write_file_atomic "$SYSCTL_MEM" 644 << EOF
# foxvps-swap
vm.swappiness = ${swappiness}
EOF
  then
    trap "" INT TERM
    _cleanup_swap_interrupt
    unset -f _cleanup_swap_interrupt _abort_swap_pre_mount
    trap - INT TERM
    die "写入 ${SYSCTL_MEM} 失败"
  fi
  if ! { mkdir -p "$STATE_DIR" && : > "$SWAP_OWNED"; }; then
    trap "" INT TERM; _cleanup_swap_interrupt; unset -f _cleanup_swap_interrupt _abort_swap_pre_mount; trap - INT TERM
    die "写入归属标记 ${SWAP_OWNED} 失败，已回滚本次 Swap 改动"
  fi
  trap - INT TERM
  unset -f _cleanup_swap_interrupt _abort_swap_pre_mount

  sysctl --system >/dev/null 2>&1 || true
  reapply_managed_sysctls
  sysctl -p "$SYSCTL_MEM" >/dev/null 2>&1 || sysctl -qw "vm.swappiness=${swappiness}"
  warn_sysctl_conf_conflicts vm.swappiness
  ok "传统 Swap 已启用（${size_mb}MB，vm.swappiness=${swappiness}）"
}

# ── 10. bbr ──────────────────────────────────────────────────────────────────
apply_fq_to_default_iface() {
  local iface cur
  iface="$(detect_default_iface)"
  [ -n "$iface" ] || { warn "未检测到默认出口网卡，未能即时切换 qdisc（重启后按 default_qdisc=fq 生效）"; return 1; }
  if ! command -v tc >/dev/null 2>&1; then
    warn "未安装 iproute2 (tc)，未能即时切换网卡 ${iface} 队列为 fq（重启后按 default_qdisc=fq 生效）"
    return 1
  fi
  if iface_uses_fq "$iface"; then
    return 0
  fi
  cur="$(detect_root_qdisc "$iface")"
  if iface_has_custom_shaper "$iface"; then
    warn "检测到网卡 ${iface} 已配置自定义流控/限速队列（根队列: ${cur}，可能位于根或 mq 子队列），已跳过即时覆盖为 fq 以免破坏现有规则（仅写入 default_qdisc=fq）"
    return 1
  fi
  if [ "$cur" = "mq" ]; then
    tc qdisc replace dev "$iface" root mq 2>/dev/null || true
    if iface_uses_fq "$iface"; then
      ok "已在保留 mq 多队列的前提下将网卡 ${iface} 子队列切换为 fq"
      return 0
    fi
    local parent_h
    while read -r parent_h; do
      [ -n "$parent_h" ] && tc qdisc replace dev "$iface" parent "$parent_h" fq 2>/dev/null || true
    done < <(LC_ALL=C tc qdisc show dev "$iface" 2>/dev/null | awk '
      $1=="qdisc" && $0 !~ /(^|[[:space:]])root([[:space:]]|$)/ && $2!="ingress" && $2!="clsact" && $0 !~ /parent ffff:/ {
        for (i=1; i<=NF; i++) if ($i=="parent" && $(i+1) ~ /^[0-9a-fA-F]*:[0-9a-fA-F]+$/) { print $(i+1); break }
      }
    ')
    if iface_uses_fq "$iface"; then
      ok "已在保留 mq 多队列的前提下将网卡 ${iface} 子队列切换为 fq"
      return 0
    fi
    warn "检测到多队列 mq 网卡 ${iface}，未能即时将全部子队列切为 fq（重启后按 default_qdisc=fq 生效）"
    return 1
  fi
  if tc qdisc replace dev "$iface" root fq 2>/dev/null; then
    ok "已将网卡 ${iface} 队列从 ${cur:-unknown} 切换为 fq"
    return 0
  fi
  warn "未能即时切换网卡 ${iface} 队列为 fq（重启后或容器环境限制）"
  return 1
}

cmd_bbr() {
  need_root; take_lock
  [ $# -eq 0 ] || die "未知参数: $1（foxvps bbr 仅用于启用原生 BBR+fq，回滚请用 foxvps rollback）"
  is_container_virt && die "容器虚拟化（$(detect_virt)）通常不支持修改内核 BBR 参数"
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr || die "当前内核不支持原生 BBR（需要 Linux 4.9+）"
  take_snapshot
  local was_bbr_owned=0 created_bbr_bak=0 had_prev_bbr=0 bbr_mutated=0 bbr_prev_tmp=""
  [ -f "$BBR_OWNED" ] && was_bbr_owned=1
  if [ -f "$SYSCTL_BBR" ] || [ -L "$SYSCTL_BBR" ]; then
    bbr_prev_tmp="$(mktemp -d)" || { cleanup_snapshot_if_idle; die "创建临时目录失败"; }
    if ! cp -a "$SYSCTL_BBR" "${bbr_prev_tmp}/bbr.conf"; then
      rm -rf "$bbr_prev_tmp"
      cleanup_snapshot_if_idle
      die "备份现有 ${SYSCTL_BBR} 失败，已中止"
    fi
    had_prev_bbr=1
  fi

  _rollback_bbr_attempt() {
    local bbr_ok=1
    if [ "${bbr_mutated:-0}" -eq 1 ]; then
      if [ "${had_prev_bbr:-0}" -eq 1 ] && [ -n "${bbr_prev_tmp:-}" ] && { [ -f "${bbr_prev_tmp}/bbr.conf" ] || [ -L "${bbr_prev_tmp}/bbr.conf" ]; }; then
        if restore_file_atomic "${bbr_prev_tmp}/bbr.conf" "$SYSCTL_BBR"; then
          sysctl -p "$SYSCTL_BBR" >/dev/null 2>&1 || true
        else
          warn "还原 ${SYSCTL_BBR} 失败"
          bbr_ok=0
        fi
      else
        if rm -f "$SYSCTL_BBR"; then
          if [ -f "$SNAPSHOT" ]; then
            local _snap_qdisc _snap_cc
            _snap_qdisc="$( (source "$SNAPSHOT"; printf '%s' "${SYSCTL_net_core_default_qdisc:-}") 2>/dev/null || true )"
            _snap_cc="$( (source "$SNAPSHOT"; printf '%s' "${SYSCTL_net_ipv4_tcp_congestion_control:-}") 2>/dev/null || true )"
            [ -n "$_snap_qdisc" ] && sysctl -qw "net.core.default_qdisc=${_snap_qdisc}" 2>/dev/null || true
            [ -n "$_snap_cc" ] && sysctl -qw "net.ipv4.tcp_congestion_control=${_snap_cc}" 2>/dev/null || true
          fi
        else
          warn "移除 ${SYSCTL_BBR} 失败"
          bbr_ok=0
        fi
      fi
      if [ "${was_bbr_owned:-0}" -eq 0 ] && [ "$bbr_ok" -eq 1 ]; then
        if ! rm -f "$BBR_OWNED"; then
          warn "回滚清理归属标记 ${BBR_OWNED} 失败（保留原备份以便安全恢复）"
          bbr_ok=0
        fi
      fi
    fi
    if [ "$bbr_ok" -eq 1 ]; then
      [ "${created_bbr_bak:-0}" -eq 1 ] && rm -f "$SYSCTL_BBR_BACKUP"
      [ -n "${bbr_prev_tmp:-}" ] && rm -rf "$bbr_prev_tmp"
      cleanup_snapshot_if_idle
    else
      warn "BBR 回滚未完全成功，已保留临时备份目录（${bbr_prev_tmp:-无}）及相关备份/标记以便手动恢复"
    fi
  }
  trap 'trap "" INT TERM; _rollback_bbr_attempt; unset -f _rollback_bbr_attempt; exit 130' INT
  trap 'trap "" INT TERM; _rollback_bbr_attempt; unset -f _rollback_bbr_attempt; exit 143' TERM

  if { [ -f "$SYSCTL_BBR" ] || [ -L "$SYSCTL_BBR" ]; } && [ ! -f "$SYSCTL_BBR_BACKUP" ] && [ ! -L "$SYSCTL_BBR_BACKUP" ] && [ ! -f "$BBR_OWNED" ]; then
    if ! backup_file_atomic "$SYSCTL_BBR" "$SYSCTL_BBR_BACKUP"; then
      trap "" INT TERM
      _rollback_bbr_attempt
      unset -f _rollback_bbr_attempt
      trap - INT TERM
      die "保存首次 ${SYSCTL_BBR} 备份失败，已中止"
    fi
    created_bbr_bak=1
  fi

  bbr_mutated=1
  if ! write_file_atomic "$SYSCTL_BBR" 644 << 'EOF'
# foxvps-bbr (原生 BBRv1 + fq，不替换内核)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  then
    trap "" INT TERM
    _rollback_bbr_attempt
    unset -f _rollback_bbr_attempt
    trap - INT TERM
    die "写入 ${SYSCTL_BBR} 失败"
  fi
  if ! { mkdir -p "$STATE_DIR" && : > "$BBR_OWNED"; }; then
    trap "" INT TERM; _rollback_bbr_attempt; unset -f _rollback_bbr_attempt; trap - INT TERM
    die "写入归属标记 ${BBR_OWNED} 失败，已回滚 BBR 配置"
  fi
  sysctl -p "$SYSCTL_BBR" >/dev/null 2>&1 || sysctl -qw net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr 2>/dev/null || true
  if [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" != "bbr" ]; then
    trap "" INT TERM
    _rollback_bbr_attempt
    unset -f _rollback_bbr_attempt
    trap - INT TERM
    die "启用 BBR 失败（可能受容器或内核权限限制），已清理/还原配置"
  fi
  trap 'rm -rf "${bbr_prev_tmp:-}"; exit 130' INT
  trap 'rm -rf "${bbr_prev_tmp:-}"; exit 143' TERM
  unset -f _rollback_bbr_attempt
  [ -n "$bbr_prev_tmp" ] && rm -rf "$bbr_prev_tmp"
  trap - INT TERM
  local fq_default_ok=1 fq_iface_ok=0
  if [ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" != "fq" ]; then
    fq_default_ok=0
    warn "net.core.default_qdisc 未生效为 fq（可能缺少 sch_fq 模块），请检查内核模块"
  fi
  warn_sysctl_conf_conflicts net.core.default_qdisc net.ipv4.tcp_congestion_control
  if [ "$fq_default_ok" -eq 1 ]; then
    apply_fq_to_default_iface && fq_iface_ok=1 || fq_iface_ok=0
  else
    warn "已跳过即时切换网卡队列为 fq（net.core.default_qdisc 未生效为 fq）"
  fi
  if [ "$fq_default_ok" -eq 1 ] && [ "$fq_iface_ok" -eq 1 ]; then
    ok "原生 BBR + fq 已启用"
  elif [ "$fq_default_ok" -eq 1 ]; then
    ok "原生 BBR 已启用（default_qdisc=fq 已写入生效，但当前出口网卡未能即时切换为 fq，详见上方提示）"
  else
    warn "原生 BBR 已启用，但 default_qdisc 未生效为 fq（当前: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)），请检查内核是否包含 sch_fq 模块"
    return 1
  fi
}

validate_downloaded_script() {
  local file="$1" interp="${2:-bash}"
  [ -s "$file" ] || return 1
  if LC_ALL=C awk 'NR<=5 && tolower($0) ~ /<!doctype html|<html/ {hit=1} END{exit !hit}' "$file" 2>/dev/null; then
    return 1
  fi
  "$interp" -n "$file" 2>/dev/null || return 1
  return 0
}

# ── 11. docker（自动识别国内/海外源）────────────────────────────────────────
cmd_docker() {
  need_root; take_lock
  local region="auto" yes=0 reinstall=0 registry="registry.hub.docker.com" registry_explicit=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --region) [ $# -ge 2 ] || die "$1 需要参数值"; region="$2"; shift 2 ;;
      --registry) [ $# -ge 2 ] || die "$1 需要参数值"; registry="$2"; registry_explicit=1; shift 2 ;;
      --reinstall) reinstall=1; shift ;;
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1" ;;
    esac
  done
  local reg_host="$registry" reg_port=""
  if [[ "$registry" == *:* ]]; then
    reg_host="${registry%:*}"
    reg_port="${registry##*:}"
    is_valid_port "$reg_port" || die "--registry 端口无效: ${registry}"
  fi
  [[ "$reg_host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$ ]] \
    || die "--registry 仅支持域名[:端口]格式（不含协议与路径）: ${registry}"
  case "$region" in
    auto|global|cn|aliyun) ;;
    *) die "--region 仅支持 auto / global / cn / aliyun" ;;
  esac

  if command -v docker >/dev/null 2>&1 && [ "$reinstall" -eq 0 ]; then
    info "检测到已安装 Docker: $(docker --version 2>/dev/null || echo unknown)"
    warn "重跑安装脚本（尤其 LinuxMirrors）可能会停止运行中的容器并卸载重装 Docker"
    if [ "$yes" -eq 1 ]; then
      info "已跳过重装（如确需重装请显式加 --reinstall）"
      return 0
    fi
    [ -t 0 ] || die "非交互模式已检测到 Docker，如确需重装请传 --reinstall --yes"
    confirm "仍要继续重装/覆盖配置吗？" n || { info "已取消"; return 0; }
  fi

  command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装: apt update && apt install -y curl"

  if [ "$region" = "auto" ]; then
    region="$(detect_docker_region)"
    info "自动识别软件源地区: $([ "$region" = "cn" ] && echo "大陆（使用 LinuxMirrors）" || echo "海外（使用 get.docker.com）")"
  fi

  local docker_src_url="https://get.docker.com"
  [ "$region" = "cn" ] && docker_src_url="https://linuxmirrors.cn/docker.sh"
  require_confirm "将从上游下载并以 root 执行 Docker 安装脚本（${docker_src_url}；不熟悉时可先手动 curl -o 下载审查），是否继续？" n "$yes"

  local tmp_dir tmp_script rc=0
  tmp_dir="$(mktemp -d)" || die "创建临时目录失败"
  tmp_script="${tmp_dir}/run.sh"
  (umask 077; : > "$tmp_script") || { rm -rf "$tmp_dir"; die "创建临时文件失败"; }
  trap 'rm -rf "${tmp_dir:-}"' EXIT
  trap 'rm -rf "${tmp_dir:-}"; exit 130' INT
  trap 'rm -rf "${tmp_dir:-}"; exit 143' TERM
  case "$region" in
    global)
      [ "$registry_explicit" -eq 1 ] && warn "--registry 仅在 --region cn（LinuxMirrors）模式下生效，当前 --region global 已忽略 --registry ${registry}"
      if ! download_script "$tmp_script" "https://get.docker.com"; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "下载 get.docker.com 失败（大陆网络常出现连接重置，可改用: foxvps docker --region cn）"
      fi
      validate_downloaded_script "$tmp_script" sh || { rm -rf "$tmp_dir"; trap - EXIT INT TERM; die "get.docker.com 下载内容校验失败（非有效 sh 脚本）"; }
      sh "$tmp_script" 9>&- || rc=$?
      rm -rf "$tmp_dir"; trap - EXIT INT TERM
      [ "$rc" -eq 0 ] || die "Docker 安装失败（退出码 ${rc}）"
      ;;
    cn)
      if [ "$yes" -eq 0 ] && [ ! -t 0 ]; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "非交互模式使用大陆镜像安装 Docker 请显式传入 --yes"
      fi
      if ! download_script "$tmp_script" "https://linuxmirrors.cn/docker.sh"; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "下载 https://linuxmirrors.cn/docker.sh 失败"
      fi
      validate_downloaded_script "$tmp_script" bash || { rm -rf "$tmp_dir"; trap - EXIT INT TERM; die "LinuxMirrors 脚本内容校验失败（非有效 bash 脚本）"; }
      if [ "$yes" -eq 1 ]; then
        if [ "$registry_explicit" -eq 0 ]; then
          info "使用 LinuxMirrors 非交互安装（软件源: mirrors.aliyun.com/docker-ce，默认使用官方 Docker Hub registry.hub.docker.com；如需镜像加速请传入 --registry <你的加速域名[:端口]>）"
        else
          info "使用 LinuxMirrors 非交互安装（软件源: mirrors.aliyun.com/docker-ce，镜像加速: ${registry}）"
        fi
        bash "$tmp_script" \
          --source mirrors.aliyun.com/docker-ce \
          --source-registry "$registry" \
          --protocol https \
          --use-intranet-source false \
          --install-latest true \
          --close-firewall false \
          --ignore-backup-tips 9>&- || rc=$?
      else
        if [ "$registry_explicit" -eq 1 ]; then
          bash "$tmp_script" --protocol https --close-firewall false --source-registry "$registry" 9>&- || rc=$?
        else
          bash "$tmp_script" --protocol https --close-firewall false 9>&- || rc=$?
        fi
      fi
      rm -rf "$tmp_dir"; trap - EXIT INT TERM
      [ "$rc" -eq 0 ] || die "LinuxMirrors 安装失败（退出码 ${rc}）"
      ;;
    aliyun)
      [ "$registry_explicit" -eq 1 ] && warn "--registry 仅在 --region cn（LinuxMirrors）模式下生效，当前 --region aliyun 已忽略 --registry ${registry}"
      if ! download_script "$tmp_script" "https://get.docker.com"; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "下载 get.docker.com 失败（大陆网络常出现连接重置，可改用: foxvps docker --region cn）"
      fi
      validate_downloaded_script "$tmp_script" sh || { rm -rf "$tmp_dir"; trap - EXIT INT TERM; die "get.docker.com 下载内容校验失败（非有效 sh 脚本）"; }
      sh "$tmp_script" --mirror Aliyun 9>&- || rc=$?
      rm -rf "$tmp_dir"; trap - EXIT INT TERM
      [ "$rc" -eq 0 ] || die "Docker 安装失败（退出码 ${rc}）"
      ;;
    *)
      rm -rf "$tmp_dir"; trap - EXIT INT TERM
      die "--region 仅支持 auto / global / cn / aliyun"
      ;;
  esac

  systemctl enable docker --now 9>&- >/dev/null 2>&1 || true
  docker compose version || true
  warn "Docker 映射端口会绕过 UFW。内部数据库或后台请绑定 -p 127.0.0.1:端口:端口"
}

# ── 12. tools（外部验机）────────────────────────────────────────────────────
cmd_tools() {
  local name="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      -*) die "未知参数: $1" ;;
      *) [ -z "$name" ] && { name="$1"; shift; } || die "未知参数: $1" ;;
    esac
  done

  local tmp_dir tmp_script rc=0
  case "$name" in
    bench)
      info "来源: https://github.com/teddysun/across (bench.sh)"
      require_confirm "将从上游下载并执行 bench.sh（https://raw.githubusercontent.com/teddysun/across/master/bench.sh），是否继续？" n "$yes"
      tmp_dir="$(mktemp -d)" || die "创建临时目录失败"
      tmp_script="${tmp_dir}/run.sh"
      (umask 077; : > "$tmp_script") || { rm -rf "$tmp_dir"; die "创建临时文件失败"; }
      trap 'rm -rf "${tmp_dir:-}"' EXIT
      trap 'rm -rf "${tmp_dir:-}"; exit 130' INT
      trap 'rm -rf "${tmp_dir:-}"; exit 143' TERM
      if ! download_script "$tmp_script" "https://raw.githubusercontent.com/teddysun/across/master/bench.sh"; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "下载 bench.sh 失败"
      fi
      validate_downloaded_script "$tmp_script" bash || { rm -rf "$tmp_dir"; trap - EXIT INT TERM; die "bench.sh 下载内容校验失败（非有效 bash 脚本）"; }
      bash "$tmp_script" 9>&- || rc=$?
      rm -rf "$tmp_dir"; trap - EXIT INT TERM
      return "$rc"
      ;;
    nexttrace)
      need_root; take_lock
      info "来源: https://github.com/nxtrace/NTrace-core"
      info "下载源: https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh（失败回退 https://nxtrace.org/nt）"
      require_confirm "将从 https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh（失败回退 https://nxtrace.org/nt）下载并以 root 执行 NextTrace 安装脚本，是否继续？" n "$yes"
      tmp_dir="$(mktemp -d)" || die "创建临时目录失败"
      tmp_script="${tmp_dir}/run.sh"
      (umask 077; : > "$tmp_script") || { rm -rf "$tmp_dir"; die "创建临时文件失败"; }
      trap 'rm -rf "${tmp_dir:-}"' EXIT
      trap 'rm -rf "${tmp_dir:-}"; exit 130' INT
      trap 'rm -rf "${tmp_dir:-}"; exit 143' TERM
      if ! download_script "$tmp_script" \
        "https://raw.githubusercontent.com/nxtrace/NTrace-core/main/nt_install.sh" \
        "https://nxtrace.org/nt"; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "下载 NextTrace 安装脚本失败"
      fi
      validate_downloaded_script "$tmp_script" sh || { rm -rf "$tmp_dir"; trap - EXIT INT TERM; die "NextTrace 安装脚本校验失败（非有效 sh 脚本）"; }
      sh "$tmp_script" 9>&- || rc=$?
      rm -rf "$tmp_dir"; trap - EXIT INT TERM
      if [ "$rc" -ne 0 ]; then
        warn "NextTrace 安装未完成（大陆网络拉取 GitHub Releases 二进制较慢或超时时可稍后重试）"
        return "$rc"
      fi
      info "回程示例: nexttrace 101.227.255.45 | nexttrace 202.106.0.20 | nexttrace 211.136.192.6"
      ;;
    nodequality)
      need_root; take_lock
      info "来源: https://run.NodeQuality.com（公开结果前记得遮挡 IP 和主机名）"
      require_confirm "将下载并执行上游 NodeQuality 脚本（root 权限），是否继续？" n "$yes"
      tmp_dir="$(mktemp -d)" || die "创建临时目录失败"
      tmp_script="${tmp_dir}/run.sh"
      (umask 077; : > "$tmp_script") || { rm -rf "$tmp_dir"; die "创建临时文件失败"; }
      trap 'rm -rf "${tmp_dir:-}"; if has_nodequality_mount; then warn "检测到未卸载的 nodequality 挂载目录，请先重启 VPS 再清理 .nodequality* 目录"; fi' EXIT
      trap 'rm -rf "${tmp_dir:-}"; exit 130' INT
      trap 'rm -rf "${tmp_dir:-}"; exit 143' TERM
      if ! download_script "$tmp_script" "https://run.NodeQuality.com"; then
        rm -rf "$tmp_dir"; trap - EXIT INT TERM
        die "下载 NodeQuality 入口脚本失败"
      fi
      validate_downloaded_script "$tmp_script" bash || { rm -rf "$tmp_dir"; trap - EXIT INT TERM; die "NodeQuality 入口脚本校验失败（非有效 bash 脚本）"; }
      bash "$tmp_script" 9>&- || rc=$?
      rm -rf "$tmp_dir"
      if has_nodequality_mount; then
        trap - EXIT INT TERM
        warn "检测到未卸载的 nodequality 挂载目录，请先重启 VPS 再清理 .nodequality* 目录"
        return 1
      elif [ "$rc" -ne 0 ]; then
        info "NodeQuality 已结束（退出码 ${rc}；上游脚本收尾 post_cleanup 默认返回 1，若已完成且挂载已清空可忽略）"
      fi
      trap - EXIT INT TERM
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
  local dir="$1" f base idx=0 mtmp rc=0
  mkdir -p "$dir" || return 1
  mtmp="${dir}/.manifest.tmp"
  : > "$mtmp" || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    idx=$(( idx + 1 ))
    base="f_${idx}_$(basename "$f")"
    rm -f "${dir}/${base}" "${dir}/${base}.absent"
    if [ -f "$f" ] || [ -L "$f" ]; then
      if ! backup_file_atomic "$f" "${dir}/${base}"; then
        rc=1
        break
      fi
    else
      if ! : > "${dir}/${base}.absent"; then
        rm -f "${dir}/${base}.absent"
        rc=1
        break
      fi
    fi
    if ! printf '%s\t%s\n' "$base" "$f" >> "$mtmp"; then
      rc=1
      break
    fi
  done < <(
    {
      printf '%s\n' /etc/apt/sources.list /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/ubuntu.sources
      list_distro_apt_files
    } | awk '!seen[$0]++'
  )
  if [ "$rc" -ne 0 ] || [ "$idx" -eq 0 ]; then
    rm -f "$mtmp"
    return 1
  fi
  mv -f "$mtmp" "${dir}/.manifest" || { rm -f "$mtmp"; return 1; }
}

restore_apt_from_dir() {
  local dir="$1" base orig rc=0 entries=0
  [ -s "${dir}/.manifest" ] || return 1
  while IFS=$'\t' read -r base orig; do
    [ -n "$base" ] && [ -n "$orig" ] || continue
    entries=$(( entries + 1 ))
    if [ -f "${dir}/${base}" ] || [ -L "${dir}/${base}" ]; then
      restore_file_atomic "${dir}/${base}" "$orig" || rc=1
    elif [ -f "${dir}/${base}.absent" ]; then
      rm -f "$orig" || rc=1
    else
      rc=1
    fi
  done < "${dir}/.manifest"
  [ "$entries" -gt 0 ] || return 1
  return "$rc"
}

backup_apt_orig_once() {
  if [ ! -f "$APT_OWNED" ]; then
    take_snapshot
    if ! save_apt_state_to_dir "$APT_BACKUP_DIR"; then
      rm -rf "$APT_BACKUP_DIR"
      cleanup_snapshot_if_idle
      return 1
    fi
    mkdir -p "$STATE_DIR" || return 1
    : > "$APT_OWNED" || return 1
    return 0
  fi
  # 二次换源时，若新增了尚未记录在 .manifest 中的发行版源文件，追加备份避免丢失
  local f idx=0 base
  mkdir -p "$APT_BACKUP_DIR" || return 1
  [ -f "${APT_BACKUP_DIR}/.manifest" ] || : > "${APT_BACKUP_DIR}/.manifest" || return 1
  idx="$(wc -l < "${APT_BACKUP_DIR}/.manifest" | tr -d ' ')"
  while IFS= read -r f; do
    [ -n "$f" ] && { [ -f "$f" ] || [ -L "$f" ]; } || continue
    if ! TARGET="$f" awk -F'\t' '$2==ENVIRON["TARGET"]{found=1} END{exit !found}' "${APT_BACKUP_DIR}/.manifest" 2>/dev/null; then
      idx=$(( idx + 1 ))
      base="f_${idx}_$(basename "$f")"
      if ! backup_file_atomic "$f" "${APT_BACKUP_DIR}/${base}"; then
        return 1
      fi
      if ! printf '%s\t%s\n' "$base" "$f" >> "${APT_BACKUP_DIR}/.manifest"; then
        rm -f "${APT_BACKUP_DIR}/${base}"
        return 1
      fi
    fi
  done < <(list_distro_apt_files)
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

_detect_target_deb822() {
  local os_id="$1" default_f="" f=""
  if [ "$os_id" = "debian" ]; then
    default_f="/etc/apt/sources.list.d/debian.sources"
  elif [ "$os_id" = "ubuntu" ]; then
    default_f="/etc/apt/sources.list.d/ubuntu.sources"
  fi
  if [ -n "$default_f" ] && [ -f "$default_f" ] && [ -n "$(extract_deb822_uris "$default_f")" ]; then
    printf '%s\n' "$default_f"
    return 0
  fi
  while IFS= read -r f; do
    case "$f" in
      *.sources)
        if [ -f "$f" ] && [ -n "$(extract_deb822_uris "$f")" ]; then
          printf '%s\n' "$f"
          return 0
        fi
        ;;
    esac
  done < <(list_distro_apt_files)
  return 1
}

write_apt_sources() {
  local os_id="$1" codename="$2" arch="$3" mirror_key="$4" scheme="$5" check_dir="${6:-}"
  local main_uri="" sec_uri="" comps="" signed_by="" target_deb822=""
  local ubuntu_path="ubuntu" host="" extra_f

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
    if [ -f /usr/share/keyrings/debian-archive-keyring.pgp ]; then
      signed_by="/usr/share/keyrings/debian-archive-keyring.pgp"
    elif [ -f /usr/share/keyrings/debian-archive-keyring.gpg ]; then
      signed_by="/usr/share/keyrings/debian-archive-keyring.gpg"
    fi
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
          main_uri="${scheme}://ports.ubuntu.com/ubuntu-ports"
          sec_uri="${scheme}://ports.ubuntu.com/ubuntu-ports"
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
  else
    die "仅支持 Debian / Ubuntu 切换软件源（当前: ${os_id}）"
  fi
  target_deb822="$(_detect_target_deb822 "$os_id" || true)"
  if [ -n "$target_deb822" ] && grep -q 'BEGIN PGP PUBLIC KEY BLOCK' "$target_deb822" 2>/dev/null \
    && ! command -v gpg >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
    die "检测到 ${target_deb822} 包含内联 PGP 公钥（Signed-By），但系统同时缺少 gpg 与 python3 无法核验官方密钥指纹；请先安装 gpg 或 python3 后再换源"
  fi

  # 禁用额外重复的系统源文件（如 cloud-init 生成的 debian.list），不影响第三方源；使用 mktemp+mv 避免跟随符号链接
  local wr_tmp extra_has_deb_src=0 ex_line
  while IFS= read -r extra_f; do
    [ -n "$extra_f" ] && [ -f "$extra_f" ] || continue
    [ -n "$target_deb822" ] && [ "$extra_f" = "$target_deb822" ] && continue
    case "$extra_f" in
      /etc/apt/sources.list|/etc/apt/sources.list.d/debian.sources|/etc/apt/sources.list.d/ubuntu.sources) continue ;;
      *)
        case "$extra_f" in
          *.sources)
            _scan_deb822_file "$extra_f" "$os_id" "$codename" has_distro_deb_src && extra_has_deb_src=1
            ;;
          *.list)
            while IFS= read -r ex_line || [ -n "$ex_line" ]; do
              if [[ "$ex_line" =~ ^[[:space:]]*deb-src[[:space:]] ]] && is_distro_apt_line "$ex_line" "$os_id" "$codename"; then
                extra_has_deb_src=1
                break
              fi
            done < "$extra_f"
            ;;
        esac
        wr_tmp="$(mktemp "$(dirname "$extra_f")/.foxvps.XXXXXX")" || die "创建临时文件失败"
        _MIRROR_STAGE_TMP="$wr_tmp"
        if ! printf '# Disabled by Foxvps mirror (original backed up)\n' > "$wr_tmp" || [ ! -s "$wr_tmp" ]; then
          rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""
          die "写入 ${extra_f} 暂存文件失败（可能磁盘空间不足）"
        fi
        if [ ! -L "$extra_f" ] && [ -f "$extra_f" ]; then
          chmod --reference="$extra_f" "$wr_tmp" 2>/dev/null || chmod 644 "$wr_tmp" 2>/dev/null || true
          chown --reference="$extra_f" "$wr_tmp" 2>/dev/null || true
        else
          chmod 644 "$wr_tmp" 2>/dev/null || true
        fi
        apt_mutated=1
        mv -f "$wr_tmp" "$extra_f" || { rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""; die "写入 ${extra_f} 失败"; }
        _MIRROR_STAGE_TMP=""
        ;;
    esac
  done < <(list_distro_apt_files)

  if [ -n "$target_deb822" ]; then
    local preserved_stanzas="" deb_types="deb" sl_line
    preserved_stanzas="$(_extract_nondistro_deb822_stanzas "$target_deb822" "$os_id" "$codename")"
    if [ "$extra_has_deb_src" -eq 1 ] || _scan_deb822_file "$target_deb822" "$os_id" "$codename" has_distro_deb_src; then
      deb_types="deb deb-src"
    elif [ -f /etc/apt/sources.list ]; then
      while IFS= read -r sl_line || [ -n "$sl_line" ]; do
        if [[ "$sl_line" =~ ^[[:space:]]*deb-src[[:space:]] ]] && is_distro_apt_line "$sl_line" "$os_id" "$codename"; then
          deb_types="deb deb-src"
          break
        fi
      done < /etc/apt/sources.list
    fi
    wr_tmp="$(mktemp "$(dirname "$target_deb822")/.foxvps.XXXXXX")" || die "创建临时文件失败"
    _MIRROR_STAGE_TMP="$wr_tmp"
    if ! {
      printf '# Managed by Foxvps mirror (%s)\n' "$mirror_key" \
      && printf 'Types: %s\n' "$deb_types" \
      && printf 'URIs: %s\n' "$main_uri" \
      && printf 'Suites: %s %s-updates %s-backports\n' "$codename" "$codename" "$codename" \
      && printf 'Components: %s\n' "$comps" \
      && { [ -z "$signed_by" ] || printf 'Signed-By: %s\n' "$signed_by"; } \
      && printf '\n' \
      && printf 'Types: %s\n' "$deb_types" \
      && printf 'URIs: %s\n' "$sec_uri" \
      && printf 'Suites: %s-security\n' "$codename" \
      && printf 'Components: %s\n' "$comps" \
      && { [ -z "$signed_by" ] || printf 'Signed-By: %s\n' "$signed_by"; } \
      && { [ -z "$preserved_stanzas" ] || printf '\n# Preserved non-distro/disabled stanzas\n\n%s\n' "$preserved_stanzas"; }
    } > "$wr_tmp" || [ ! -s "$wr_tmp" ]; then
      rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""
      die "写入 ${target_deb822} 暂存文件失败（可能磁盘空间不足）"
    fi
    if [ -n "$check_dir" ]; then
      if ! {
        printf 'Types: %s\n' "$deb_types" \
        && printf 'URIs: %s\n' "$main_uri" \
        && printf 'Suites: %s %s-updates %s-backports\n' "$codename" "$codename" "$codename" \
        && printf 'Components: %s\n' "$comps" \
        && { [ -z "$signed_by" ] || printf 'Signed-By: %s\n' "$signed_by"; } \
        && printf '\n' \
        && printf 'Types: %s\n' "$deb_types" \
        && printf 'URIs: %s\n' "$sec_uri" \
        && printf 'Suites: %s-security\n' "$codename" \
        && printf 'Components: %s\n' "$comps" \
        && { [ -z "$signed_by" ] || printf 'Signed-By: %s\n' "$signed_by"; }
      } > "${check_dir}/foxvps-mirror.sources" || [ ! -s "${check_dir}/foxvps-mirror.sources" ]; then
        rm -f "$wr_tmp" "${check_dir}/foxvps-mirror.sources"; _MIRROR_STAGE_TMP=""
        die "写入软件源校验暂存文件失败（可能磁盘空间不足）"
      fi
    fi
    if [ -n "$preserved_stanzas" ]; then
      warn "检测到 ${target_deb822} 包含非发行版或已禁用源段，已原样保留；如为旧自定义镜像请手动清理"
    fi
    if [ ! -L "$target_deb822" ] && [ -f "$target_deb822" ]; then
      chmod --reference="$target_deb822" "$wr_tmp" 2>/dev/null || chmod 644 "$wr_tmp" 2>/dev/null || true
      chown --reference="$target_deb822" "$wr_tmp" 2>/dev/null || true
    else
      chmod 644 "$wr_tmp" 2>/dev/null || true
    fi
    apt_mutated=1
    mv -f "$wr_tmp" "$target_deb822" || { rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""; die "写入 ${target_deb822} 失败"; }
    _MIRROR_STAGE_TMP=""
    if [ -f /etc/apt/sources.list ] && grep -qE '^[[:space:]]*deb(-src)?[[:space:]]' /etc/apt/sources.list 2>/dev/null; then
      # 逐行精准判断：仅注释发行版官方/镜像源行，原样保留任何第三方 deb 行
      local sl_tmp sl_line sl_write_ok=1
      sl_tmp="$(mktemp "/etc/apt/.foxvps.XXXXXX")" || die "创建临时文件失败"
      _MIRROR_STAGE_TMP="$sl_tmp"
      if ! {
        while IFS= read -r sl_line || [ -n "$sl_line" ]; do
          if [[ "$sl_line" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] && is_distro_apt_line "$sl_line" "$os_id" "$codename"; then
            printf '# [Foxvps mirror] %s\n' "$sl_line" || { sl_write_ok=0; break; }
          else
            printf '%s\n' "$sl_line" || { sl_write_ok=0; break; }
          fi
        done < /etc/apt/sources.list
        [ "$sl_write_ok" -eq 1 ]
      } > "$sl_tmp" || [ ! -s "$sl_tmp" ]; then
        rm -f "$sl_tmp"; _MIRROR_STAGE_TMP=""
        die "写入 /etc/apt/sources.list 暂存文件失败（可能磁盘空间不足）"
      fi
      if [ ! -L /etc/apt/sources.list ] && [ -f /etc/apt/sources.list ]; then
        chmod --reference=/etc/apt/sources.list "$sl_tmp" 2>/dev/null || chmod 644 "$sl_tmp" 2>/dev/null || true
        chown --reference=/etc/apt/sources.list "$sl_tmp" 2>/dev/null || true
      else
        chmod 644 "$sl_tmp" 2>/dev/null || true
      fi
      apt_mutated=1
      mv -f "$sl_tmp" /etc/apt/sources.list || { rm -f "$sl_tmp"; _MIRROR_STAGE_TMP=""; die "更新 /etc/apt/sources.list 失败"; }
      _MIRROR_STAGE_TMP=""
    fi
  else
    local preserved="" sl_line has_distro_src="$extra_has_deb_src"
    if [ -f /etc/apt/sources.list ]; then
      while IFS= read -r sl_line || [ -n "$sl_line" ]; do
        [[ "$sl_line" =~ ^[[:space:]]*deb(-src)?[[:space:]] ]] || continue
        if is_distro_apt_line "$sl_line" "$os_id" "$codename"; then
          [[ "$sl_line" =~ ^[[:space:]]*deb-src[[:space:]] ]] && has_distro_src=1
          continue
        fi
        preserved+="${sl_line}"$'\n'
      done < /etc/apt/sources.list
    fi
    wr_tmp="$(mktemp "/etc/apt/.foxvps.XXXXXX")" || die "创建临时文件失败"
    _MIRROR_STAGE_TMP="$wr_tmp"
    if ! cat > "$wr_tmp" << EOF
# Managed by Foxvps mirror (${mirror_key})
deb ${main_uri} ${codename} ${comps}
deb ${main_uri} ${codename}-updates ${comps}
deb ${main_uri} ${codename}-backports ${comps}
deb ${sec_uri} ${codename}-security ${comps}
EOF
    then
      rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""
      die "写入 /etc/apt/sources.list 暂存文件失败（可能磁盘空间不足）"
    fi
    if [ ! -s "$wr_tmp" ]; then
      rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""
      die "写入 /etc/apt/sources.list 暂存文件失败（内容为空）"
    fi
    if [ "$has_distro_src" -eq 1 ]; then
      if ! cat >> "$wr_tmp" << EOF
deb-src ${main_uri} ${codename} ${comps}
deb-src ${main_uri} ${codename}-updates ${comps}
deb-src ${main_uri} ${codename}-backports ${comps}
deb-src ${sec_uri} ${codename}-security ${comps}
EOF
      then
        rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""
        die "追加 /etc/apt/sources.list deb-src 暂存内容失败（可能磁盘空间不足）"
      fi
    fi
    if [ -n "$check_dir" ]; then
      if ! cp -f "$wr_tmp" "${check_dir}/foxvps-mirror.list" || [ ! -s "${check_dir}/foxvps-mirror.list" ]; then
        rm -f "$wr_tmp" "${check_dir}/foxvps-mirror.list"; _MIRROR_STAGE_TMP=""
        die "写入软件源校验暂存文件失败（可能磁盘空间不足）"
      fi
    fi
    if [ -n "$preserved" ]; then
      if ! printf '\n# Preserved non-distro entries\n%s' "$preserved" >> "$wr_tmp"; then
        rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""
        die "追加保留的第三方源条目失败（可能磁盘空间不足）"
      fi
      warn "检测到 /etc/apt/sources.list 包含非标准发行版或第三方条目，已原样保留；如为多架构或旧自定义镜像请检查是否与新源重复"
    fi
    if [ ! -L /etc/apt/sources.list ] && [ -f /etc/apt/sources.list ]; then
      chmod --reference=/etc/apt/sources.list "$wr_tmp" 2>/dev/null || chmod 644 "$wr_tmp" 2>/dev/null || true
      chown --reference=/etc/apt/sources.list "$wr_tmp" 2>/dev/null || true
    else
      chmod 644 "$wr_tmp" 2>/dev/null || true
    fi
    apt_mutated=1
    mv -f "$wr_tmp" /etc/apt/sources.list || { rm -f "$wr_tmp"; _MIRROR_STAGE_TMP=""; die "写入 /etc/apt/sources.list 失败"; }
    _MIRROR_STAGE_TMP=""
  fi
}

cmd_mirror() {
  local target="" use_http=0 yes=0 nonroot_hint=0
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
  local detected_deb822=""
  detected_deb822="$(_detect_target_deb822 "$os_id" || true)"
  if [ -n "$detected_deb822" ]; then
    fmt="DEB822 (${detected_deb822})"
  fi

  if [ -z "$target" ]; then
    if [ -t 0 ] && [ "$(id -u)" -eq 0 ]; then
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
      read -r -p "请选择: " c || { printf '\n'; [ "${FOXVPS_FROM_MENU:-0}" -eq 1 ] && return 2 || return 0; }
      case "$c" in
        1) target="aliyun" ;;
        2) target="tuna" ;;
        3) target="ustc" ;;
        4) target="tencent" ;;
        5) target="official" ;;
        6) target="restore" ;;
        0|q|Q|"") [ "${FOXVPS_FROM_MENU:-0}" -eq 1 ] && return 2 || return 0 ;;
        *) die "无效选项: ${c}" ;;
      esac
    else
      [ -t 0 ] && [ "$(id -u)" -ne 0 ] && nonroot_hint=1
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
    [ "$nonroot_hint" -eq 1 ] && info "当前非 root，仅展示只读状态；如需切换或还原软件源请执行: sudo foxvps mirror"
    return 0
  fi

  need_root; need_apt; take_lock

  if [ "$target" = "restore" ]; then
    [ -f "$APT_OWNED" ] && [ -d "$APT_BACKUP_DIR" ] || die "未检测到 Foxvps 切换前的软件源备份"
    restore_apt_from_dir "$APT_BACKUP_DIR" || die "还原软件源备份失败（备份清单缺失或异常，保留备份目录）"
    if ! (rm -f "$APT_OWNED" && rm -rf "$APT_BACKUP_DIR"); then
      die "已还原原始软件源，但清理备份标记或目录（${APT_OWNED}、${APT_BACKUP_DIR}）失败"
    fi
    APT_UPDATED=0
    (apt_update_once) || warn "已还原原始软件源，但 apt-get update 失败（可能原镜像源本身异常）"
    cleanup_snapshot_if_idle
    ok "已还原原始系统软件源"
    return 0
  fi

  case "$os_id" in
    debian|ubuntu) ;;
    *) die "仅支持 Debian / Ubuntu 切换软件源（当前: ${os_id:-unknown}）" ;;
  esac
  [ -n "$codename" ] || die "无法从 /etc/os-release 识别 VERSION_CODENAME"

  local scheme="https" label tmp_prev was_owned=0 apt_mutated=0 mirror_committed=0 mirror_host_pat="" apt_err="" apt_ok=0 _MIRROR_STAGE_TMP=""
  if [ "$use_http" -eq 1 ]; then
    scheme="http"
  elif ! apt_https_ready; then
    warn "未检测到可用 HTTPS CA 证书（/etc/ssl/certs/ca-certificates.crt），默认拒绝静默降级为明文 HTTP 源"
    if [ "$yes" -eq 1 ]; then
      die "非交互模式请先安装 ca-certificates，或显式传入 --http 确认使用明文 HTTP 源"
    fi
    [ -t 0 ] || die "非交互模式请先安装 ca-certificates，或显式传入 --http 确认使用明文 HTTP 源"
    confirm "仍要确认降级使用明文 HTTP 源（仍保持 APT GPG 签名校验）吗？" n || die "已取消"
    scheme="http"
  fi
  label="$(mirror_label "$target")"
  case "$target" in
    official) mirror_host_pat='(deb\.debian\.org|archive\.ubuntu\.com|security\.ubuntu\.com|ports\.ubuntu\.com)/(debian|debian-security|ubuntu|ubuntu-ports)(/|[[:space:]]|'\''|$)' ;;
    aliyun)   mirror_host_pat='mirrors\.aliyun\.com/(debian|debian-security|ubuntu|ubuntu-ports)(/|[[:space:]]|'\''|$)' ;;
    tuna)     mirror_host_pat='mirrors\.tuna\.tsinghua\.edu\.cn/(debian|debian-security|ubuntu|ubuntu-ports)(/|[[:space:]]|'\''|$)' ;;
    ustc)     mirror_host_pat='mirrors\.ustc\.edu\.cn/(debian|debian-security|ubuntu|ubuntu-ports)(/|[[:space:]]|'\''|$)' ;;
    tencent)  mirror_host_pat='mirrors\.cloud\.tencent\.com/(debian|debian-security|ubuntu|ubuntu-ports)(/|[[:space:]]|'\''|$)' ;;
  esac

  require_confirm "将系统软件源切换为 ${label}（${scheme}，保留第三方源如 docker.sources），是否继续？" y "$yes"

  [ -f "$APT_OWNED" ] && was_owned=1
  tmp_prev="$(mktemp -d)" || die "创建临时备份目录失败"
  if ! save_apt_state_to_dir "$tmp_prev"; then
    rm -rf "$tmp_prev"
    die "备份当前软件源状态失败，未做任何修改"
  fi
  _mirror_cleanup_on_exit() {
    [ -n "${_MIRROR_STAGE_TMP:-}" ] && rm -f "$_MIRROR_STAGE_TMP"
    local restore_ok=1
    if [ "${mirror_committed:-0}" -eq 0 ] && [ -n "${tmp_prev:-}" ] && [ -d "${tmp_prev:-}" ]; then
      if [ "${apt_mutated:-0}" -eq 1 ]; then
        if ! restore_apt_from_dir "$tmp_prev"; then
          restore_ok=0
          warn "还原临时软件源备份失败，已保留备份目录（${tmp_prev}）与原源备份以便手动恢复或重试 foxvps mirror restore"
        else
          info "已还原原软件源"
        fi
      fi
      if [ "$restore_ok" -eq 1 ]; then
        if [ "${was_owned:-0}" -eq 0 ]; then
          rm -f "$APT_OWNED" && rm -rf "$APT_BACKUP_DIR" || restore_ok=0
        fi
        [ "$restore_ok" -eq 1 ] && cleanup_snapshot_if_idle
      fi
    fi
    if [ "$restore_ok" -eq 1 ] && [ -n "${tmp_prev:-}" ]; then
      rm -rf "$tmp_prev"
    fi
  }
  trap 'trap "" INT TERM; _mirror_cleanup_on_exit; unset -f _mirror_cleanup_on_exit' EXIT
  trap 'trap "" INT TERM; if [ "${apt_mutated:-0}" -eq 1 ]; then warn "换源已中断，正在还原原软件源..."; else warn "换源已中断"; fi; exit 130' INT
  trap 'trap "" INT TERM; if [ "${apt_mutated:-0}" -eq 1 ]; then warn "换源已中断，正在还原原软件源..."; else warn "换源已中断"; fi; exit 143' TERM
  if ! backup_apt_orig_once; then
    die "保存原始软件源备份失败，未修改系统软件源"
  fi
  mkdir -p "${tmp_prev}/check.d" || die "创建软件源校验临时目录失败"
  write_apt_sources "$os_id" "$codename" "$arch" "$target" "$scheme" "${tmp_prev}/check.d"

  info "正在使用新源校验 apt-get update..."
  if apt_err="$(LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" -o APT::Update::Error-Mode=any update -qq 2>&1 9>&-)"; then
    apt_ok=1
  else
    [ -n "$apt_err" ] && printf '%s\n' "$apt_err" >&2
    local mirror_has_exp=0 mirror_has_future=0 mirror_has_fetch=0 err_has_exp=0 err_has_future=0 err_has_fetch=0
    LC_ALL=C awk '/^E:[[:space:]]+Release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]+ is expired \(invalid since [^)]+\)\. Updates for this repository will not be applied\.$/ {hit=1} END{exit !hit}' <<< "$apt_err" && err_has_exp=1
    LC_ALL=C awk '/^E:[[:space:]]+Release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]+ is not valid yet \(invalid for another [^)]+\)\. Updates for this repository will not be applied\.$/ {hit=1} END{exit !hit}' <<< "$apt_err" && err_has_future=1
    LC_ALL=C awk '/^[EW]:[[:space:]]+Failed to fetch[[:space:]]+/ {hit=1} END{exit !hit}' <<< "$apt_err" && err_has_fetch=1
    if [ -n "$mirror_host_pat" ] && [ "$err_has_exp" -eq 1 ] \
      && LC_ALL=C MIRROR_HOST_PAT="$mirror_host_pat" awk '$0 ~ ("^E:[[:space:]]+Release file for https?://" ENVIRON["MIRROR_HOST_PAT"] "[^[:space:]]* is expired \\(invalid since ") {hit=1} END{exit !hit}' <<< "$apt_err"; then
      mirror_has_exp=1
    fi
    if [ -n "$mirror_host_pat" ] && [ "$err_has_future" -eq 1 ] \
      && LC_ALL=C MIRROR_HOST_PAT="$mirror_host_pat" awk '$0 ~ ("^E:[[:space:]]+Release file for https?://" ENVIRON["MIRROR_HOST_PAT"] "[^[:space:]]* is not valid yet \\(invalid for another ") {hit=1} END{exit !hit}' <<< "$apt_err"; then
      mirror_has_future=1
    fi
    if [ -n "$mirror_host_pat" ] \
      && LC_ALL=C MIRROR_HOST_PAT="$mirror_host_pat" awk '$0 ~ ("^[EW]:[[:space:]]+(Failed to fetch[[:space:]]+|The repository[[:space:]]+'\''?)https?://" ENVIRON["MIRROR_HOST_PAT"]) {hit=1} END{exit !hit}' <<< "$apt_err"; then
      mirror_has_fetch=1
    fi
    if [ "$mirror_has_exp" -eq 1 ]; then
      warn "新切换的 ${label} 镜像站自身 Release 文件已过期，将自动还原"
    elif [ "$mirror_has_future" -eq 1 ]; then
      warn "检测到系统时钟落后于新切换 ${label} 镜像站 Release 时间戳（is not valid yet），请先校对系统时间（如 timedatectl set-ntp true）后再换源，已自动还原"
    elif [ "$mirror_has_fetch" -eq 1 ]; then
      warn "新切换的 ${label} 镜像站拉取失败或不可达，将自动还原"
    elif [ "$err_has_exp" -eq 1 ] || [ "$err_has_future" -eq 1 ] || [ "$err_has_fetch" -eq 1 ]; then
      if [ -n "$mirror_host_pat" ] && LC_ALL=C MIRROR_HOST_PAT="$mirror_host_pat" awk '/^E:/ && $0 ~ ("https?://" ENVIRON["MIRROR_HOST_PAT"]) {bad=1} END{exit !bad}' <<< "$apt_err"; then
        warn "apt-get update 存在涉及 ${label} 镜像站的错误，将自动还原"
      elif LC_ALL=C awk '/^E:/ && $0 !~ /^E:[[:space:]]+(Release file for (https?:\/\/|mirror\+file:\/+)[^[:space:]]+ is (expired \(invalid since [^)]+\)|not valid yet \(invalid for another [^)]+\))\. Updates for this repository will not be applied\.|Failed to fetch[[:space:]]+|Some index files failed to download\.)/ {bad=1} END{exit !bad}' <<< "$apt_err"; then
        warn "apt-get update 存在除日期/过期/拉取失败外的其他错误，将自动还原"
      else
        warn "检测到保留的第三方仓库存在日期/过期或拉取失败错误，改为严格独立校验新切换的 ${label} 系统源（启用 Error-Mode=any，不放宽 Check-Date / Valid-Until）..."
        LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get "${APT_NET_OPTS[@]}" \
          -o APT::Update::Error-Mode=any \
          -o Dir::Etc::sourcelist=/dev/null \
          -o Dir::Etc::sourceparts="${tmp_prev}/check.d" \
          -o APT::Get::List-Cleanup=0 \
          update -qq 9>&- && apt_ok=1 || apt_ok=0
      fi
    fi
  fi

  if [ "$apt_ok" -eq 1 ]; then
    trap "" INT TERM
    mirror_committed=1
    rm -rf "$tmp_prev"
    trap - EXIT INT TERM
    unset -f _mirror_cleanup_on_exit
    APT_UPDATED=1
    ok "已切换系统软件源为 ${label}（${scheme}），apt-get update 校验通过"
  else
    trap "" INT TERM
    local restore_ok=1
    if ! restore_apt_from_dir "$tmp_prev"; then
      restore_ok=0
      warn "还原临时软件源备份时出现错误，已保留原源备份与临时目录（${tmp_prev}）以便重试 foxvps mirror restore / foxvps rollback"
    fi
    if [ "$restore_ok" -eq 1 ]; then
      if [ "$was_owned" -eq 0 ]; then
        if rm -f "$APT_OWNED" && rm -rf "$APT_BACKUP_DIR"; then
          cleanup_snapshot_if_idle
        else
          warn "清理原始软件源备份标记或目录失败"
        fi
      else
        cleanup_snapshot_if_idle
      fi
      mirror_committed=1
      rm -rf "$tmp_prev"
      trap - EXIT INT TERM
      unset -f _mirror_cleanup_on_exit
      die "切换为 ${label} 后 apt-get update 校验失败，已自动还原原软件源"
    else
      mirror_committed=1
      trap - EXIT INT TERM
      unset -f _mirror_cleanup_on_exit
      die "切换为 ${label} 后 apt-get update 校验失败且自动还原未完全成功，已保留备份（${APT_BACKUP_DIR}、${tmp_prev}），请排查磁盘/挂载后运行 foxvps mirror restore"
    fi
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

  if [ "$yes" -eq 0 ]; then
    [ -t 0 ] || die "非交互模式执行回滚请显式传入 --yes"
    warn "将移除 Foxvps 写入的 BBR/ZRAM/日志/Fail2ban/换源配置，并恢复原时区、关闭由 Foxvps 开启的 UFW 防火墙（默认保留 SSH 端口与 Swap 文件）"
    confirm "确认执行回滚？" n || die "已取消"
  fi

  local keep_swap_sysctl=0 touched_bbr=0 touched_mem=0 touched_init=0 rb_warns=0
  if [ "$purge_swap" -eq 0 ] && [ -f "$SWAP_OWNED" ] && [ -f "$SYSCTL_MEM" ] && grep -q 'foxvps-swap' "$SYSCTL_MEM" 2>/dev/null; then
    keep_swap_sysctl=1
  fi
  if [ -f "$SYSCTL_BBR_BACKUP" ] || [ -L "$SYSCTL_BBR_BACKUP" ]; then
    if restore_file_atomic "$SYSCTL_BBR_BACKUP" "$SYSCTL_BBR" && rm -f "$BBR_OWNED" && rm -f "$SYSCTL_BBR_BACKUP"; then
      touched_bbr=1
      info "已恢复原 ${SYSCTL_BBR}"
    else
      warn "恢复原 ${SYSCTL_BBR} 失败（保留原备份）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$BBR_OWNED" ]; then
    if rm -f "$SYSCTL_BBR"; then
      rm -f "$BBR_OWNED" || { warn "清理归属标记 ${BBR_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
      touched_bbr=1
    else
      warn "移除 ${SYSCTL_BBR} 失败（保留归属标记 ${BBR_OWNED}）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$SYSCTL_BBR" ] || [ -L "$SYSCTL_BBR" ]; then
    info "检测到无托管标记的 ${SYSCTL_BBR}（可能为手动配置），未自动删除"
  fi
  if [ -f "$SYSCTL_TCP" ]; then
    info "检测到手动 TCP 调优文件 ${SYSCTL_TCP}，未自动删除（请按 docs/tcp-tuning.md 手动回滚）"
  fi
  local had_managed_mem=0
  if [ -f "$ZRAM_OWNED" ] || [ -f "$ZRAM_BACKUP" ] || [ -L "$ZRAM_BACKUP" ] || { [ "$purge_swap" -eq 1 ] && [ -f "$SWAP_OWNED" ]; } || { [ "$keep_swap_sysctl" -eq 0 ] && { [ -f "$SYSCTL_MEM_BACKUP" ] || [ -L "$SYSCTL_MEM_BACKUP" ]; }; }; then
    had_managed_mem=1
  fi
  [ -f "$INIT_OWNED" ] && touched_init=1

  if [ -f "$ZRAM_OWNED" ] || [ -f "$ZRAM_BACKUP" ] || [ -L "$ZRAM_BACKUP" ]; then
    if (FOXVPS_IN_ROLLBACK=1 cmd_zram --off); then
      touched_mem=1
    else
      warn "关闭 ZRAM 时出现警告，继续回滚其余项"
      rb_warns=$(( rb_warns + 1 ))
    fi
  else
    { [ -f "$ZRAM_CONF" ] || [ -L "$ZRAM_CONF" ]; } && info "检测到无托管标记的 ${ZRAM_CONF}（可能为手动配置），未自动删除"
    if { [ -f "$SYSCTL_MEM" ] || [ -L "$SYSCTL_MEM" ]; } && [ "$keep_swap_sysctl" -eq 0 ] && [ "$had_managed_mem" -eq 0 ]; then
      info "检测到无托管标记的 ${SYSCTL_MEM}（可能为手动配置），未自动删除"
    fi
  fi

  if [ "$purge_swap" -eq 1 ] && [ -f "$SWAP_OWNED" ]; then
    if (FOXVPS_IN_ROLLBACK=1 cmd_swap --off); then
      touched_mem=1
    else
      warn "关闭 Swap 时出现警告，继续回滚其余项"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$SWAP_OWNED" ]; then
    info "已保留 Foxvps 创建的 /swapfile（如需一并删除请加 --purge-swap）"
  fi

  if [ "$keep_swap_sysctl" -eq 0 ] \
    && [ ! -f "$ZRAM_OWNED" ] && [ ! -f "$ZRAM_BACKUP" ] && [ ! -L "$ZRAM_BACKUP" ] \
    && [ ! -f "$SWAP_OWNED" ] \
    && { [ -f "$SYSCTL_MEM_BACKUP" ] || [ -L "$SYSCTL_MEM_BACKUP" ]; }; then
    if restore_file_atomic "$SYSCTL_MEM_BACKUP" "$SYSCTL_MEM" && rm -f "$SYSCTL_MEM_BACKUP"; then
      touched_mem=1
      info "已恢复原 ${SYSCTL_MEM}"
    else
      warn "恢复原 ${SYSCTL_MEM} 失败（保留原备份）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  fi

  if [ -f "$JOURNAL_BACKUP" ] || [ -L "$JOURNAL_BACKUP" ]; then
    if restore_file_atomic "$JOURNAL_BACKUP" "$JOURNAL_CONF" && rm -f "$JOURNAL_OWNED" && rm -f "$JOURNAL_BACKUP"; then
      systemctl restart systemd-journald 9>&- 2>/dev/null || { warn "重启 systemd-journald 失败"; rb_warns=$(( rb_warns + 1 )); }
    else
      warn "恢复原 ${JOURNAL_CONF} 失败（保留原备份）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$JOURNAL_OWNED" ]; then
    if rm -f "$JOURNAL_CONF"; then
      rm -f "$JOURNAL_OWNED" || { warn "清理归属标记 ${JOURNAL_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
      systemctl restart systemd-journald 9>&- 2>/dev/null || { warn "重启 systemd-journald 失败"; rb_warns=$(( rb_warns + 1 )); }
    else
      warn "移除 ${JOURNAL_CONF} 失败（保留归属标记 ${JOURNAL_OWNED}）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$JOURNAL_CONF" ] || [ -L "$JOURNAL_CONF" ]; then
    info "检测到无托管标记的 ${JOURNAL_CONF}（可能为手动配置），未自动删除"
  fi

  local f2b_restored_from_backup=0 f2b_should_sync_svc=0 f2b_removed_managed=0
  local snap_f2b_active="" snap_f2b_enabled=""
  if [ -f "$SNAPSHOT" ]; then
    snap_f2b_active="$( (source "$SNAPSHOT"; printf '%s' "${F2B_WAS_ACTIVE:-}") 2>/dev/null || true )"
    snap_f2b_enabled="$( (source "$SNAPSHOT"; printf '%s' "${F2B_WAS_ENABLED:-}") 2>/dev/null || true )"
  fi
  if [ -f "$F2B_BACKUP" ] || [ -L "$F2B_BACKUP" ]; then
    if restore_file_atomic "$F2B_BACKUP" "$F2B_CONF" && rm -f "$F2B_OWNED" && rm -f "$F2B_BACKUP"; then
      f2b_restored_from_backup=1
      f2b_should_sync_svc=1
    else
      warn "恢复原 ${F2B_CONF} 失败（保留原备份）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$F2B_OWNED" ]; then
    if rm -f "$F2B_CONF"; then
      rm -f "$F2B_OWNED" || { warn "清理归属标记 ${F2B_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
      f2b_removed_managed=1
      f2b_should_sync_svc=1
    else
      warn "移除 ${F2B_CONF} 失败（保留归属标记 ${F2B_OWNED}）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  elif [ -f "$F2B_CONF" ] || [ -L "$F2B_CONF" ]; then
    info "检测到无托管标记的 ${F2B_CONF}（可能为手动配置），未自动删除"
  fi
  if [ "$f2b_should_sync_svc" -eq 1 ]; then
    if [ "$snap_f2b_active" = "0" ] && [ "$snap_f2b_enabled" = "0" ]; then
      if systemctl is-active --quiet fail2ban 2>/dev/null || systemctl is-enabled --quiet fail2ban 2>/dev/null; then
        local f2b_sd_ok=1
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
          systemctl stop fail2ban 9>&- 2>/dev/null || { warn "停止 fail2ban 失败"; f2b_sd_ok=0; rb_warns=$(( rb_warns + 1 )); }
        fi
        if systemctl is-enabled --quiet fail2ban 2>/dev/null; then
          systemctl disable fail2ban 9>&- >/dev/null 2>&1 || { warn "禁用 fail2ban 开机自启失败"; f2b_sd_ok=0; rb_warns=$(( rb_warns + 1 )); }
        fi
        [ "$f2b_sd_ok" -eq 1 ] && info "已停止并禁用由 Foxvps 启用的 fail2ban"
      fi
    elif [ "$snap_f2b_active" = "0" ] && [ "$snap_f2b_enabled" = "1" ]; then
      if systemctl is-active --quiet fail2ban 2>/dev/null; then
        if systemctl stop fail2ban 9>&- 2>/dev/null; then
          info "已停止 fail2ban（按基线快照保留开机自启状态）"
        else
          warn "停止 fail2ban 失败"
          rb_warns=$(( rb_warns + 1 ))
        fi
      fi
    else
      local f2b_cfg_ok=0
      if command -v fail2ban-client >/dev/null 2>&1; then
        fail2ban-client -t >/dev/null 2>&1 && f2b_cfg_ok=1
      elif [ -f /var/log/auth.log ]; then
        f2b_cfg_ok=1
      fi
      if [ "$f2b_cfg_ok" -eq 1 ]; then
        if systemctl is-active --quiet fail2ban 2>/dev/null; then
          if systemctl restart fail2ban 9>&- 2>/dev/null; then
            info "已恢复 ${F2B_CONF} 状态并重载既有 fail2ban 服务"
          else
            systemctl stop fail2ban 9>&- 2>/dev/null || true
            systemctl disable fail2ban 9>&- >/dev/null 2>&1 || true
            warn "恢复 ${F2B_CONF} 状态后 fail2ban 配置校验/重启失败，已停止并禁用 fail2ban"
            rb_warns=$(( rb_warns + 1 ))
          fi
        fi
        if [ "$snap_f2b_enabled" = "0" ] && systemctl is-enabled --quiet fail2ban 2>/dev/null; then
          if systemctl disable fail2ban 9>&- >/dev/null 2>&1; then
            info "已按基线快照取消 fail2ban 开机自启（保持当前运行状态）"
          else
            warn "取消 fail2ban 开机自启失败"
            rb_warns=$(( rb_warns + 1 ))
          fi
        fi
      elif systemctl is-active --quiet fail2ban 2>/dev/null || systemctl is-enabled --quiet fail2ban 2>/dev/null; then
        systemctl stop fail2ban 9>&- 2>/dev/null || true
        systemctl disable fail2ban 9>&- >/dev/null 2>&1 || true
        warn "恢复 ${F2B_CONF} 状态后 fail2ban 配置校验/重启失败，已停止并禁用 fail2ban"
        rb_warns=$(( rb_warns + 1 ))
      fi
    fi
  fi

  if [ -f "$APT_OWNED" ] && [ -d "$APT_BACKUP_DIR" ]; then
    if restore_apt_from_dir "$APT_BACKUP_DIR"; then
      if rm -f "$APT_OWNED" && rm -rf "$APT_BACKUP_DIR"; then
        info "已还原原始系统软件源"
      else
        warn "已还原原始系统软件源，但清理备份标记或目录（${APT_OWNED}、${APT_BACKUP_DIR}）失败"
        rb_warns=$(( rb_warns + 1 ))
      fi
    else
      warn "还原原始系统软件源失败（保留备份目录 ${APT_BACKUP_DIR}）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  fi

  if [ -f /etc/hosts ] && LC_ALL=C awk '/^127\.0\.0\.1 [A-Za-z0-9._-]+ # foxvps\r?$/{f=1} END{exit !f}' /etc/hosts 2>/dev/null; then
    if (
      hosts_tmp=""
      trap 'rm -f "${hosts_tmp:-}"' EXIT
      trap 'rm -f "${hosts_tmp:-}"; exit 130' INT
      trap 'rm -f "${hosts_tmp:-}"; exit 143' TERM
      hosts_tmp="$(mktemp)" || exit 1
      LC_ALL=C awk '!/^127\.0\.0\.1 [A-Za-z0-9._-]+ # foxvps\r?$/' /etc/hosts > "$hosts_tmp" 2>/dev/null && replace_file_atomic /etc/hosts "$hosts_tmp"
    ); then
      info "已清理 Foxvps 追加的 /etc/hosts 条目"
    else
      warn "清理 /etc/hosts 中 Foxvps 条目失败（可能是只读或受限挂载）"
      rb_warns=$(( rb_warns + 1 ))
    fi
  fi

  local ufw_will_disable=0
  if [ -f "$SNAPSHOT" ]; then
    local snap_ufw_was_active=1
    snap_ufw_was_active="$( (source "$SNAPSHOT"; printf '%s' "${UFW_WAS_ACTIVE:-1}") 2>/dev/null || echo 1 )"
    [ -f "$UFW_OWNED" ] && [ "$snap_ufw_was_active" -eq 0 ] && ufw_will_disable=1
  fi

  local rb_ports="" rb_p
  if [ "$include_ssh" -eq 1 ]; then
    if [ ! -e "$SSH_SOCKET_BACKUP" ] && [ ! -L "$SSH_SOCKET_BACKUP" ] && { [ -e "${SSH_SOCKET_BACKUP}.legacy" ] || [ -L "${SSH_SOCKET_BACKUP}.legacy" ]; }; then
      rm -f "${SSH_SOCKET_BACKUP}.legacy" || { warn "清理残留标记 ${SSH_SOCKET_BACKUP}.legacy 失败"; rb_warns=$(( rb_warns + 1 )); }
    fi
    local has_ssh_bak=0
    if [ -e "$SSH_PORT_BACKUP" ] || [ -L "$SSH_PORT_BACKUP" ] || [ -e "${SSH_PORT_BACKUP}.absent" ] \
      || [ -e "$SSH_AUTH_BACKUP" ] || [ -L "$SSH_AUTH_BACKUP" ] || [ -e "${SSH_AUTH_BACKUP}.absent" ] \
      || [ -e "$SSH_SOCKET_BACKUP" ] || [ -L "$SSH_SOCKET_BACKUP" ] || [ -e "${SSH_SOCKET_BACKUP}.absent" ]; then
      has_ssh_bak=1
    fi
    if [ "$has_ssh_bak" -eq 0 ]; then
      info "未检测到 Foxvps 记录的 SSH 备份，跳过 SSH 回滚"
    else
      local rb_ssh_tmp="" had_cur_port=0 had_cur_auth=0 had_cur_sock=0 had_cur_leg=0
      local rb_port_acted=0 rb_auth_acted=0 rb_sock_acted=0 rb_sock_wrote=0 rb_leg_wrote=0 rb_stage_ok=1
      local rb_ufw_ok=1 ssh_restart_attempted=0 rb_ufw_staged=0 rb_ufw_mutated=0
      rb_ssh_tmp="$(mktemp -d)" || { warn "创建 SSH 回滚临时目录失败，已跳过 SSH 回滚（保留备份）"; rb_stage_ok=0; }
      if [ "$rb_stage_ok" -eq 1 ] && { [ -f "$SSH_PORT_CONF" ] || [ -L "$SSH_PORT_CONF" ]; }; then
        had_cur_port=1
        cp -a "$SSH_PORT_CONF" "${rb_ssh_tmp}/port.conf" || { warn "暂存 ${SSH_PORT_CONF} 失败，已跳过 SSH 回滚"; rb_stage_ok=0; }
      fi
      if [ "$rb_stage_ok" -eq 1 ] && { [ -f "$SSH_AUTH_CONF" ] || [ -L "$SSH_AUTH_CONF" ]; }; then
        had_cur_auth=1
        cp -a "$SSH_AUTH_CONF" "${rb_ssh_tmp}/auth.conf" || { warn "暂存 ${SSH_AUTH_CONF} 失败，已跳过 SSH 回滚"; rb_stage_ok=0; }
      fi
      if [ "$rb_stage_ok" -eq 1 ] && { [ -f "$SSH_SOCKET_DROPIN" ] || [ -L "$SSH_SOCKET_DROPIN" ]; }; then
        had_cur_sock=1
        cp -a "$SSH_SOCKET_DROPIN" "${rb_ssh_tmp}/sock.conf" || { warn "暂存 ${SSH_SOCKET_DROPIN} 失败，已跳过 SSH 回滚"; rb_stage_ok=0; }
      fi
      if [ "$rb_stage_ok" -eq 1 ] && { [ -f "$SSH_SOCKET_DROPIN_LEGACY" ] || [ -L "$SSH_SOCKET_DROPIN_LEGACY" ]; }; then
        had_cur_leg=1
        cp -a "$SSH_SOCKET_DROPIN_LEGACY" "${rb_ssh_tmp}/sock_leg.conf" || { warn "暂存 ${SSH_SOCKET_DROPIN_LEGACY} 失败，已跳过 SSH 回滚"; rb_stage_ok=0; }
      fi

      if [ "$rb_stage_ok" -eq 0 ]; then
        rb_warns=$(( rb_warns + 1 ))
        [ -n "$rb_ssh_tmp" ] && rm -rf "$rb_ssh_tmp"
      else
        _UFW_ALLOW_MUTATED=0
        _UFW_ALLOW_STAGE_DIR=""
        local _rb_ssh_tmp_keep=0
        _restore_rb_ssh_cur() {
          if [ -n "${_UFW_ALLOW_STAGE_DIR:-}" ]; then
            rm -rf "$_UFW_ALLOW_STAGE_DIR"
            _UFW_ALLOW_STAGE_DIR=""
          fi
          if [ "$had_cur_port" -eq 1 ]; then
            if ! restore_file_atomic "${rb_ssh_tmp}/port.conf" "$SSH_PORT_CONF"; then
              warn "恢复暂存 ${SSH_PORT_CONF} 失败"
              _rb_ssh_tmp_keep=1
            fi
          elif [ "$rb_port_acted" -ne 0 ]; then
            if ! rm -f "$SSH_PORT_CONF"; then
              warn "移除 ${SSH_PORT_CONF} 失败"
              _rb_ssh_tmp_keep=1
            fi
          fi
          if [ "$had_cur_auth" -eq 1 ]; then
            if ! restore_file_atomic "${rb_ssh_tmp}/auth.conf" "$SSH_AUTH_CONF"; then
              warn "恢复暂存 ${SSH_AUTH_CONF} 失败"
              _rb_ssh_tmp_keep=1
            fi
          elif [ "$rb_auth_acted" -ne 0 ]; then
            if ! rm -f "$SSH_AUTH_CONF"; then
              warn "移除 ${SSH_AUTH_CONF} 失败"
              _rb_ssh_tmp_keep=1
            fi
          fi
          if [ "$had_cur_sock" -eq 1 ]; then
            if ! restore_file_atomic "${rb_ssh_tmp}/sock.conf" "$SSH_SOCKET_DROPIN"; then
              warn "恢复暂存 ${SSH_SOCKET_DROPIN} 失败"
              _rb_ssh_tmp_keep=1
            fi
          elif [ "$rb_sock_wrote" -ne 0 ]; then
            if ! rm -f "$SSH_SOCKET_DROPIN"; then
              warn "移除 ${SSH_SOCKET_DROPIN} 失败"
              _rb_ssh_tmp_keep=1
            fi
          fi
          if [ "$had_cur_leg" -eq 1 ]; then
            if ! restore_file_atomic "${rb_ssh_tmp}/sock_leg.conf" "$SSH_SOCKET_DROPIN_LEGACY"; then
              warn "恢复暂存 ${SSH_SOCKET_DROPIN_LEGACY} 失败"
              _rb_ssh_tmp_keep=1
            fi
          elif [ "$rb_leg_wrote" -ne 0 ]; then
            if ! rm -f "$SSH_SOCKET_DROPIN_LEGACY"; then
              warn "移除 ${SSH_SOCKET_DROPIN_LEGACY} 失败"
              _rb_ssh_tmp_keep=1
            fi
          fi
          if { [ "${rb_ufw_mutated:-0}" -eq 1 ] || [ "${_UFW_ALLOW_MUTATED:-0}" -eq 1 ]; } && [ "${rb_ufw_staged:-0}" -eq 1 ]; then
            if ! _ufw_restore_staged_files "${rb_ssh_tmp}/ufw" 1; then
              warn "还原回滚前 UFW 规则失败，请手动检查 ufw status numbered"
              _rb_ssh_tmp_keep=1
            fi
          fi
          if [ "${_rb_ssh_tmp_keep:-0}" -eq 1 ]; then
            warn "SSH 回滚现场恢复未完全成功，已保留临时备份目录（${rb_ssh_tmp:-无}）以便手动恢复"
          fi
          _UFW_ALLOW_MUTATED=0
          systemctl daemon-reload 9>&- 2>/dev/null || true
        }
        local rb_sock_was_active=0
        _use_ssh_socket && rb_sock_was_active=1
        trap 'trap "" INT TERM; _restore_rb_ssh_cur; [ "${ssh_restart_attempted:-0}" -eq 1 ] && { restart_ssh_daemon "${rb_sock_was_active:-0}" || true; }; [ "${_rb_ssh_tmp_keep:-0}" -eq 0 ] && rm -rf "${rb_ssh_tmp:-}"; unset -f _restore_rb_ssh_cur; exit 130' INT
        trap 'trap "" INT TERM; _restore_rb_ssh_cur; [ "${ssh_restart_attempted:-0}" -eq 1 ] && { restart_ssh_daemon "${rb_sock_was_active:-0}" || true; }; [ "${_rb_ssh_tmp_keep:-0}" -eq 0 ] && rm -rf "${rb_ssh_tmp:-}"; unset -f _restore_rb_ssh_cur; exit 143' TERM

        if [ -f "$SSH_PORT_BACKUP" ] || [ -L "$SSH_PORT_BACKUP" ]; then
          restore_file_atomic "$SSH_PORT_BACKUP" "$SSH_PORT_CONF" && rb_port_acted=1 || { warn "恢复 ${SSH_PORT_CONF} 失败（保留备份）"; rb_warns=$(( rb_warns + 1 )); }
        elif [ -f "${SSH_PORT_BACKUP}.absent" ]; then
          if rm -f "$SSH_PORT_CONF"; then rb_port_acted=2; else warn "删除 ${SSH_PORT_CONF} 失败（保留空标记）"; rb_warns=$(( rb_warns + 1 )); fi
        fi
        if [ -f "$SSH_AUTH_BACKUP" ] || [ -L "$SSH_AUTH_BACKUP" ]; then
          restore_file_atomic "$SSH_AUTH_BACKUP" "$SSH_AUTH_CONF" && rb_auth_acted=1 || { warn "恢复 ${SSH_AUTH_CONF} 失败（保留备份）"; rb_warns=$(( rb_warns + 1 )); }
        elif [ -f "${SSH_AUTH_BACKUP}.absent" ]; then
          if rm -f "$SSH_AUTH_CONF"; then rb_auth_acted=2; else warn "删除 ${SSH_AUTH_CONF} 失败（保留空标记）"; rb_warns=$(( rb_warns + 1 )); fi
        fi
        if [ -f "$SSH_SOCKET_BACKUP" ] || [ -L "$SSH_SOCKET_BACKUP" ]; then
          if [ -f "${SSH_SOCKET_BACKUP}.legacy" ]; then
            if restore_file_atomic "$SSH_SOCKET_BACKUP" "$SSH_SOCKET_DROPIN_LEGACY"; then
              rb_leg_wrote=1
              if rm -f "$SSH_SOCKET_DROPIN"; then rb_sock_acted=1; else warn "删除 ${SSH_SOCKET_DROPIN} 失败（保留备份）"; rb_warns=$(( rb_warns + 1 )); fi
            else
              warn "恢复 ${SSH_SOCKET_DROPIN_LEGACY} 失败（保留备份）"
              rb_warns=$(( rb_warns + 1 ))
            fi
          else
            if restore_file_atomic "$SSH_SOCKET_BACKUP" "$SSH_SOCKET_DROPIN"; then
              rb_sock_wrote=1
              if rm -f "$SSH_SOCKET_DROPIN_LEGACY"; then rb_sock_acted=1; else warn "删除 ${SSH_SOCKET_DROPIN_LEGACY} 失败（保留备份）"; rb_warns=$(( rb_warns + 1 )); fi
            else
              warn "恢复 ${SSH_SOCKET_DROPIN} 失败（保留备份）"
              rb_warns=$(( rb_warns + 1 ))
            fi
          fi
        elif [ -f "${SSH_SOCKET_BACKUP}.absent" ]; then
          if rm -f "$SSH_SOCKET_DROPIN" "$SSH_SOCKET_DROPIN_LEGACY"; then rb_sock_acted=2; else warn "删除 ${SSH_SOCKET_DROPIN} 失败（保留空标记）"; rb_warns=$(( rb_warns + 1 )); fi
        fi

        systemctl daemon-reload 9>&- 2>/dev/null || true
        rb_ports="$(detect_ssh_ports 0)"
        if ufw_is_active && [ "$ufw_will_disable" -eq 0 ]; then
          for rb_p in $rb_ports; do
            is_valid_port "$rb_p" || continue
            local rb_scope=""
            if ! rb_scope="$(_ufw_plan_ssh_port_scope "$rb_p")"; then
              warn "回滚前检测到 SSH 端口 ${rb_p}/tcp 的跨族或作用域防火墙冲突，已中止 SSH 回滚并还原现场"
              rb_ufw_ok=0
              break
            fi
            if [ "$rb_scope" != "SKIP" ]; then
              if [ "$rb_ufw_staged" -eq 0 ]; then
                if ! mkdir -p "${rb_ssh_tmp}/ufw" || ! _ufw_stage_files "${rb_ssh_tmp}/ufw"; then
                  warn "回滚前暂存 UFW 规则失败，已中止 SSH 回滚并还原现场"
                  rb_ufw_ok=0
                  break
                fi
                rb_ufw_staged=1
              fi
              if ! ufw_allow_ssh_port "$rb_p" "$rb_scope"; then
                warn "回滚前 UFW 放行 SSH 端口 ${rb_p}/tcp 失败，已中止 SSH 回滚并还原现场"
                rb_ufw_ok=0
                break
              fi
              rb_ufw_mutated=1
            fi
          done
        fi
        mkdir -p /run/sshd 2>/dev/null || true
        if [ "$rb_ufw_ok" -ne 1 ]; then
          rb_warns=$(( rb_warns + 1 ))
          trap "" INT TERM
          _restore_rb_ssh_cur
        elif ! sshd -t 2>/dev/null; then
          rb_warns=$(( rb_warns + 1 ))
          trap "" INT TERM
          _restore_rb_ssh_cur
          warn "还原 SSH 后语法校验失败，已恢复原现场并保留 SSH 备份，请检查 sshd -t 与端口配置"
        else
          ssh_restart_attempted=1
          if restart_ssh_daemon "$rb_sock_was_active"; then
            sleep 1
            local rb_need_v4=0 rb_check_v4=0
            if [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_CLIENT:-}" ]; then
              local rb_conn_ip
              rb_conn_ip="$(detect_ssh_client_ip)"
              if [ -n "$rb_conn_ip" ] && ! is_loopback_ip "$rb_conn_ip" && ! printf '%s' "$rb_conn_ip" | grep -q ':'; then
                rb_need_v4=1
              else
                rb_check_v4=1
              fi
            else
              rb_check_v4=1
            fi
            if [ "$rb_check_v4" -eq 1 ] && command -v ip >/dev/null 2>&1 && [ -n "$(LC_ALL=C ip -4 addr show scope global 2>/dev/null || true)" ]; then
              if systemctl is-active --quiet ssh.socket 2>/dev/null && _ssh_socket_is_v6_only; then
                rb_need_v4=0
              else
                local rb_sshd_cfg rb_af rb_v6_only=0
                rb_sshd_cfg="$(sshd_dump_config)"
                rb_af="$(printf '%s\n' "$rb_sshd_cfg" | awk '$1=="addressfamily"{print $2; exit}')"
                if [ "$rb_af" != "inet6" ]; then
                  if printf '%s\n' "$rb_sshd_cfg" | LC_ALL=C awk '
                    $1=="listenaddress" {
                      if (tolower($2) ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/) next
                      cnt++
                      if ($2 ~ /^\[/ || $2 ~ /^::/) v6++
                    }
                    END { exit !(cnt > 0 && v6 == cnt) }
                  '; then
                    rb_v6_only=1
                  fi
                  [ "$rb_v6_only" -eq 0 ] && rb_need_v4=1
                fi
              fi
            fi
            local final_ports rb_listen_ok=1 rb_v4_ok=0 rb_port_cnt=0 rb_lp
            final_ports="$(detect_ssh_ports)"
            for rb_lp in $final_ports; do
              rb_port_cnt=$(( rb_port_cnt + 1 ))
              if ! is_valid_port "$rb_lp" || ! ssh_listening_on_port "$rb_lp" 0; then
                rb_listen_ok=0
                break
              fi
              if [ "$rb_need_v4" -eq 1 ] && [ "$rb_v4_ok" -eq 0 ] && ssh_listening_on_port "$rb_lp" 1; then
                rb_v4_ok=1
              fi
            done
            if [ "$rb_port_cnt" -gt 0 ] && [ "$rb_listen_ok" -eq 1 ] && { [ "$rb_need_v4" -eq 0 ] || [ "$rb_v4_ok" -eq 1 ]; }; then
              trap 'rm -rf "${rb_ssh_tmp:-}"; exit 130' INT
              trap 'rm -rf "${rb_ssh_tmp:-}"; exit 143' TERM
              if [ "$rb_port_acted" -eq 1 ]; then rm -f "$SSH_PORT_BACKUP" || { warn "清理备份 ${SSH_PORT_BACKUP} 失败"; rb_warns=$(( rb_warns + 1 )); }; fi
              if [ "$rb_port_acted" -eq 2 ]; then rm -f "${SSH_PORT_BACKUP}.absent" || { warn "清理空标记 ${SSH_PORT_BACKUP}.absent 失败"; rb_warns=$(( rb_warns + 1 )); }; fi
              if [ "$rb_auth_acted" -eq 1 ]; then rm -f "$SSH_AUTH_BACKUP" || { warn "清理备份 ${SSH_AUTH_BACKUP} 失败"; rb_warns=$(( rb_warns + 1 )); }; fi
              if [ "$rb_auth_acted" -eq 2 ]; then rm -f "${SSH_AUTH_BACKUP}.absent" || { warn "清理空标记 ${SSH_AUTH_BACKUP}.absent 失败"; rb_warns=$(( rb_warns + 1 )); }; fi
              # Unlink payload before .legacy so a failed unlink never strips .legacy and restores to the wrong drop-in path; orphaned .legacy is cleaned on retry or cmd_ssh_port.
              if [ "$rb_sock_acted" -eq 1 ]; then { rm -f "$SSH_SOCKET_BACKUP" && rm -f "${SSH_SOCKET_BACKUP}.legacy"; } || { warn "清理备份 ${SSH_SOCKET_BACKUP} 或 .legacy 标记失败"; rb_warns=$(( rb_warns + 1 )); }; fi
              if [ "$rb_sock_acted" -eq 2 ]; then rm -f "${SSH_SOCKET_BACKUP}.absent" || { warn "清理空标记 ${SSH_SOCKET_BACKUP}.absent 失败"; rb_warns=$(( rb_warns + 1 )); }; fi
              info "已还原 SSH 配置并重启（监听端口: ${final_ports}）"
              if [ "$f2b_restored_from_backup" -eq 0 ] && { systemctl is-active --quiet fail2ban 2>/dev/null || systemctl is-enabled --quiet fail2ban 2>/dev/null; }; then
                if [ -f "$F2B_OWNED" ] && [ -f "$F2B_CONF" ]; then
                  if sync_fail2ban_sshd_ports "$(printf '%s' "$final_ports" | tr ' ' ',')"; then
                    info "已同步 Fail2ban [sshd] 端口为 $(printf '%s' "$final_ports" | tr ' ' ',')"
                  else
                    warn "同步 Fail2ban [sshd] 端口为 $(printf '%s' "$final_ports" | tr ' ' ',') 失败"
                    rb_warns=$(( rb_warns + 1 ))
                  fi
                elif [ "$f2b_removed_managed" -eq 1 ]; then
                  info "已移除 Foxvps 托管的 ${F2B_CONF}；如 SSH 端口已变化请按需手动核对既有 Fail2ban [sshd] port (${final_ports// /,})"
                else
                  local f2b_state="已启用开机自启"
                  systemctl is-active --quiet fail2ban 2>/dev/null && f2b_state="正在运行"
                  info "检测到 Fail2ban ${f2b_state}且非 Foxvps 托管配置，未自动修改；如 SSH 端口已变化请手动核对 Fail2ban [sshd] port (${final_ports// /,})"
                fi
              fi
            else
              rb_warns=$(( rb_warns + 1 ))
              trap "" INT TERM
              _restore_rb_ssh_cur
              restart_ssh_daemon "$rb_sock_was_active" || warn "恢复原现场后重启 SSH 失败，请立即在控制台检查 ssh/ssh.socket 状态"
              warn "还原 SSH 后未检测到端口监听（预期: ${final_ports}），已恢复原现场并尝试重启原 SSH 服务（保留 SSH 备份）"
            fi
          else
            rb_warns=$(( rb_warns + 1 ))
            trap "" INT TERM
            _restore_rb_ssh_cur
            restart_ssh_daemon "$rb_sock_was_active" || warn "恢复原现场后重启 SSH 失败，请立即在控制台检查 ssh/ssh.socket 状态"
            warn "还原 SSH 后重启失败，已恢复原现场并尝试重启原 SSH 服务（保留 SSH 备份）"
          fi
        fi
        trap "" INT TERM
        unset -f _restore_rb_ssh_cur
        [ "${_rb_ssh_tmp_keep:-0}" -eq 0 ] && rm -rf "$rb_ssh_tmp"
        trap - INT TERM
      fi
    fi
  fi

  sysctl --system >/dev/null 2>&1 || true

  if [ -f "$SNAPSHOT" ]; then
    # shellcheck disable=SC1090
    source "$SNAPSHOT"
    if [ "$ufw_will_disable" -eq 1 ]; then
      if ! command -v ufw >/dev/null 2>&1; then
        rm -f "$UFW_OWNED" || { warn "清理归属标记 ${UFW_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
        warn "未检测到 ufw 命令（可能已被手动卸载），无法执行 ufw disable，已尝试清理过期的托管标记"
      elif ufw --force disable >/dev/null 2>&1; then
        rm -f "$UFW_OWNED" || { warn "清理归属标记 ${UFW_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
        info "已关闭由 Foxvps 开启的 UFW 防火墙"
      else
        warn "关闭 UFW 防火墙失败（保留标记 ${UFW_OWNED}），正在兜底放行当前 SSH 端口"
        rb_warns=$(( rb_warns + 1 ))
        local fb_ports fb_p fb_scope
        fb_ports="$(detect_ssh_ports)"
        for fb_p in $fb_ports; do
          is_valid_port "$fb_p" || continue
          fb_scope="$(_ufw_plan_ssh_port_scope "$fb_p")" || fb_scope="SKIP"
          case "$fb_scope" in
            both|v4|v6) (trap 'rm -rf "${_UFW_ALLOW_STAGE_DIR:-}"' EXIT; trap 'rm -rf "${_UFW_ALLOW_STAGE_DIR:-}"; exit 130' INT; trap 'rm -rf "${_UFW_ALLOW_STAGE_DIR:-}"; exit 143' TERM; ufw_allow_ssh_port "$fb_p" "$fb_scope") || true ;;
          esac
        done
      fi
    elif [ -f "$UFW_OWNED" ]; then
      rm -f "$UFW_OWNED" || { warn "清理归属标记 ${UFW_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
      info "基线快照记录 UFW 原本已启用，保留 UFW 运行并已尝试清理托管标记"
    fi
    local init_tz_done=1
    if [ "$touched_init" -eq 1 ] && [ -n "${TIMEZONE:-}" ]; then
      local cur_tz tz_file_val="" tz_ok=0
      cur_tz="$(detect_timezone)"
      [ -f /etc/timezone ] && tz_file_val="$(tr -d '[:space:]' < /etc/timezone 2>/dev/null || true)"
      if [ "$cur_tz" != "$TIMEZONE" ] || { [ -f /etc/timezone ] && [ "$tz_file_val" != "$TIMEZONE" ]; }; then
        if command -v timedatectl >/dev/null 2>&1 && timedatectl set-timezone -- "$TIMEZONE" 2>/dev/null; then
          tz_ok=1
          _sync_legacy_etc_timezone "$TIMEZONE" || tz_ok=0
        elif _set_timezone_fallback "$TIMEZONE"; then
          tz_ok=1
        fi
        if [ "$tz_ok" -eq 1 ]; then
          info "已恢复时区为 ${TIMEZONE}"
        else
          init_tz_done=0
          warn "恢复时区为 ${TIMEZONE} 失败（保留标记 ${INIT_OWNED} 与快照以便重试）"
          rb_warns=$(( rb_warns + 1 ))
        fi
      fi
    fi
    if [ "$init_tz_done" -eq 1 ]; then
      rm -f "$INIT_OWNED" || { warn "清理归属标记 ${INIT_OWNED} 失败"; rb_warns=$(( rb_warns + 1 )); }
    fi
    local tcp_sets_cc=0 tcp_sets_qdisc=0
    if [ -f "$SYSCTL_TCP" ]; then
      LC_ALL=C awk '/^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=/ {hit=1} END{exit !hit}' "$SYSCTL_TCP" 2>/dev/null && tcp_sets_cc=1
      LC_ALL=C awk '/^[[:space:]]*net\.core\.default_qdisc[[:space:]]*=/ {hit=1} END{exit !hit}' "$SYSCTL_TCP" 2>/dev/null && tcp_sets_qdisc=1
    fi
    local rkey safe_rkey rval
    for rkey in "${SNAPSHOT_SYSCTL_KEYS[@]}"; do
      case "$rkey" in
        net.ipv4.tcp_congestion_control)
          [ "$touched_bbr" -eq 1 ] || continue
          if [ "$tcp_sets_cc" -eq 1 ]; then
            info "手动配置 ${SYSCTL_TCP} 仍设置了 ${rkey}，跳过恢复快照值以保持一致"
            continue
          fi
          ;;
        net.core.default_qdisc)
          [ "$touched_bbr" -eq 1 ] || continue
          if [ "$tcp_sets_qdisc" -eq 1 ]; then
            info "手动配置 ${SYSCTL_TCP} 仍设置了 ${rkey}，跳过恢复快照值与网卡 qdisc 重置以保持一致"
            continue
          fi
          ;;
        vm.swappiness)
          [ "$touched_mem" -eq 1 ] && [ "$keep_swap_sysctl" -eq 0 ] || continue
          ;;
        vm.page-cluster)
          [ "$touched_mem" -eq 1 ] || continue
          ;;
      esac
      safe_rkey="${rkey//./_}"
      safe_rkey="${safe_rkey//-/_}"
      safe_rkey="SYSCTL_${safe_rkey}"
      rval="${!safe_rkey:-}"
      [ -n "$rval" ] && sysctl -qw "${rkey}=${rval}" 2>/dev/null || true
    done
    if [ "$touched_bbr" -eq 1 ] && [ "$tcp_sets_qdisc" -eq 0 ] && [ -n "${DEFAULT_IFACE:-}" ] && [ -n "${ROOT_QDISC:-}" ] && command -v tc >/dev/null 2>&1; then
      if [ "${QDISC_HAS_CUSTOM_SHAPER:-0}" -eq 1 ] || iface_has_custom_shaper "$DEFAULT_IFACE"; then
        warn "检测到网卡 ${DEFAULT_IFACE} 存在自定义流控/限速队列（根或子队列），已跳过即时重置 qdisc 以免破坏现有规则"
      else
        case "$ROOT_QDISC" in
          mq)
            if tc qdisc replace dev "$DEFAULT_IFACE" root mq 2>/dev/null; then
              tc qdisc del dev "$DEFAULT_IFACE" root 2>/dev/null || true
            else
              local rb_ph
              while read -r rb_ph; do
                [ -n "$rb_ph" ] && tc qdisc del dev "$DEFAULT_IFACE" parent "$rb_ph" 2>/dev/null || true
              done < <(LC_ALL=C tc qdisc show dev "$DEFAULT_IFACE" 2>/dev/null | awk '
                $1=="qdisc" && $0 !~ /(^|[[:space:]])root([[:space:]]|$)/ && $2!="ingress" && $2!="clsact" && $0 !~ /parent ffff:/ {
                  for (i=1; i<=NF; i++) if ($i=="parent" && $(i+1) ~ /^[0-9a-fA-F]*:[0-9a-fA-F]+$/) { print $(i+1); break }
                }
              ')
            fi
            ;;
          pfifo_fast|noqueue|unknown)
            tc qdisc del dev "$DEFAULT_IFACE" root 2>/dev/null || true
            ;;
          fq|fq_codel|codel|sfq|pfifo|bfifo|choke|pie|fq_pie)
            tc qdisc replace dev "$DEFAULT_IFACE" root "$ROOT_QDISC" 2>/dev/null || true
            ;;
          *)
            if [ "$(detect_root_qdisc "$DEFAULT_IFACE")" != "$ROOT_QDISC" ]; then
              warn "原网卡队列为自定义/带参队列 (${ROOT_QDISC})，无法通过无参 tc replace 还原，请按需手动恢复或重启生效"
            fi
            ;;
        esac
      fi
    fi
  elif [ -f "$UFW_OWNED" ] || [ -f "$INIT_OWNED" ]; then
    warn "未找到基线快照 ${SNAPSHOT}，无法自动恢复 UFW/时区/原 sysctl 参数（保留托管标记以便恢复快照后重试）"
    rb_warns=$(( rb_warns + 1 ))
  fi

  reapply_managed_sysctls

  cleanup_snapshot_if_idle
  if [ "$rb_warns" -gt 0 ]; then
    warn "回滚已执行，但有 ${rb_warns} 项失败或告警，相关备份/标记已保留，请根据上方提示排查后重试"
    return 1
  fi
  ok "回滚完成"
}

cmd_install() {
  need_root
  local yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1（用法: foxvps install [--yes]）" ;;
    esac
  done
  local src="${BASH_SOURCE[0]:-}" tmp="" bin_dir _install_tmp=""
  bin_dir="$(dirname "$INSTALL_BIN")"
  mkdir -p "$bin_dir" || die "创建目录失败: ${bin_dir}"
  trap 'rm -f "${_install_tmp:-}"' EXIT
  trap 'rm -f "${_install_tmp:-}"; exit 130' INT
  trap 'rm -f "${_install_tmp:-}"; exit 143' TERM
  if _is_local_script_file "$src"; then
    if [ -f "$INSTALL_BIN" ] && [ "$src" -ef "$INSTALL_BIN" ]; then
      trap - EXIT INT TERM
      ok "${INSTALL_BIN} 已是当前脚本，无需重复安装"
      return 0
    fi
    tmp="$(mktemp "${bin_dir}/.foxvps.XXXXXX")" || die "创建临时文件失败"
    _install_tmp="$tmp"
    cp -f "$src" "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$INSTALL_BIN" || { rm -f "$tmp"; _install_tmp=""; die "安装失败"; }
    _install_tmp=""
  else
    command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装: apt update && apt install -y curl"
    warn "当前从流式管道（${src:-stdin}）运行，install 将从对应版本标签下载脚本（${REPO_TAG_URL}）；如需完全离线审查，请先手动 curl -o ~/foxvps.sh && less ~/foxvps.sh && bash ~/foxvps.sh install"
    require_confirm "确认从 ${REPO_TAG_URL} 下载并安装到 ${INSTALL_BIN}？" n "$yes"
    tmp="$(mktemp "${bin_dir}/.foxvps.XXXXXX")" || die "创建临时文件失败"
    _install_tmp="$tmp"
    curl -fsSL "${CURL_HTTPS_OPTS[@]}" --retry 2 --connect-timeout 15 --max-time 60 "$REPO_TAG_URL" -o "$tmp" \
      && [ -s "$tmp" ] && head -n 1 "$tmp" | grep -q '^#!/' && grep -qx "VERSION=\"${VERSION}\"" "$tmp" && bash -n "$tmp" 2>/dev/null \
      || { rm -f "$tmp"; _install_tmp=""; die "下载或校验 ${REPO_TAG_URL} 失败（标签不可达、版本不匹配或语法校验未通过）"; }
    chmod 755 "$tmp" && mv -f "$tmp" "$INSTALL_BIN" || { rm -f "$tmp"; _install_tmp=""; die "写入 ${INSTALL_BIN} 失败"; }
    _install_tmp=""
  fi
  trap - EXIT INT TERM
  ok "已安装到 ${INSTALL_BIN}，后续直接运行 foxvps 即可"
}

cmd_uninstall() {
  need_root
  local yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      *) die "未知参数: $1（用法: foxvps uninstall [--yes]）" ;;
    esac
  done
  if [ "$yes" -eq 0 ]; then
    require_confirm "确认卸载 ${INSTALL_BIN}？" n "$yes"
    if confirm "卸载前是否先执行回滚（还原配置与时区、关闭由 Foxvps 开启的 UFW；默认保留 SSH 和 Swap）？" n; then
      if ! (cmd_rollback --yes); then
        die "回滚未完全成功，已中止卸载并保留 ${INSTALL_BIN}，请排查后重试 foxvps rollback 或 foxvps uninstall"
      fi
    fi
  fi
  rm -f "$INSTALL_BIN" || die "移除 ${INSTALL_BIN} 失败（可能位于只读文件系统或被锁定）"
  ok "已移除 ${INSTALL_BIN}（快照目录 ${STATE_DIR} 已保留，如需清理可手动删除）"
}

# ── 精简子菜单与主菜单（6 项）───────────────────────────────────────────────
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
         if ! read -r -p "额外放行 TCP 端口（如 80,443；回车仅放行 SSH）: " ep; then
           printf '\n'; continue
         fi
         if [ -n "$ep" ]; then (cmd_ufw --ports "$ep" --yes) || true; else (cmd_ufw --yes) || true; fi
         pause_key ;;
      2) (cmd_ssh_port) || true; pause_key ;;
      3) (cmd_fail2ban --port auto) || true; pause_key ;;
      4)
         local pk="" def_user="root" target_u="" pr_check=""
         pr_check="$(sshd_dump_config | awk '$1=="permitrootlogin"{print $2; exit}')"
         if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
           if [ "$pr_check" = "no" ] || [ "$pr_check" = "forced-commands-only" ] || ak_has_cloudinit_stub /root/.ssh/authorized_keys; then
             def_user="$SUDO_USER"
           fi
         fi
         if ! read -r -p "目标 SSH 用户（默认 ${def_user}）: " target_u; then
           printf '\n'; continue
         fi
         target_u="${target_u:-$def_user}"
         if ! read -r -p "粘贴公钥整行内容（回车跳过导入）: " pk; then
           printf '\n'; continue
         fi
         if [ -n "$pk" ]; then
           if confirm "导入后同时关闭密码登录？" n; then (cmd_ssh_key --user "$target_u" --pubkey "$pk" --disable-password) || true
           else (cmd_ssh_key --user "$target_u" --pubkey "$pk") || true; fi
         elif confirm "直接关闭密码登录（需 ${target_u} 已有有效 authorized_keys）？" n; then
           (cmd_ssh_key --user "$target_u" --disable-password) || true
         fi
         pause_key ;;
      0|q|Q) return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

menu_memory() {
  while true; do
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
         if ! read -r -p "SWAP 大小（默认 2G，可选 512M/1G/2G/4G）: " sz; then
           printf '\n'; continue
         fi
         (cmd_swap --size "${sz:-2G}") || true
         pause_key ;;
      4)
         local had_mem=0
         { [ -f "$ZRAM_OWNED" ] || [ -f "$ZRAM_BACKUP" ] || [ -L "$ZRAM_BACKUP" ] || [ -f "$SWAP_OWNED" ]; } && had_mem=1
         { [ -f "$ZRAM_OWNED" ] || [ -f "$ZRAM_BACKUP" ] || [ -L "$ZRAM_BACKUP" ]; } && { (cmd_zram --off) || true; }
         [ -f "$SWAP_OWNED" ] && { (cmd_swap --off) || true; }
         [ "$had_mem" -eq 0 ] && info "未检测到 Foxvps 创建的 ZRAM 或 SWAP"
         pause_key ;;
      0|q|Q) return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

menu_tools() {
  while true; do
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
  done
}

menu_manage() {
  while true; do
    printf '\n--- 详情、换源与回滚 ---\n'
    printf '  1. 查看完整机器画像与托管文件\n'
    printf '  2. 切换 / 还原系统软件源（官方 / 阿里云 / 清华 / 中科大 / 腾讯）\n'
    printf '  3. 限制 / 恢复系统日志（10G 以内小硬盘可选）\n'
    printf '  4. 回滚配置（还原配置/时区并关闭由 Foxvps 开启的 UFW；保留 SSH 和 Swap）\n'
    printf '  5. 卸载 foxvps 命令\n'
    printf '  0. 返回\n'
    local c
    read -r -p "请选择: " c || return 0
    case "$c" in
      1) cmd_status; pause_key ;;
      2)
         local mrc=0
         (FOXVPS_FROM_MENU=1 cmd_mirror) || mrc=$?
         [ "$mrc" -ne 2 ] && pause_key ;;
      3)
         local jc=""
         read -r -p "输入 1 限制为 200M/50M，输入 2 取消限制恢复（回车取消）: " jc || true
         case "$jc" in
           1) (cmd_journal) || true; pause_key ;;
           2) (cmd_journal --off) || true; pause_key ;;
         esac ;;
      4) (cmd_rollback) || true; pause_key ;;
      5)
         local had_bin=0
         [ -f "$INSTALL_BIN" ] && had_bin=1
         (cmd_uninstall) || true
         [ "$had_bin" -eq 1 ] && [ ! -f "$INSTALL_BIN" ] && exit 0
         pause_key ;;
      0|q|Q) return 0 ;;
      *) warn "无效选项: ${c}" ;;
    esac
  done
}

menu_loop() {
  need_root
  self_install_quiet
  while true; do
    print_compact_header
    printf '  1. 一键初始化        自动检测并完成基础/安全/内存/BBR（推荐）\n'
    printf '  2. 安全与 SSH        UFW / 改 SSH 端口 / Fail2ban / 密钥\n'
    printf '  3. 内存优化          自动推荐 ZRAM 或 SWAP / 关闭清理\n'
    printf '  4. 安装 Docker       自动识别国内或海外源\n'
    printf '  5. 网络与性能测试    Bench.sh / NextTrace / NodeQuality\n'
    printf '%s-----------------------------------------------%s\n' "$_c_bold" "$_c_reset"
    printf '  6. 详情、换源与回滚    状态 / 换系统源 / 日志 / 回滚 / 卸载\n'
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
      4) (cmd_docker --region auto) || true; pause_key ;;
      5) menu_tools ;;
      6) menu_manage ;;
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
  foxvps                                交互式菜单（本地运行首次以 root 自动安装全局命令）
  foxvps menu                           显式打开交互式菜单
  foxvps auto [--skip-upgrade] [--yes]  自动检测并一键初始化（只确认一次）
  foxvps detect                         只读机器画像
  foxvps status                         只读状态与托管文件清单
  foxvps init [--profile minimal|tools] [--tz Asia/Shanghai] [--skip-upgrade]
  foxvps journal [--max 200M] [--file 50M] | --off
  foxvps ufw [--ports 80,443] [--yes]
  foxvps ssh-port <PORT> [--yes]
  foxvps ssh-key [--user root] [--pubkey "<KEY>"] [--disable-password] [--yes]
  foxvps fail2ban [--port auto|ssh|<PORT[,PORT...]>] [--maxretry 3] [--findtime 10m] [--bantime 24h]
  foxvps zram [--size auto|<MB>] [--algo zstd] | --off
  foxvps swap [--size 2G] [--swappiness 10] | --off
  foxvps bbr
  foxvps mirror [official|aliyun|tuna|ustc|tencent|restore|status] [--http] [--yes]
  foxvps docker [--region auto|global|cn|aliyun] [--registry <HOST[:PORT]>] [--reinstall] [--yes]  (--registry 仅 cn 生效，默认 registry.hub.docker.com)
  foxvps tools <bench|nexttrace|nodequality> [--yes]
  foxvps rollback [--purge-swap] [--include-ssh] [--yes]  按快照回滚（含时区与由 Foxvps 开启的 UFW；默认保留 SSH 和 Swap）
  foxvps install [--yes] / uninstall [--yes]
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

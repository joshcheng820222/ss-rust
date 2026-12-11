#!/usr/bin/env bash
# ss-rust.sh - 多协议代理一键管理脚本 (Shadowsocks/SS2022, SOCKS5, Snell v6/v5, AnyTLS, WireGuard)
# 基于 musl / 静态编译二进制，兼容各类 Debian / Ubuntu 发行版，无需高版本 glibc。
set -euo pipefail

SH_VER="2.1.1"
SELF_URL="https://raw.githubusercontent.com/joshcheng820222/ss-rust/master/ss-rust.sh"

# ---------- 可通过环境变量覆盖，便于沙箱化自动化测试 ----------
CFGDIR="${SS_RUST_CFGDIR:-/etc/ss-rust}"
BINDIR="${SS_RUST_BINDIR:-/usr/local/bin}"
UNITDIR="${SS_RUST_UNITDIR:-/etc/systemd/system}"
SKIP_SYSTEMD="${SS_RUST_SKIP_SYSTEMD:-0}"
SKIP_FIREWALL="${SS_RUST_SKIP_FIREWALL:-0}"
PUBLIC_IPV4_OVERRIDE="${SS_RUST_PUBLIC_IPV4:-}"
PUBLIC_IPV6_OVERRIDE="${SS_RUST_PUBLIC_IPV6:-}"
WG_BACKEND_PREF="${SS_RUST_WG_BACKEND:-auto}"
WG_SYSCONFDIR="${SS_RUST_WG_SYSCONFDIR:-/etc/wireguard}"

# ---------- 各协议独立配置、二进制与 systemd 单元 ----------
SS_BIN_SVC="${BINDIR}/ssservice"
SS_BIN_LEGACY="${BINDIR}/ss-rust"
SS_BIN_SERVER="${BINDIR}/ssserver"
SS_BIN_LOCAL="${BINDIR}/sslocal"
SS_CFG="${CFGDIR}/config.json"
SS_UNIT_NAME="ss-rust.service"
SS_UNIT="${UNITDIR}/${SS_UNIT_NAME}"

SOCKS_CFG="${CFGDIR}/socks.json"
SOCKS_AUTH="${CFGDIR}/socks-auth.json"
SOCKS_UNIT_NAME="ss-rust-socks.service"
SOCKS_UNIT="${UNITDIR}/${SOCKS_UNIT_NAME}"

SNELL_BIN="${BINDIR}/snell-server"
SNELL_CFG="${CFGDIR}/snell.conf"
SNELL_META="${CFGDIR}/snell.meta"
SNELL_UNIT_NAME="ss-rust-snell.service"
SNELL_UNIT="${UNITDIR}/${SNELL_UNIT_NAME}"
SNELL_V6_VER="v6.0.0"
SNELL_V5_VER="v5.0.1"

ANYTLS_BIN="${BINDIR}/ss-rust-anytls"
ANYTLS_CFG="${CFGDIR}/anytls.json"
ANYTLS_CRT="${CFGDIR}/anytls.crt"
ANYTLS_KEY="${CFGDIR}/anytls.key"
ANYTLS_META="${CFGDIR}/anytls.meta"
ANYTLS_UNIT_NAME="ss-rust-anytls.service"
ANYTLS_UNIT="${UNITDIR}/${ANYTLS_UNIT_NAME}"

WG_DIR="${CFGDIR}/wg"
WG_PEERS_DIR="${WG_DIR}/peers"
WG_CLIENTS_DIR="${WG_DIR}/clients"
WG_SERVER_META="${WG_DIR}/server.meta"
WG_SINGBOX_CFG="${WG_DIR}/wg-singbox.json"
WG_IFACE="wg-ssrust"
WG_KERNEL_CFG="${WG_SYSCONFDIR}/${WG_IFACE}.conf"
WG_KERNEL_UNIT_NAME="wg-quick@${WG_IFACE}.service"
WG_USERSPACE_UNIT_NAME="ss-rust-wg.service"
WG_USERSPACE_UNIT="${UNITDIR}/${WG_USERSPACE_UNIT_NAME}"
WG_SYSCTL_FILE="/etc/sysctl.d/99-ss-rust-wg.conf"
WG_SUBNET_V4="10.66.66"
WG_SUBNET_V6="fd42:66:66::"
WG_DEFAULT_PORT="51820"
WG_DEFAULT_MTU="1280"

METHODS=(
  aes-128-gcm
  aes-256-gcm
  chacha20-ietf-poly1305
  2022-blake3-aes-128-gcm
  2022-blake3-aes-256-gcm
  2022-blake3-chacha20-poly1305
)

GREEN=''; YELLOW=''; RED=''; CYAN=''; RESET=''
if [[ -t 1 ]]; then
  GREEN=$'\033[32m'
  YELLOW=$'\033[33m'
  RED=$'\033[31m'
  CYAN=$'\033[36m'
  RESET=$'\033[0m'
fi

gn() { printf '%s%s%s' "$GREEN" "$1" "$RESET"; }
yn() { printf '%s%s%s' "$YELLOW" "$1" "$RESET"; }
rn() { printf '%s%s%s' "$RED" "$1" "$RESET"; }
cn() { printf '%s%s%s' "$CYAN" "$1" "$RESET"; }
hr() { echo "========================================"; }
die() { printf '%b\n' "${RED}Error: $1${RESET}" >&2; exit 1; }
info() { printf '%b\n' "${GREEN}$1${RESET}"; }
note() { printf '%b\n' "${YELLOW}$1${RESET}"; }

# ---------- 基础工具函数 ----------
ensure_cfgdir() {
  install -d -m 0700 "$CFGDIR"
  chmod 0700 "$CFGDIR"
}

ensure_bindir() {
  install -d -m 0755 "$BINDIR"
}

write_secret_file() {
  local target=$1
  ensure_cfgdir
  (
    umask 077
    cat > "$target"
  )
  chmod 0600 "$target"
}

ensure_wg_dirs() {
  ensure_cfgdir
  install -d -m 0700 "$WG_DIR" "$WG_PEERS_DIR" "$WG_CLIENTS_DIR"
  chmod 0700 "$WG_DIR" "$WG_PEERS_DIR" "$WG_CLIENTS_DIR"
}

write_wg_kernel_file() {
  local target=$1
  install -d -m 0700 "$WG_SYSCONFDIR"
  chmod 0700 "$WG_SYSCONFDIR"
  (
    umask 077
    cat > "$target"
  )
  chmod 0600 "$target"
}

meta_get() {
  local file=$1 key=$2
  [[ -f $file ]] || return 0
  awk -F'=' -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); sub(/\r$/, ""); print; exit }' "$file"
}

has_ipv6() {
  [[ -r /proc/net/if_inet6 ]] && grep -q . /proc/net/if_inet6 2>/dev/null
}

listen_addr_dual() {
  if has_ipv6; then
    printf '::'
  else
    printf '0.0.0.0'
  fi
}

get_ip4() {
  if [[ -n $PUBLIC_IPV4_OVERRIDE ]]; then
    printf '%s' "$PUBLIC_IPV4_OVERRIDE"
    return 0
  fi
  local ip
  ip=$(curl -fsS4 --max-time 5 https://ip.sb 2>/dev/null || curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || true)
  ip=$(printf '%s' "$ip" | tr -d ' \r\n')
  if [[ -n $ip && $ip != *:* ]]; then
    printf '%s' "$ip"
  else
    printf 'IPv4_Error'
  fi
}

get_ip6() {
  if [[ -n $PUBLIC_IPV6_OVERRIDE ]]; then
    printf '%s' "$PUBLIC_IPV6_OVERRIDE"
    return 0
  fi
  if ! has_ipv6; then
    printf 'IPv6_Error'
    return 0
  fi
  local ip
  ip=$(curl -fsS6 --max-time 5 https://api64.ip.sb 2>/dev/null || curl -fsS6 --max-time 5 https://ifconfig.me 2>/dev/null || true)
  ip=$(printf '%s' "$ip" | tr -d ' \r\n')
  if [[ -n $ip && $ip == *:* ]]; then
    printf '%s' "$ip"
  else
    printf 'IPv6_Error'
  fi
}

node_tag() {
  local raw
  raw=$(uname -n 2>/dev/null || hostname 2>/dev/null || printf 'server')
  raw=$(printf '%s' "$raw" | tr -cd 'A-Za-z0-9._-')
  [[ -n $raw ]] || raw="server"
  printf '%s' "$raw"
}

uri_host() {
  local h=$1
  if [[ $h == *:* ]]; then
    printf '[%s]' "$h"
  else
    printf '%s' "$h"
  fi
}

urlencode() {
  local s=$1 out='' c i
  local LC_ALL=C
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    if [[ $c =~ [a-zA-Z0-9._~-] ]]; then
      out+=$c
    else
      printf -v c '%%%02X' "'${c}"
      out+=$c
    fi
  done
  printf '%s' "$out"
}

b64url_nopad() {
  printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\t'/\\t}
  s=${s//$'\r'/\\r}
  s=${s//$'\n'/\\n}
  printf '%s' "$s"
}

random_chars() {
  local n=$1 chars=$2 out='' clen=${#2} b
  local bytes
  bytes=$(od -An -tu1 -N"$n" /dev/urandom)
  for b in $bytes; do
    out+="${chars:b%clen:1}"
  done
  printf '%s' "$out"
}

valid_port() {
  local p=${1:-}
  [[ $p =~ ^[1-9][0-9]*$ ]] && (( p >= 1 && p <= 65535 ))
}

valid_sni() {
  local s=${1:-}
  [[ -n $s && ${#s} -le 253 && $s =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

valid_wg_peer_name() {
  local n=${1:-}
  [[ $n =~ ^[A-Za-z0-9_-]{1,32}$ ]]
}

valid_wg_mtu() {
  local m=${1:-}
  [[ $m =~ ^[0-9]+$ ]] && (( m >= 1280 && m <= 1500 ))
}

validate_safe_credential() {
  local val=$1 label=${2:-凭据} trimmed
  trimmed=$(printf '%s' "$val" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  if [[ -z $trimmed ]]; then
    echo "${label} 不能为空或仅包含空白字符." >&2
    return 1
  fi
  if [[ $val != "$trimmed" ]]; then
    echo "${label} 首尾不能包含空白字符." >&2
    return 1
  fi
  if [[ $val == *\"* || $val == *\\* ]]; then
    echo "${label} 不能包含双引号 (\") 或反斜杠 (\\)." >&2
    return 1
  fi
  if [[ $val =~ [[:cntrl:]] ]]; then
    echo "${label} 不能包含控制字符." >&2
    return 1
  fi
  return 0
}

valid_method() {
  local m=$1 x
  for x in "${METHODS[@]}"; do
    [[ $m == "$x" ]] && return 0
  done
  return 1
}

method_by_num() {
  local n=$1
  [[ $n =~ ^[1-6]$ ]] && printf '%s' "${METHODS[$((n - 1))]}"
}

ss2022_key_bytes() {
  case "$1" in
    2022-blake3-aes-128-gcm) printf '16' ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) printf '32' ;;
    *) printf '0' ;;
  esac
}

ss_password_ok() {
  local m=$1 p=$2 req decoded_len
  if [[ $m != 2022-* ]]; then
    validate_safe_credential "$p" "Shadowsocks 密码"
    return $?
  fi
  req=$(ss2022_key_bytes "$m")
  (( req > 0 )) || return 1
  [[ $p =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
  (( ${#p} > 0 && ${#p} % 4 == 0 )) || return 1
  printf '%s' "$p" | base64 -d >/dev/null 2>&1 || return 1
  decoded_len=$(printf '%s' "$p" | base64 -d 2>/dev/null | wc -c | tr -d ' ')
  [[ $decoded_len == "$req" ]]
}

gen_ss_password() {
  local m=$1 bytes key
  if [[ $m == 2022-* ]]; then
    if [[ -x $SS_BIN_SVC ]]; then
      key=$("$SS_BIN_SVC" genkey -m "$m" 2>/dev/null | tr -d '\r\n' || true)
      if [[ -n $key ]] && ss_password_ok "$m" "$key"; then
        printf '%s' "$key"
        return 0
      fi
    fi
    bytes=$(ss2022_key_bytes "$m")
    head -c "$bytes" /dev/urandom | base64 -w0
  else
    random_chars 16 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
  fi
}

gen_socks_username() {
  random_chars 10 'abcdefghijklmnopqrstuvwxyz0123456789'
}

gen_socks_password() {
  random_chars 16 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
}

gen_snell_psk() {
  random_chars 32 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
}

gen_anytls_password() {
  random_chars 20 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'
}

# ---------- 架构与包依赖 ----------
arch_ss_target() {
  case "$(uname -m)" in
    x86_64) printf 'x86_64-unknown-linux-musl' ;;
    aarch64) printf 'aarch64-unknown-linux-musl' ;;
    *) die "不支持的架构: $(uname -m) (支持 x86_64, aarch64)." ;;
  esac
}

arch_snell() {
  case "$(uname -m)" in
    x86_64) printf 'amd64' ;;
    aarch64) printf 'aarch64' ;;
    *) die "不支持的架构: $(uname -m) (支持 x86_64, aarch64)." ;;
  esac
}

arch_singbox() {
  case "$(uname -m)" in
    x86_64) printf 'amd64' ;;
    aarch64) printf 'arm64' ;;
    *) die "不支持的架构: $(uname -m) (支持 x86_64, aarch64)." ;;
  esac
}

ensure_pkg() {
  local pkg=$1
  if command -v apt-get >/dev/null 2>&1 && [[ $EUID -eq 0 ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" >/dev/null 2>&1 || return 1
    return 0
  fi
  return 1
}

ensure_openssl() {
  if command -v openssl >/dev/null 2>&1; then
    return 0
  fi
  note "未检测到 openssl，尝试自动安装..."
  ensure_pkg openssl || die "未安装 openssl 且自动安装失败，请先手动安装 openssl."
  command -v openssl >/dev/null 2>&1 || die "openssl 不可用."
}

ensure_unzip_tool() {
  if command -v unzip >/dev/null 2>&1; then
    return 0
  fi
  if command -v apt-get >/dev/null 2>&1 && [[ $EUID -eq 0 ]]; then
    note "未检测到 unzip，尝试自动安装..."
    ensure_pkg unzip || true
  fi
  if command -v unzip >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then
    return 0
  fi
  die "缺少 unzip (且未找到 python3 zipfile 备选)，请先安装 unzip."
}

ensure_libstdcpp_for_snell6() {
  if ldconfig -p 2>/dev/null | grep 'libstdc++\.so\.6' >/dev/null || dpkg -s libstdc++6 >/dev/null 2>&1; then
    return 0
  fi
  note "Snell v6 需要 libstdc++6，尝试自动安装..."
  ensure_pkg libstdc++6 || die "缺少 libstdc++6 且自动安装失败，请先执行 apt-get install -y libstdc++6."
  ldconfig -p 2>/dev/null | grep 'libstdc++\.so\.6' >/dev/null || dpkg -s libstdc++6 >/dev/null 2>&1 || die "libstdc++6 安装校验失败."
}

# ---------- 端口解析与冲突检测 ----------
json_read_str() {
  local file=$1 jq_expr=$2 sed_key=$3
  [[ -f $file ]] || return 0
  if command -v jq >/dev/null 2>&1; then
    jq -r "$jq_expr" "$file" 2>/dev/null || true
  else
    tr -d '\r\n' < "$file" | sed -nE "s/.*\"${sed_key}\"[[:space:]]*:[[:space:]]*\"([^\"]*)\".*/\1/p" | head -n1
  fi
}

json_read_bare() {
  local file=$1 jq_expr=$2 sed_key=$3
  [[ -f $file ]] || return 0
  if command -v jq >/dev/null 2>&1; then
    jq -r "$jq_expr" "$file" 2>/dev/null || true
  else
    tr -d '\r\n' < "$file" | sed -nE "s/.*\"${sed_key}\"[[:space:]]*:[[:space:]]*([0-9]+|true|false).*/\1/p" | head -n1
  fi
}

config_port_for() {
  local proto=$1
  case "$proto" in
    ss)
      [[ -f $SS_CFG ]] || return 0
      json_read_bare "$SS_CFG" '.server_port // empty' 'server_port'
      ;;
    socks)
      [[ -f $SOCKS_CFG ]] || return 0
      json_read_bare "$SOCKS_CFG" '.locals[0].local_port // empty' 'local_port'
      ;;
    snell)
      [[ -f $SNELL_CFG ]] || return 0
      sed -nE 's/^[[:space:]]*listen[[:space:]]*=[[:space:]]*([^,#]+).*/\1/p' "$SNELL_CFG" \
        | head -n1 | tr -d ' \r' | sed -nE 's/.*:([0-9]+)$/\1/p'
      ;;
    anytls)
      [[ -f $ANYTLS_CFG ]] || return 0
      json_read_bare "$ANYTLS_CFG" '.inbounds[0].listen_port // empty' 'listen_port'
      ;;
    wg)
      [[ -f $WG_SERVER_META ]] || return 0
      meta_get "$WG_SERVER_META" WG_PORT
      ;;
  esac
}

default_port_for() {
  case "$1" in
    ss) printf '2525' ;;
    socks) printf '10808' ;;
    snell) printf '6160' ;;
    anytls) printf '8443' ;;
    wg) printf '%s' "$WG_DEFAULT_PORT" ;;
  esac
}

proto_display_name() {
  case "$1" in
    ss) printf 'Shadowsocks / SS2022' ;;
    socks) printf 'SOCKS5' ;;
    snell) printf 'Snell' ;;
    anytls) printf 'AnyTLS' ;;
    wg) printf 'WireGuard' ;;
  esac
}

port_in_use_by_system() {
  local port=$1 addr addrs=''
  if command -v ss >/dev/null 2>&1; then
    addrs=$(ss -H -tuln 2>/dev/null | awk '{print $5}' || true)
  elif command -v netstat >/dev/null 2>&1; then
    addrs=$(netstat -tuln 2>/dev/null | awk 'NR>2 {print $4}' || true)
  fi
  for addr in $addrs; do
    if [[ ${addr##*:} == "$port" ]]; then
      return 0
    fi
  done
  return 1
}

port_in_use_udp() {
  local port=$1 addr addrs=''
  if command -v ss >/dev/null 2>&1; then
    addrs=$(ss -H -uln 2>/dev/null | awk '{print $4}' || true)
  elif command -v netstat >/dev/null 2>&1; then
    addrs=$(netstat -uln 2>/dev/null | awk 'NR>2 {print $4}' || true)
  fi
  for addr in $addrs; do
    if [[ ${addr##*:} == "$port" ]]; then
      return 0
    fi
  done
  return 1
}

wg_port_listening() {
  local port=$1
  if port_in_use_udp "$port"; then
    return 0
  fi
  if [[ $(wg_installed_backend) == "kernel" ]] && command -v wg >/dev/null 2>&1; then
    local wg_lp
    wg_lp=$(wg show "$WG_IFACE" listen-port 2>/dev/null | tr -d ' \r\n' || true)
    if [[ -n $wg_lp && $wg_lp == "$port" ]]; then
      return 0
    fi
  fi
  return 1
}

port_conflict_reason() {
  local port=$1 self_proto=${2:-} p p_port own_port=""
  if ! valid_port "$port"; then
    echo "端口必须是 1-65535 的整数."
    return 1
  fi
  for p in ss socks snell anytls wg; do
    p_port=$(config_port_for "$p" || true)
    [[ -n $p_port ]] || continue
    if [[ $p == "$self_proto" ]]; then
      own_port=$p_port
    elif [[ $p_port == "$port" ]]; then
      echo "端口 ${port} 已被本脚本管理的 $(proto_display_name "$p") 占用."
      return 1
    fi
  done
  if port_in_use_by_system "$port"; then
    if [[ -n $self_proto && -n $own_port && $own_port == "$port" ]]; then
      return 0
    fi
    echo "端口 ${port} 已被系统其他进程占用 (TCP/UDP 监听中)."
    return 1
  fi
  return 0
}

assert_port_available() {
  local port=$1 self_proto=${2:-} msg
  if ! msg=$(port_conflict_reason "$port" "$self_proto"); then
    die "$msg"
  fi
}

random_free_port() {
  local self_proto=${1:-} try cand
  for ((try = 0; try < 100; try++)); do
    cand=$((20000 + ($(od -An -tu2 -N2 /dev/urandom | tr -d ' \n') % 12000)))
    if port_conflict_reason "$cand" "$self_proto" >/dev/null 2>&1; then
      printf '%s' "$cand"
      return 0
    fi
  done
  die "未能分配空闲随机端口."
}

choose_cli_port() {
  local proto=$1 given=${2:-} def existing
  if [[ -n $given ]]; then
    assert_port_available "$given" "$proto"
    printf '%s' "$given"
    return 0
  fi
  existing=$(config_port_for "$proto" || true)
  if [[ -n $existing ]] && port_conflict_reason "$existing" "$proto" >/dev/null 2>&1; then
    printf '%s' "$existing"
    return 0
  fi
  def=$(default_port_for "$proto")
  if port_conflict_reason "$def" "$proto" >/dev/null 2>&1; then
    printf '%s' "$def"
    return 0
  fi
  random_free_port "$proto"
}

# ---------- 协议状态与服务管理 ----------
wg_installed_backend() {
  meta_get "$WG_SERVER_META" WG_BACKEND
}

wg_uses_anytls_binary() {
  [[ -f $WG_SERVER_META ]] \
    && [[ $(meta_get "$WG_SERVER_META" WG_BACKEND) == "userspace" ]] \
    && [[ -f $WG_SINGBOX_CFG ]]
}

unit_name_for() {
  case "$1" in
    ss) printf '%s' "$SS_UNIT_NAME" ;;
    socks) printf '%s' "$SOCKS_UNIT_NAME" ;;
    snell) printf '%s' "$SNELL_UNIT_NAME" ;;
    anytls) printf '%s' "$ANYTLS_UNIT_NAME" ;;
    wg)
      if [[ $(wg_installed_backend) == "kernel" ]]; then
        printf '%s' "$WG_KERNEL_UNIT_NAME"
      else
        printf '%s' "$WG_USERSPACE_UNIT_NAME"
      fi
      ;;
  esac
}

unit_path_for() {
  printf '%s/%s' "$UNITDIR" "$(unit_name_for "$1")"
}

proto_installed() {
  case "$1" in
    ss) [[ -x $SS_BIN_SVC && -x $SS_BIN_SERVER && -f $SS_CFG ]] ;;
    socks) [[ -x $SS_BIN_SVC && -x $SS_BIN_LOCAL && -f $SOCKS_CFG && -f $SOCKS_AUTH ]] ;;
    snell) [[ -x $SNELL_BIN && -f $SNELL_CFG ]] ;;
    anytls) [[ -x $ANYTLS_BIN && -f $ANYTLS_CFG ]] ;;
    wg)
      [[ -f $WG_SERVER_META ]] || return 1
      case "$(wg_installed_backend)" in
        kernel) [[ -f $WG_KERNEL_CFG ]] ;;
        userspace) [[ -x $ANYTLS_BIN && -f $WG_SINGBOX_CFG ]] ;;
        *) return 1 ;;
      esac
      ;;
  esac
}

proto_running() {
  [[ $SKIP_SYSTEMD == "1" ]] && return 1
  local unit
  unit=$(unit_name_for "$1")
  [[ $(systemctl is-active "$unit" 2>/dev/null || true) == "active" ]]
}

status_badge() {
  local proto=$1
  if ! proto_installed "$proto"; then
    rn "未安装"
  elif proto_running "$proto"; then
    printf '%s 且 %s' "$(gn "已安装")" "$(gn "运行中")"
  elif [[ $SKIP_SYSTEMD == "1" ]]; then
    printf '%s (%s)' "$(gn "已安装")" "$(yn "跳过systemd")"
  else
    printf '%s 但 %s' "$(gn "已安装")" "$(yn "未运行")"
  fi
}

write_systemd_unit() {
  local unit_file=$1 desc=$2 exec_cmd=$3
  install -d -m 0755 "$UNITDIR"
  cat > "$unit_file" <<EOF
[Unit]
Description=${desc}
After=network-online.target
Wants=network-online.target

[Service]
LimitNOFILE=51200
Type=simple
User=root
Restart=on-failure
RestartSec=5s
ExecStart=${exec_cmd}

[Install]
WantedBy=multi-user.target
EOF
}

firewall_open() {
  local p=$1 mode=${2:-tcp_udp}
  if [[ $SKIP_FIREWALL == "1" ]]; then
    return 0
  fi
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then
    [[ $mode == tcp || $mode == tcp_udp ]] && ufw allow "$p/tcp" >/dev/null 2>&1 || true
    [[ $mode == udp || $mode == tcp_udp ]] && ufw allow "$p/udp" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    [[ $mode == tcp || $mode == tcp_udp ]] && firewall-cmd --permanent --add-port="$p/tcp" >/dev/null 2>&1 || true
    [[ $mode == udp || $mode == tcp_udp ]] && firewall-cmd --permanent --add-port="$p/udp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  else
    local label="TCP+UDP"
    case "$mode" in
      tcp) label="TCP" ;;
      udp) label="UDP" ;;
      tcp_udp) label="TCP+UDP" ;;
    esac
    note "未检测到 ufw/firewalld，如开启了云防火墙请手动放行 ${p} (${label})!"
  fi
}

enable_systfo() {
  if [[ $SKIP_SYSTEMD == "1" ]]; then
    return 0
  fi
  command -v sysctl >/dev/null 2>&1 && sysctl -q -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1 || true
}

systemd_apply_and_verify() {
  local proto=$1 port=$2 unit i listen_ok
  if [[ $SKIP_SYSTEMD == "1" ]]; then
    return 0
  fi
  unit=$(unit_name_for "$proto")
  systemctl daemon-reload
  systemctl enable "$unit" >/dev/null 2>&1 || true
  systemctl restart "$unit"
  for ((i = 0; i < 10; i++)); do
    listen_ok=0
    if [[ $proto == "wg" ]]; then
      wg_port_listening "$port" && listen_ok=1
    else
      port_in_use_by_system "$port" && listen_ok=1
    fi
    if proto_running "$proto" && (( listen_ok == 1 )); then
      return 0
    fi
    sleep 0.5
  done
  journalctl -u "$unit" -n 25 --no-pager >&2 || true
  die "$(proto_display_name "$proto") 启动或端口 ${port} 监听校验失败，请查看上方日志."
}

# ---------- 二进制下载与更新 ----------
extract_github_tag() {
  if command -v jq >/dev/null 2>&1; then
    jq -r '.tag_name // empty' 2>/dev/null || true
  else
    awk -F'"' '/"tag_name"[[:space:]]*:/ { if (!seen) { print $4; seen=1 } }'
  fi
}

latest_ss_version() {
  local json tag
  if json=$(curl -fsS --max-time 15 https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest 2>/dev/null) \
    && tag=$(printf '%s\n' "$json" | extract_github_tag) \
    && [[ -n $tag ]]; then
    printf '%s' "$tag"
  else
    printf 'v1.25.0'
  fi
}

ensure_ss_links() {
  if [[ -f $SS_BIN_LEGACY && ! -L $SS_BIN_LEGACY && ! -e "${SS_BIN_LEGACY}.glibc-bak" ]]; then
    mv "$SS_BIN_LEGACY" "${SS_BIN_LEGACY}.glibc-bak"
  fi
  ln -sfn "$SS_BIN_SVC" "$SS_BIN_LEGACY"
  ln -sfn "$SS_BIN_SVC" "$SS_BIN_SERVER"
  ln -sfn "$SS_BIN_SVC" "$SS_BIN_LOCAL"
}

download_ss_binary() {
  local ver target tmp archive sha
  target=$(arch_ss_target)
  ver=$(latest_ss_version)
  tmp=$(mktemp -d)
  archive="shadowsocks-${ver}.${target}.tar.xz"
  sha="${archive}.sha256"
  info "下载 shadowsocks-rust ${ver} (${target})..."
  curl -fL --retry 3 -o "$tmp/$archive" "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${ver}/${archive}" \
    || { rm -rf "$tmp"; die 'shadowsocks-rust 下载失败.'; }
  curl -fL --retry 3 -o "$tmp/$sha" "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${ver}/${sha}" \
    || { rm -rf "$tmp"; die 'shadowsocks-rust SHA256 校验文件下载失败.'; }
  (cd "$tmp" && sha256sum -c "$sha" >/dev/null) \
    || { rm -rf "$tmp"; die 'shadowsocks-rust SHA256 校验失败.'; }
  mkdir -p "$tmp/extract"
  tar -xJf "$tmp/$archive" -C "$tmp/extract" ssservice \
    || { rm -rf "$tmp"; die 'shadowsocks-rust 解压失败.'; }
  [[ -f $tmp/extract/ssservice ]] || { rm -rf "$tmp"; die '压缩包内未找到 ssservice.'; }
  ensure_bindir
  install -m 0755 "$tmp/extract/ssservice" "${SS_BIN_SVC}.new"
  mv -f "${SS_BIN_SVC}.new" "$SS_BIN_SVC"
  ensure_ss_links
  rm -rf "$tmp"
}

ensure_ss_binary() {
  local force=${1:-0}
  if [[ $force != "1" && -x $SS_BIN_SVC ]]; then
    ensure_ss_links
    return 0
  fi
  download_ss_binary
}

download_snell_binary() {
  local ver_major=$1 ver_full arch url tmp zipfile
  case "$ver_major" in
    6) ver_full=$SNELL_V6_VER ;;
    5) ver_full=$SNELL_V5_VER ;;
    *) die "不支持的 Snell 版本: ${ver_major} (仅支持 6 或 5)." ;;
  esac
  arch=$(arch_snell)
  ensure_unzip_tool
  if [[ $ver_major == "6" ]]; then
    ensure_libstdcpp_for_snell6
  fi
  tmp=$(mktemp -d)
  zipfile="snell-server-${ver_full}-linux-${arch}.zip"
  url="https://dl.nssurge.com/snell/${zipfile}"
  info "下载 Snell Server ${ver_full} (${arch})..."
  curl -fL --retry 3 -o "$tmp/$zipfile" "$url" || { rm -rf "$tmp"; die "Snell ${ver_full} 下载失败."; }
  mkdir -p "$tmp/extract"
  if command -v unzip >/dev/null 2>&1; then
    unzip -oq "$tmp/$zipfile" -d "$tmp/extract" || { rm -rf "$tmp"; die 'Snell 解压失败.'; }
  else
    python3 -m zipfile -e "$tmp/$zipfile" "$tmp/extract" || { rm -rf "$tmp"; die 'Snell 解压失败.'; }
  fi
  [[ -f $tmp/extract/snell-server ]] || { rm -rf "$tmp"; die '压缩包内未找到 snell-server.'; }
  ensure_bindir
  install -m 0755 "$tmp/extract/snell-server" "${SNELL_BIN}.new"
  mv -f "${SNELL_BIN}.new" "$SNELL_BIN"
  rm -rf "$tmp"
}

latest_singbox_release() {
  local json tag digest archive=$1
  if json=$(curl -fsS --max-time 15 https://api.github.com/repos/SagerNet/sing-box/releases/latest 2>/dev/null) \
    && tag=$(printf '%s\n' "$json" | extract_github_tag) \
    && [[ -n $tag ]]; then
    local ver_no_v=${tag#v}
    local expected_name=${archive//__VER__/$ver_no_v}
    digest=""
    if command -v jq >/dev/null 2>&1; then
      digest=$(printf '%s' "$json" | jq -r --arg n "$expected_name" '.assets[] | select(.name == $n) | .digest // empty' 2>/dev/null || true)
      digest=${digest#sha256:}
    fi
    printf '%s|%s\n' "$tag" "$digest"
  else
    printf 'v1.14.8|\n'
  fi
}

download_anytls_binary() {
  local go_arch rel ver ver_no_v digest tmp archive extracted
  go_arch=$(arch_singbox)
  rel=$(latest_singbox_release "sing-box-__VER__-linux-${go_arch}.tar.gz")
  ver=${rel%%|*}
  digest=${rel#*|}
  ver_no_v=${ver#v}
  archive="sing-box-${ver_no_v}-linux-${go_arch}.tar.gz"
  tmp=$(mktemp -d)
  info "下载 AnyTLS 内核 sing-box ${ver} (linux-${go_arch})..."
  curl -fL --retry 3 -o "$tmp/$archive" "https://github.com/SagerNet/sing-box/releases/download/${ver}/${archive}" \
    || { rm -rf "$tmp"; die 'sing-box 下载失败.'; }
  if [[ -n $digest && $digest =~ ^[0-9a-fA-F]{64}$ ]]; then
    printf '%s  %s\n' "$digest" "$tmp/$archive" | sha256sum -c - >/dev/null \
      || { rm -rf "$tmp"; die 'sing-box SHA256 校验失败.'; }
  fi
  mkdir -p "$tmp/extract"
  tar -xzf "$tmp/$archive" -C "$tmp/extract" "sing-box-${ver_no_v}-linux-${go_arch}/sing-box" \
    || tar -xzf "$tmp/$archive" -C "$tmp/extract" \
    || { rm -rf "$tmp"; die 'sing-box 解压失败.'; }
  extracted=$(find "$tmp/extract" -type f -name sing-box | head -n1 || true)
  [[ -n $extracted && -f $extracted ]] || { rm -rf "$tmp"; die '压缩包内未找到 sing-box.'; }
  ensure_bindir
  install -m 0755 "$extracted" "${ANYTLS_BIN}.new"
  mv -f "${ANYTLS_BIN}.new" "$ANYTLS_BIN"
  rm -rf "$tmp"
}

ensure_anytls_binary() {
  local force=${1:-0}
  if [[ $force != "1" && -x $ANYTLS_BIN ]]; then
    return 0
  fi
  download_anytls_binary
}

# ==========================================================
# 协议 1: Shadowsocks / SS2022
# ==========================================================
write_ss_config() {
  local port=$1 cipher=$2 password=$3 tfo=$4 listen_ip
  listen_ip=$(listen_addr_dual)
  write_secret_file "$SS_CFG" <<EOF
{"server":"$(json_escape "$listen_ip")","server_port":${port},"password":"$(json_escape "$password")","method":"$(json_escape "$cipher")","fast_open":${tfo},"mode":"tcp_and_udp","user":"nobody","timeout":300,"nameserver":"1.1.1.1"}
EOF
}

read_ss_config() {
  [[ -f $SS_CFG ]] || die "未找到 Shadowsocks 配置文件: ${SS_CFG}"
  ss_port=$(json_read_bare "$SS_CFG" '.server_port // empty' 'server_port')
  ss_cipher=$(json_read_str "$SS_CFG" '.method // empty' 'method')
  ss_password=$(json_read_str "$SS_CFG" '.password // empty' 'password')
  ss_tfo=$(json_read_bare "$SS_CFG" 'if .fast_open == true then "true" else "false" end' 'fast_open')
  [[ $ss_tfo == "true" || $ss_tfo == "false" ]] || ss_tfo="false"
}

install_ss_core() {
  local port=$1 cipher=${2:-aes-256-gcm} password=${3:-} tfo=${4:-true}
  assert_port_available "$port" ss
  valid_method "$cipher" || die "不支持的加密方式: ${cipher} (支持: ${METHODS[*]})"
  if [[ -n $password ]]; then
    ss_password_ok "$cipher" "$password" || die "密码与加密方式 ${cipher} 不兼容 (SS2022 须保留 Base64 '=' 填充且解码为 16/32 字节)."
  fi
  ensure_ss_binary
  if [[ -z $password ]]; then
    password=$(gen_ss_password "$cipher")
  fi
  write_ss_config "$port" "$cipher" "$password" "$tfo"
  write_systemd_unit "$SS_UNIT" "Shadowsocks Rust Service" "${SS_BIN_SERVER} -c ${SS_CFG}"
  firewall_open "$port" tcp_udp
  [[ $tfo == "true" ]] && enable_systfo
  systemd_apply_and_verify ss "$port"
  hr
  echo -e " Shadowsocks / SS2022 已部署"
  echo -e " 端口：$(gn "$port")"
  echo -e " 加密：$(gn "$cipher")"
  echo -e " 密码：$(gn "$password")"
  echo -e " TFO ：$(gn "$tfo")"
  hr
}

ss_share_uri() {
  local host=$1 port=$2 cipher=$3 password=$4 tag=$5
  if [[ $cipher == 2022-* ]]; then
    printf 'ss://%s:%s@%s:%s#%s' "$cipher" "$(urlencode "$password")" "$(uri_host "$host")" "$port" "$(urlencode "$tag")"
  else
    printf 'ss://%s@%s:%s#%s' "$(b64url_nopad "${cipher}:${password}")" "$(uri_host "$host")" "$port" "$(urlencode "$tag")"
  fi
}

view_ss() {
  proto_installed ss || die "Shadowsocks 尚未安装."
  read_ss_config
  local ipv4 ipv6 tag node
  ipv4=$(get_ip4); ipv6=$(get_ip6); tag=$(node_tag); node="${tag}-SS"
  echo && echo -e "$(cn "Shadowsocks / SS2022 配置：")"
  echo "————————————————————————————————————————"
  [[ $ipv4 != IPv4_Error ]] && echo -e " 地址 (IPv4)：$(gn "$ipv4")"
  [[ $ipv6 != IPv6_Error ]] && echo -e " 地址 (IPv6)：$(gn "$ipv6")"
  echo -e " 端口：$(gn "$ss_port")"
  echo -e " 加密：$(gn "$ss_cipher")"
  echo -e " 密码：$(gn "$ss_password")"
  echo -e " TFO ：$(gn "$ss_tfo")"
  echo "————————————————————————————————————————"
  echo -e "$(yn "URI 分享链接：")"
  [[ $ipv4 != IPv4_Error ]] && echo " $(ss_share_uri "$ipv4" "$ss_port" "$ss_cipher" "$ss_password" "$node")"
  [[ $ipv6 != IPv6_Error ]] && echo " $(ss_share_uri "$ipv6" "$ss_port" "$ss_cipher" "$ss_password" "${node}-v6")"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Surge 配置：")"
  [[ $ipv4 != IPv4_Error ]] && echo "${node} = ss, ${ipv4}, ${ss_port}, encrypt-method=${ss_cipher}, password=${ss_password}, tfo=${ss_tfo}, udp-relay=true, ecn=true"
  [[ $ipv6 != IPv6_Error ]] && echo "${node}-v6 = ss, ${ipv6}, ${ss_port}, encrypt-method=${ss_cipher}, password=${ss_password}, tfo=${ss_tfo}, udp-relay=true, ecn=true"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Clash (Mihomo) YAML：")"
  local clash_ip=$ipv4; [[ $clash_ip == IPv4_Error ]] && clash_ip=$ipv6
  cat <<EOF
- name: "${node}"
  type: ss
  server: ${clash_ip}
  port: ${ss_port}
  cipher: ${ss_cipher}
  password: "${ss_password}"
  udp: true
  tfo: ${ss_tfo}
EOF
  echo "————————————————————————————————————————" && echo
}

# ==========================================================
# 协议 2: SOCKS5 (强制 RFC 1929 用户名+密码认证)
# ==========================================================
write_socks_config() {
  local port=$1 user=$2 pass=$3 listen_ip
  listen_ip=$(listen_addr_dual)
  write_secret_file "$SOCKS_AUTH" <<EOF
{"password":{"users":[{"user_name":"$(json_escape "$user")","password":"$(json_escape "$pass")"}]}}
EOF
  write_secret_file "$SOCKS_CFG" <<EOF
{"locals":[{"protocol":"socks","local_address":"$(json_escape "$listen_ip")","local_port":${port},"mode":"tcp_and_udp","socks5_auth_config_path":"$(json_escape "$SOCKS_AUTH")"}],"servers":[],"timeout":300}
EOF
}

read_socks_config() {
  [[ -f $SOCKS_CFG && -f $SOCKS_AUTH ]] || die "未找到 SOCKS5 配置文件."
  socks_port=$(json_read_bare "$SOCKS_CFG" '.locals[0].local_port // empty' 'local_port')
  socks_user=$(json_read_str "$SOCKS_AUTH" '.password.users[0].user_name // empty' 'user_name')
  socks_pass=$(json_read_str "$SOCKS_AUTH" '.password.users[0].password // empty' 'password')
}

install_socks_core() {
  local port=$1 user=${2:-} pass=${3:-}
  assert_port_available "$port" socks
  [[ -z $user ]] && user=$(gen_socks_username)
  [[ -z $pass ]] && pass=$(gen_socks_password)
  validate_safe_credential "$user" "SOCKS5 用户名" || exit 1
  validate_safe_credential "$pass" "SOCKS5 密码" || exit 1
  (( ${#user} <= 255 && ${#pass} <= 255 )) || die "SOCKS5 用户名和密码长度均不能超过 255 字节 (RFC 1929)."
  ensure_ss_binary
  write_socks_config "$port" "$user" "$pass"
  write_systemd_unit "$SOCKS_UNIT" "Shadowsocks Rust SOCKS5 Service (RFC 1929 Auth)" "${SS_BIN_LOCAL} -c ${SOCKS_CFG}"
  firewall_open "$port" tcp_udp
  systemd_apply_and_verify socks "$port"
  hr
  echo -e " SOCKS5 (强制认证) 已部署"
  echo -e " 端口  ：$(gn "$port")"
  echo -e " 用户名：$(gn "$user")"
  echo -e " 密码  ：$(gn "$pass")"
  echo -e " 认证  ：$(gn "RFC 1929 Username/Password (强制)")"
  hr
}

view_socks() {
  proto_installed socks || die "SOCKS5 尚未安装."
  read_socks_config
  local ipv4 ipv6 tag node u_enc p_enc
  ipv4=$(get_ip4); ipv6=$(get_ip6); tag=$(node_tag); node="${tag}-SOCKS5"
  u_enc=$(urlencode "$socks_user"); p_enc=$(urlencode "$socks_pass")
  echo && echo -e "$(cn "SOCKS5 (强制认证) 配置：")"
  echo "————————————————————————————————————————"
  [[ $ipv4 != IPv4_Error ]] && echo -e " 地址 (IPv4)：$(gn "$ipv4")"
  [[ $ipv6 != IPv6_Error ]] && echo -e " 地址 (IPv6)：$(gn "$ipv6")"
  echo -e " 端口  ：$(gn "$socks_port")"
  echo -e " 用户名：$(gn "$socks_user")"
  echo -e " 密码  ：$(gn "$socks_pass")"
  echo -e " 认证  ：$(gn "RFC 1929 Username/Password")"
  echo "————————————————————————————————————————"
  echo -e "$(yn "URI 分享链接：")"
  [[ $ipv4 != IPv4_Error ]] && echo " socks5://${u_enc}:${p_enc}@$(uri_host "$ipv4"):${socks_port}#$(urlencode "$node")"
  [[ $ipv6 != IPv6_Error ]] && echo " socks5://${u_enc}:${p_enc}@$(uri_host "$ipv6"):${socks_port}#$(urlencode "${node}-v6")"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Surge 配置：")"
  [[ $ipv4 != IPv4_Error ]] && echo "${node} = socks5, ${ipv4}, ${socks_port}, username=${socks_user}, password=${socks_pass}, udp-relay=true"
  [[ $ipv6 != IPv6_Error ]] && echo "${node}-v6 = socks5, ${ipv6}, ${socks_port}, username=${socks_user}, password=${socks_pass}, udp-relay=true"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Clash (Mihomo) YAML：")"
  local clash_ip=$ipv4; [[ $clash_ip == IPv4_Error ]] && clash_ip=$ipv6
  cat <<EOF
- name: "${node}"
  type: socks5
  server: ${clash_ip}
  port: ${socks_port}
  username: "${socks_user}"
  password: "${socks_pass}"
  udp: true
EOF
  echo "————————————————————————————————————————"
  echo -e "$(yn "自测命令：")"
  echo " curl --socks5-hostname \"${socks_user}:${socks_pass}@$(uri_host "$clash_ip"):${socks_port}\" https://ip.sb"
  echo "————————————————————————————————————————" && echo
}

# ==========================================================
# 协议 3: Snell (默认 v6.0.0，可选 v5.0.1)
# ==========================================================
detect_snell_version() {
  local out
  if [[ -x $SNELL_BIN ]]; then
    out=$("$SNELL_BIN" -v 2>&1 || true)
    if [[ $out == *"v5."* ]]; then
      printf '5'; return 0
    elif [[ $out == *"v6."* ]]; then
      printf '6'; return 0
    fi
  fi
  if [[ -f $SNELL_META ]]; then
    local v
    v=$(sed -n 's/^SNELL_VERSION=//p' "$SNELL_META" | head -n1 | tr -d ' \r')
    if [[ $v == "5" || $v == "6" ]]; then
      printf '%s' "$v"; return 0
    fi
  fi
  if [[ -f $SNELL_CFG ]] && grep -q 'dns-ip-preference' "$SNELL_CFG" 2>/dev/null; then
    printf '6'
  elif [[ -f $SNELL_CFG ]] && grep -q 'obfs' "$SNELL_CFG" 2>/dev/null; then
    printf '5'
  else
    printf '6'
  fi
}

snell_psk_ok() {
  local psk=$1
  validate_safe_credential "$psk" "Snell PSK" || return 1
  if [[ $psk =~ [[:space:],] ]]; then
    echo "Snell PSK 不能包含空白字符或逗号." >&2
    return 1
  fi
  if (( ${#psk} < 12 || ${#psk} > 255 )); then
    echo "Snell PSK 长度必须为 12-255 字符." >&2
    return 1
  fi
  return 0
}

write_snell_config() {
  local port=$1 psk=$2 ver=$3
  if [[ $ver == "6" ]]; then
    local listen_val="0.0.0.0:${port}"
    has_ipv6 && listen_val="0.0.0.0:${port},[::]:${port}"
    write_secret_file "$SNELL_CFG" <<EOF
# Managed by ss-rust.sh v${SH_VER} (Snell v6)
[snell-server]
listen = ${listen_val}
psk = ${psk}
mode = default
dns-ip-preference = default
EOF
  else
    local listen_val="0.0.0.0:${port}" ipv6_val="false"
    if has_ipv6; then
      listen_val="::0:${port}"
      ipv6_val="true"
    fi
    write_secret_file "$SNELL_CFG" <<EOF
# Managed by ss-rust.sh v${SH_VER} (Snell v5)
[snell-server]
listen = ${listen_val}
psk = ${psk}
ipv6 = ${ipv6_val}
obfs = off
EOF
  fi
  write_secret_file "$SNELL_META" <<EOF
SNELL_VERSION=${ver}
EOF
}

read_snell_config() {
  [[ -f $SNELL_CFG ]] || die "未找到 Snell 配置文件: ${SNELL_CFG}"
  snell_port=$(config_port_for snell)
  snell_psk=$(sed -nE 's/^[[:space:]]*psk[[:space:]]*=[[:space:]]*([^[:space:]#]+).*/\1/p' "$SNELL_CFG" | head -n1 | tr -d '\r')
  snell_ver=$(detect_snell_version)
}

install_snell_core() {
  local port=$1 psk=${2:-} ver=${3:-6}
  assert_port_available "$port" snell
  [[ $ver == "6" || $ver == "5" ]] || die "Snell 版本仅支持 6 或 5 (当前: ${ver})."
  [[ -z $psk ]] && psk=$(gen_snell_psk)
  snell_psk_ok "$psk" || exit 1
  download_snell_binary "$ver"
  write_snell_config "$port" "$psk" "$ver"
  write_systemd_unit "$SNELL_UNIT" "Snell Proxy Server (v${ver})" "${SNELL_BIN} -c ${SNELL_CFG}"
  firewall_open "$port" tcp_udp
  systemd_apply_and_verify snell "$port"
  hr
  echo -e " Snell v${ver} 已部署"
  echo -e " 端口：$(gn "$port")"
  echo -e " PSK ：$(gn "$psk")"
  echo -e " 版本：$(gn "v${ver}")"
  hr
}

view_snell() {
  proto_installed snell || die "Snell 尚未安装."
  read_snell_config
  local ipv4 ipv6 tag node ver_str
  ipv4=$(get_ip4); ipv6=$(get_ip6); tag=$(node_tag); node="${tag}-Snell"
  ver_str=$("$SNELL_BIN" -v 2>&1 | head -n1 || echo "snell-server v${snell_ver}")
  echo && echo -e "$(cn "Snell 配置：")"
  echo "————————————————————————————————————————"
  [[ $ipv4 != IPv4_Error ]] && echo -e " 地址 (IPv4)：$(gn "$ipv4")"
  [[ $ipv6 != IPv6_Error ]] && echo -e " 地址 (IPv6)：$(gn "$ipv6")"
  echo -e " 端口：$(gn "$snell_port")"
  echo -e " PSK ：$(gn "$snell_psk")"
  echo -e " 版本：$(gn "v${snell_ver}") (${ver_str})"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Surge 配置：")"
  [[ $ipv4 != IPv4_Error ]] && echo "${node} = snell, ${ipv4}, ${snell_port}, psk=${snell_psk}, version=${snell_ver}, reuse=true, tfo=true"
  [[ $ipv6 != IPv6_Error ]] && echo "${node}-v6 = snell, ${ipv6}, ${snell_port}, psk=${snell_psk}, version=${snell_ver}, reuse=true, tfo=true"
  echo "————————————————————————————————————————" && echo
}

# ==========================================================
# 协议 4: AnyTLS (sing-box 内核)
# ==========================================================
generate_anytls_self_signed_cert() {
  local sni=$1
  ensure_openssl
  ensure_cfgdir
  (
    umask 077
    if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout "$ANYTLS_KEY" -out "$ANYTLS_CRT" -days 3650 \
      -subj "/CN=${sni}" -addext "subjectAltName=DNS:${sni}" >/dev/null 2>&1; then
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$ANYTLS_KEY" -out "$ANYTLS_CRT" -days 3650 \
        -subj "/CN=${sni}" >/dev/null 2>&1 || die "OpenSSL 生成自签证书失败."
    fi
  )
  chmod 0600 "$ANYTLS_KEY" "$ANYTLS_CRT"
}

cert_sha256_fp() {
  local crt=$1
  [[ -f $crt ]] || return 1
  openssl x509 -in "$crt" -noout -fingerprint -sha256 2>/dev/null \
    | sed -E 's/^.*=//' | tr -d ':\r\n ' | tr 'A-F' 'a-f'
}

write_anytls_config() {
  local port=$1 password=$2 sni=$3 crt=$4 key=$5 mode=$6 listen_ip
  listen_ip=$(listen_addr_dual)
  write_secret_file "$ANYTLS_CFG" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "anytls",
      "tag": "anytls-in",
      "listen": "$(json_escape "$listen_ip")",
      "listen_port": ${port},
      "users": [
        {
          "name": "default",
          "password": "$(json_escape "$password")"
        }
      ],
      "padding_scheme": [
        "stop=8",
        "0=30-30",
        "1=100-400",
        "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
        "3=9-9,500-1000",
        "4=500-1000",
        "5=500-1000",
        "6=500-1000",
        "7=500-1000"
      ],
      "tls": {
        "enabled": true,
        "server_name": "$(json_escape "$sni")",
        "certificate_path": "$(json_escape "$crt")",
        "key_path": "$(json_escape "$key")"
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
  write_secret_file "$ANYTLS_META" <<EOF
CERT_MODE=${mode}
EOF
}

read_anytls_config() {
  [[ -f $ANYTLS_CFG ]] || die "未找到 AnyTLS 配置文件: ${ANYTLS_CFG}"
  anytls_port=$(json_read_bare "$ANYTLS_CFG" '.inbounds[0].listen_port // empty' 'listen_port')
  anytls_pass=$(json_read_str "$ANYTLS_CFG" '.inbounds[0].users[0].password // empty' 'password')
  anytls_sni=$(json_read_str "$ANYTLS_CFG" '.inbounds[0].tls.server_name // empty' 'server_name')
  anytls_crt=$(json_read_str "$ANYTLS_CFG" '.inbounds[0].tls.certificate_path // empty' 'certificate_path')
  anytls_key=$(json_read_str "$ANYTLS_CFG" '.inbounds[0].tls.key_path // empty' 'key_path')
  anytls_cert_mode="self-signed"
  if [[ -f $ANYTLS_META ]]; then
    local m
    m=$(sed -n 's/^CERT_MODE=//p' "$ANYTLS_META" | head -n1 | tr -d ' \r')
    [[ -n $m ]] && anytls_cert_mode=$m
  elif [[ -n $anytls_crt && $anytls_crt != "$ANYTLS_CRT" ]]; then
    anytls_cert_mode="custom"
  fi
}

install_anytls_core() {
  local port=$1 password=${2:-} sni=${3:-www.bing.com} cert_mode=${4:-self-signed} crt_path=${5:-$ANYTLS_CRT} key_path=${6:-$ANYTLS_KEY}
  assert_port_available "$port" anytls
  [[ -z $sni ]] && sni="www.bing.com"
  valid_sni "$sni" || die "无效的 SNI 域名: ${sni}"
  [[ -z $password ]] && password=$(gen_anytls_password)
  validate_safe_credential "$password" "AnyTLS 密码" || exit 1
  ensure_openssl
  ensure_anytls_binary

  if [[ $cert_mode == "self-signed" ]]; then
    crt_path=$ANYTLS_CRT
    key_path=$ANYTLS_KEY
    if [[ -r $ANYTLS_CRT && -r $ANYTLS_KEY ]] \
      && openssl x509 -in "$ANYTLS_CRT" -noout -checkhost "$sni" >/dev/null 2>&1 \
      && openssl pkey -in "$ANYTLS_KEY" -noout >/dev/null 2>&1; then
      chmod 0600 "$ANYTLS_KEY" "$ANYTLS_CRT"
    else
      generate_anytls_self_signed_cert "$sni"
    fi
  elif [[ $cert_mode == "custom" ]]; then
    [[ -r $crt_path ]] || die "自定义证书文件不存在或不可读: ${crt_path}"
    [[ -r $key_path ]] || die "自定义私钥文件不存在或不可读: ${key_path}"
    openssl x509 -in "$crt_path" -noout >/dev/null 2>&1 || die "自定义证书文件格式无效: ${crt_path}"
    openssl pkey -in "$key_path" -noout >/dev/null 2>&1 || die "自定义私钥文件格式无效: ${key_path}"
  else
    die "无效的证书模式: ${cert_mode}"
  fi

  write_anytls_config "$port" "$password" "$sni" "$crt_path" "$key_path" "$cert_mode"
  "$ANYTLS_BIN" check -c "$ANYTLS_CFG" >/dev/null || die "AnyTLS 配置文件校验失败 (sing-box check)."
  write_systemd_unit "$ANYTLS_UNIT" "AnyTLS Proxy Service (sing-box)" "${ANYTLS_BIN} run -c ${ANYTLS_CFG}"
  firewall_open "$port" tcp
  systemd_apply_and_verify anytls "$port"

  local fp
  fp=$(cert_sha256_fp "$crt_path" || true)
  hr
  echo -e " AnyTLS 已部署"
  echo -e " 端口：$(gn "$port")"
  echo -e " 密码：$(gn "$password")"
  echo -e " SNI ：$(gn "$sni")"
  echo -e " 证书：$(gn "$cert_mode") (${crt_path})"
  [[ -n $fp ]] && echo -e " 指纹：$(gn "$fp")"
  hr
}

view_anytls() {
  proto_installed anytls || die "AnyTLS 尚未安装."
  read_anytls_config
  local ipv4 ipv6 tag node fp insecure skip_verify
  ipv4=$(get_ip4); ipv6=$(get_ip6); tag=$(node_tag); node="${tag}-AnyTLS"
  fp=$(cert_sha256_fp "$anytls_crt" || true)
  if [[ $anytls_cert_mode == "custom" ]]; then
    insecure=0
    skip_verify=false
  else
    insecure=1
    skip_verify=true
  fi
  local p_enc s_enc t_enc t6_enc
  p_enc=$(urlencode "$anytls_pass")
  s_enc=$(urlencode "$anytls_sni")
  t_enc=$(urlencode "$node")
  t6_enc=$(urlencode "${node}-v6")

  echo && echo -e "$(cn "AnyTLS 配置：")"
  echo "————————————————————————————————————————"
  [[ $ipv4 != IPv4_Error ]] && echo -e " 地址 (IPv4)：$(gn "$ipv4")"
  [[ $ipv6 != IPv6_Error ]] && echo -e " 地址 (IPv6)：$(gn "$ipv6")"
  echo -e " 端口：$(gn "$anytls_port")"
  echo -e " 密码：$(gn "$anytls_pass")"
  echo -e " SNI ：$(gn "$anytls_sni")"
  echo -e " 证书：$(gn "$anytls_cert_mode") (${anytls_crt})"
  [[ -n $fp ]] && echo -e " SHA-256 指纹：$(gn "$fp")"
  echo "————————————————————————————————————————"
  echo -e "$(yn "URI 分享链接：")"
  [[ $ipv4 != IPv4_Error ]] && echo " anytls://${p_enc}@$(uri_host "$ipv4"):${anytls_port}/?sni=${s_enc}&insecure=${insecure}#${t_enc}"
  [[ $ipv6 != IPv6_Error ]] && echo " anytls://${p_enc}@$(uri_host "$ipv6"):${anytls_port}/?sni=${s_enc}&insecure=${insecure}#${t6_enc}"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Surge 配置 (推荐证书指纹锁定)：")"
  if [[ -n $fp ]]; then
    [[ $ipv4 != IPv4_Error ]] && echo "${node} = anytls, ${ipv4}, ${anytls_port}, password=${anytls_pass}, sni=${anytls_sni}, server-cert-fingerprint-sha256=${fp}, reuse=true"
    [[ $ipv6 != IPv6_Error ]] && echo "${node}-v6 = anytls, ${ipv6}, ${anytls_port}, password=${anytls_pass}, sni=${anytls_sni}, server-cert-fingerprint-sha256=${fp}, reuse=true"
  fi
  echo -e "$(yn "Surge 配置 (skip-cert-verify 备选)：")"
  [[ $ipv4 != IPv4_Error ]] && echo "${node}-SkipVerify = anytls, ${ipv4}, ${anytls_port}, password=${anytls_pass}, sni=${anytls_sni}, skip-cert-verify=${skip_verify}, reuse=true"
  [[ $ipv6 != IPv6_Error ]] && echo "${node}-v6-SkipVerify = anytls, ${ipv6}, ${anytls_port}, password=${anytls_pass}, sni=${anytls_sni}, skip-cert-verify=${skip_verify}, reuse=true"
  echo "————————————————————————————————————————"
  echo -e "$(yn "Clash (Mihomo) YAML：")"
  local clash_ip=$ipv4; [[ $clash_ip == IPv4_Error ]] && clash_ip=$ipv6
  cat <<EOF
- name: "${node}"
  type: anytls
  server: ${clash_ip}
  port: ${anytls_port}
  password: "${anytls_pass}"
  sni: ${anytls_sni}
  skip-cert-verify: ${skip_verify}
  fingerprint: ${fp}
EOF
  echo "————————————————————————————————————————"
  echo -e "$(yn "Sing-box Outbound JSON：")"
  cat <<EOF
{
  "type": "anytls",
  "tag": "${node}",
  "server": "${clash_ip}",
  "server_port": ${anytls_port},
  "password": "${anytls_pass}",
  "tls": {
    "enabled": true,
    "server_name": "${anytls_sni}",
    "insecure": ${skip_verify}
  }
}
EOF
  echo "————————————————————————————————————————" && echo
}

# ==========================================================
# 协议 5: WireGuard (双引擎 kernel / userspace + 多设备 Peer 管理)
# ==========================================================
resolve_wg_backend() {
  local pref=${1:-$WG_BACKEND_PREF}
  case "$pref" in
    auto|kernel|userspace) ;;
    *) die "无效的 SS_RUST_WG_BACKEND: ${pref} (可选: auto|kernel|userspace)" ;;
  esac

  if [[ $pref == "userspace" ]]; then
    WG_RESOLVED_BACKEND="userspace"
    return 0
  fi

  if [[ $pref == "kernel" ]]; then
    if [[ $SKIP_SYSTEMD == "1" ]]; then
      WG_RESOLVED_BACKEND="kernel"
      return 0
    fi
    if ! command -v wg >/dev/null 2>&1 || ! command -v wg-quick >/dev/null 2>&1; then
      note "正在安装 wireguard-tools..."
      ensure_pkg wireguard-tools || die "未安装 wireguard-tools 且自动安装失败."
    fi
    if ! command -v iptables >/dev/null 2>&1; then
      note "正在安装 iptables..."
      ensure_pkg iptables || die "未安装 iptables 且自动安装失败."
    fi
    command -v qrencode >/dev/null 2>&1 || ensure_pkg qrencode || true
    modprobe wireguard 2>/dev/null || true
    ip link del dev ssrustwgprobe0 2>/dev/null || true
    if ip link add dev ssrustwgprobe0 type wireguard 2>/dev/null && ip link del dev ssrustwgprobe0 2>/dev/null; then
      if iptables -t nat -L -n >/dev/null 2>&1; then
        WG_RESOLVED_BACKEND="kernel"
        return 0
      fi
      die "已强制 kernel 模式，但 iptables NAT 表不可用."
    fi
    die "已强制 kernel 模式，但当前内核不支持 WireGuard 接口 (ip link add type wireguard 失败)."
  fi

  # pref == auto
  if [[ $SKIP_SYSTEMD == "1" ]]; then
    WG_RESOLVED_BACKEND="userspace"
    return 0
  fi

  if ! command -v wg >/dev/null 2>&1 || ! command -v wg-quick >/dev/null 2>&1; then
    ensure_pkg wireguard-tools || true
  fi
  if ! command -v iptables >/dev/null 2>&1; then
    ensure_pkg iptables || true
  fi
  command -v qrencode >/dev/null 2>&1 || ensure_pkg qrencode || true

  if command -v wg >/dev/null 2>&1 && command -v wg-quick >/dev/null 2>&1 && command -v iptables >/dev/null 2>&1; then
    modprobe wireguard 2>/dev/null || true
    ip link del dev ssrustwgprobe0 2>/dev/null || true
    if ip link add dev ssrustwgprobe0 type wireguard 2>/dev/null \
      && ip link del dev ssrustwgprobe0 2>/dev/null \
      && iptables -t nat -L -n >/dev/null 2>&1; then
      WG_RESOLVED_BACKEND="kernel"
      return 0
    fi
  fi

  note "当前环境不支持内核 WireGuard 或 iptables NAT，自动回退至 userspace (sing-box) 引擎."
  WG_RESOLVED_BACKEND="userspace"
}

wg_gen_keypair() {
  local priv='' pub='' out=''
  if command -v wg >/dev/null 2>&1; then
    priv=$(wg genkey 2>/dev/null | tr -d '\r\n' || true)
    if [[ -n $priv ]]; then
      pub=$(printf '%s\n' "$priv" | wg pubkey 2>/dev/null | tr -d '\r\n' || true)
    fi
  else
    ensure_anytls_binary
    out=$("$ANYTLS_BIN" generate wg-keypair 2>/dev/null || true)
    priv=$(printf '%s\n' "$out" | sed -nE 's/^[[:space:]]*PrivateKey:[[:space:]]*([^[:space:]]+).*/\1/p' | head -n1 | tr -d '\r\n')
    pub=$(printf '%s\n' "$out" | sed -nE 's/^[[:space:]]*PublicKey:[[:space:]]*([^[:space:]]+).*/\1/p' | head -n1 | tr -d '\r\n')
  fi
  [[ ${#priv} -eq 44 && ${#pub} -eq 44 ]] || die "生成 WireGuard 密钥对失败."
  WG_GEN_PRIV=$priv
  WG_GEN_PUB=$pub
}

wg_gen_psk() {
  local psk=''
  if command -v wg >/dev/null 2>&1; then
    psk=$(wg genpsk 2>/dev/null | tr -d '\r\n' || true)
  fi
  if [[ ${#psk} -ne 44 ]]; then
    psk=$(head -c 32 /dev/urandom | base64 -w0)
  fi
  [[ ${#psk} -eq 44 ]] || die "生成 WireGuard PresharedKey 失败."
  printf '%s' "$psk"
}

wg_detect_egress_if4() {
  ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
}

wg_detect_egress_if6() {
  ip -6 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
}

wg_configure_sysctl() {
  [[ $SKIP_SYSTEMD == "1" ]] && return 0
  local has_v6=$1
  install -d -m 0755 "$(dirname "$WG_SYSCTL_FILE")"
  {
    echo "net.ipv4.ip_forward=1"
    [[ $has_v6 == "1" ]] && echo "net.ipv6.conf.all.forwarding=1"
  } > "$WG_SYSCTL_FILE"
  chmod 0644 "$WG_SYSCTL_FILE"
  command -v sysctl >/dev/null 2>&1 && sysctl --system >/dev/null 2>&1 || true
}

wg_peer_meta_path() {
  local name=$1
  valid_wg_peer_name "$name" || die "无效的 Peer 名称: ${name} (仅允许 1-32 位字母、数字、下划线或短横线)."
  printf '%s/%s.meta' "$WG_PEERS_DIR" "$name"
}

wg_peer_client_path() {
  local name=$1
  valid_wg_peer_name "$name" || die "无效的 Peer 名称: ${name}"
  printf '%s/%s.conf' "$WG_CLIENTS_DIR" "$name"
}

wg_peer_exists() {
  local name=$1
  valid_wg_peer_name "$name" || return 1
  [[ -f "${WG_PEERS_DIR}/${name}.meta" ]]
}

wg_list_peer_names() {
  [[ -d $WG_PEERS_DIR ]] || return 0
  local prev_nullglob f pname pid rows=()
  prev_nullglob=$(shopt -p nullglob || true)
  shopt -s nullglob
  for f in "${WG_PEERS_DIR}"/*.meta; do
    pname=$(meta_get "$f" PEER_NAME)
    pid=$(meta_get "$f" PEER_ID)
    [[ -n $pname && $pid =~ ^[0-9]+$ ]] || continue
    rows+=("${pid}:${pname}")
  done
  eval "$prev_nullglob"
  (( ${#rows[@]} > 0 )) || return 0
  printf '%s\n' "${rows[@]}" | sort -t: -k1,1n | cut -d: -f2-
}

wg_peer_count() {
  local names
  names=$(wg_list_peer_names || true)
  if [[ -z $names ]]; then
    printf '0'
  else
    printf '%s\n' "$names" | wc -l | tr -d ' '
  fi
}

wg_next_free_octet() {
  local prev_nullglob f id used="" oct
  prev_nullglob=$(shopt -p nullglob || true)
  shopt -s nullglob
  if [[ -d $WG_PEERS_DIR ]]; then
    for f in "${WG_PEERS_DIR}"/*.meta; do
      id=$(meta_get "$f" PEER_ID)
      [[ $id =~ ^[0-9]+$ ]] && used+=" ${id} "
    done
  fi
  eval "$prev_nullglob"
  for ((oct = 2; oct <= 254; oct++)); do
    if [[ $used != *" ${oct} "* ]]; then
      printf '%s' "$oct"
      return 0
    fi
  done
  die "WireGuard 子网 IP 已耗尽 (最多支持 253 个设备: .2 - .254)."
}

wg_next_auto_peer_name() {
  local n=1 cand
  while true; do
    cand="peer${n}"
    if ! wg_peer_exists "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
    ((n++))
  done
}

read_wg_server_meta() {
  [[ -f $WG_SERVER_META ]] || die "未找到 WireGuard 服务端元数据: ${WG_SERVER_META}"
  wg_backend=$(meta_get "$WG_SERVER_META" WG_BACKEND)
  wg_port=$(meta_get "$WG_SERVER_META" WG_PORT)
  wg_mtu=$(meta_get "$WG_SERVER_META" WG_MTU)
  wg_has_ipv6=$(meta_get "$WG_SERVER_META" WG_HAS_IPV6)
  wg_server_priv=$(meta_get "$WG_SERVER_META" WG_SERVER_PRIV)
  wg_server_pub=$(meta_get "$WG_SERVER_META" WG_SERVER_PUB)
  wg_egress_if4=$(meta_get "$WG_SERVER_META" WG_EGRESS_IF4)
  wg_egress_if6=$(meta_get "$WG_SERVER_META" WG_EGRESS_IF6)
  [[ -n $wg_mtu ]] || wg_mtu=$WG_DEFAULT_MTU
  [[ -n $wg_has_ipv6 ]] || wg_has_ipv6="0"
}

write_wg_server_meta() {
  ensure_wg_dirs
  write_secret_file "$WG_SERVER_META" <<EOF
WG_BACKEND=${wg_backend}
WG_PORT=${wg_port}
WG_MTU=${wg_mtu}
WG_HAS_IPV6=${wg_has_ipv6}
WG_SERVER_PRIV=${wg_server_priv}
WG_SERVER_PUB=${wg_server_pub}
WG_EGRESS_IF4=${wg_egress_if4}
WG_EGRESS_IF6=${wg_egress_if6}
EOF
}

read_wg_peer_meta() {
  local meta_file
  meta_file=$(wg_peer_meta_path "$1")
  [[ -f $meta_file ]] || die "Peer '${1}' 不存在."
  peer_name=$(meta_get "$meta_file" PEER_NAME)
  peer_id=$(meta_get "$meta_file" PEER_ID)
  peer_ipv4=$(meta_get "$meta_file" PEER_IPV4)
  peer_ipv6=$(meta_get "$meta_file" PEER_IPV6)
  peer_priv=$(meta_get "$meta_file" PEER_PRIV)
  peer_pub=$(meta_get "$meta_file" PEER_PUB)
  peer_psk=$(meta_get "$meta_file" PEER_PSK)
}

write_wg_peer_meta() {
  local meta_file
  meta_file=$(wg_peer_meta_path "$peer_name")
  ensure_wg_dirs
  write_secret_file "$meta_file" <<EOF
PEER_NAME=${peer_name}
PEER_ID=${peer_id}
PEER_IPV4=${peer_ipv4}
PEER_IPV6=${peer_ipv6}
PEER_PRIV=${peer_priv}
PEER_PUB=${peer_pub}
PEER_PSK=${peer_psk}
EOF
}

wg_render_kernel_config() {
  read_wg_server_meta
  local addr_line="${WG_SUBNET_V4}.1/24"
  [[ $wg_has_ipv6 == "1" ]] && addr_line+=", ${WG_SUBNET_V6}1/64"

  local if4=${wg_egress_if4:-}
  [[ -z $if4 ]] && if4=$(wg_detect_egress_if4)
  local if6=${wg_egress_if6:-}
  [[ $wg_has_ipv6 == "1" && -z $if6 ]] && if6=$(wg_detect_egress_if6)

  local postup="iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
  local postdown="iptables -D FORWARD -i %i -j ACCEPT || true; iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || true; iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu || true"
  if [[ -n $if4 ]]; then
    postup="iptables -t nat -A POSTROUTING -s ${WG_SUBNET_V4}.0/24 -o ${if4} -j MASQUERADE; ${postup}"
    postdown="iptables -t nat -D POSTROUTING -s ${WG_SUBNET_V4}.0/24 -o ${if4} -j MASQUERADE || true; ${postdown}"
  fi
  if [[ $wg_has_ipv6 == "1" && -n $if6 ]]; then
    postup+="; ip6tables -t nat -A POSTROUTING -s ${WG_SUBNET_V6}/64 -o ${if6} -j MASQUERADE; ip6tables -A FORWARD -i %i -j ACCEPT; ip6tables -A FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; ip6tables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu"
    postdown+="; ip6tables -t nat -D POSTROUTING -s ${WG_SUBNET_V6}/64 -o ${if6} -j MASQUERADE || true; ip6tables -D FORWARD -i %i -j ACCEPT || true; ip6tables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || true; ip6tables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu || true"
  fi

  local tmp_cfg pname
  tmp_cfg=$(umask 077 && mktemp)
  {
    cat <<EOF
# Managed by ss-rust.sh v${SH_VER} (WireGuard kernel)
[Interface]
Address = ${addr_line}
ListenPort = ${wg_port}
PrivateKey = ${wg_server_priv}
MTU = ${wg_mtu}
PostUp = ${postup}
PostDown = ${postdown}
EOF
    while IFS= read -r pname; do
      [[ -n $pname ]] || continue
      read_wg_peer_meta "$pname"
      local allowed="${peer_ipv4}/32"
      [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && allowed+=", ${peer_ipv6}/128"
      cat <<EOF

# Peer: ${peer_name}
[Peer]
PublicKey = ${peer_pub}
PresharedKey = ${peer_psk}
AllowedIPs = ${allowed}
EOF
    done < <(wg_list_peer_names)
  } > "$tmp_cfg"
  write_wg_kernel_file "$WG_KERNEL_CFG" < "$tmp_cfg"
  rm -f "$tmp_cfg"
}

wg_render_singbox_config() {
  read_wg_server_meta
  ensure_anytls_binary
  ensure_wg_dirs

  local addr_json="\"${WG_SUBNET_V4}.1/24\""
  [[ $wg_has_ipv6 == "1" ]] && addr_json+=", \"${WG_SUBNET_V6}1/64\""

  local peers_json="" first=1 pname allowed_json
  while IFS= read -r pname; do
    [[ -n $pname ]] || continue
    read_wg_peer_meta "$pname"
    allowed_json="\"${peer_ipv4}/32\""
    [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && allowed_json+=", \"${peer_ipv6}/128\""
    if (( first == 0 )); then
      peers_json+=$',\n'
    fi
    first=0
    peers_json+=$(cat <<EOF
        {
          "public_key": "$(json_escape "$peer_pub")",
          "pre_shared_key": "$(json_escape "$peer_psk")",
          "allowed_ips": [${allowed_json}]
        }
EOF
)
  done < <(wg_list_peer_names)

  write_secret_file "$WG_SINGBOX_CFG" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "endpoints": [
    {
      "type": "wireguard",
      "tag": "wg-ep",
      "system": false,
      "mtu": ${wg_mtu},
      "address": [${addr_json}],
      "private_key": "$(json_escape "$wg_server_priv")",
      "listen_port": ${wg_port},
      "peers": [
${peers_json}
      ]
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "final": "direct"
  }
}
EOF
  "$ANYTLS_BIN" check -c "$WG_SINGBOX_CFG" >/dev/null || die "WireGuard (sing-box) 配置文件校验失败 (sing-box check)."
}

wg_render_server_config() {
  read_wg_server_meta
  if [[ $wg_backend == "kernel" ]]; then
    wg_render_kernel_config
  else
    wg_render_singbox_config
  fi
}

wg_render_client_conf() {
  local target_name=$1 host_override=${2:-}
  read_wg_server_meta
  read_wg_peer_meta "$target_name"

  local endpoint_host=$host_override
  if [[ -z $endpoint_host ]]; then
    endpoint_host=$(get_ip4)
    if [[ $endpoint_host == IPv4_Error ]]; then
      endpoint_host=$(get_ip6)
    fi
  fi
  [[ $endpoint_host == IPv4_Error || $endpoint_host == IPv6_Error || -z $endpoint_host ]] && endpoint_host="YOUR_SERVER_IP"

  local client_addr="${peer_ipv4}/32" allowed_ips="0.0.0.0/0"
  if [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]]; then
    client_addr+=", ${peer_ipv6}/128"
    allowed_ips="0.0.0.0/0, ::/0"
  fi

  local conf_file
  conf_file=$(wg_peer_client_path "$peer_name")
  ensure_wg_dirs
  write_secret_file "$conf_file" <<EOF
[Interface]
PrivateKey = ${peer_priv}
Address = ${client_addr}
DNS = 1.1.1.1, 8.8.8.8
MTU = ${wg_mtu}

[Peer]
PublicKey = ${wg_server_pub}
PresharedKey = ${peer_psk}
Endpoint = $(uri_host "$endpoint_host"):${wg_port}
AllowedIPs = ${allowed_ips}
PersistentKeepalive = 25
EOF
}

wg_render_all_client_confs() {
  local host_override=${1:-} pname
  if [[ -z $host_override ]]; then
    host_override=$(get_ip4)
    if [[ $host_override == IPv4_Error ]]; then
      host_override=$(get_ip6)
    fi
  fi
  while IFS= read -r pname; do
    [[ -n $pname ]] || continue
    wg_render_client_conf "$pname" "$host_override"
  done < <(wg_list_peer_names)
}

wg_reload_peers() {
  [[ $SKIP_SYSTEMD == "1" ]] && return 0
  read_wg_server_meta
  if [[ $wg_backend == "kernel" ]]; then
    if proto_running wg; then
      local stripped
      stripped=$(umask 077 && mktemp)
      if wg-quick strip "$WG_KERNEL_CFG" > "$stripped" 2>/dev/null \
        && wg syncconf "$WG_IFACE" "$stripped" >/dev/null 2>&1; then
        rm -f "$stripped"
        return 0
      fi
      rm -f "$stripped"
      systemctl restart "$WG_KERNEL_UNIT_NAME"
    fi
  else
    if proto_running wg; then
      systemctl restart "$WG_USERSPACE_UNIT_NAME"
    fi
  fi
}

install_wg_core() {
  local port=$1 init_peer=${2:-peer1} mtu=${3:-$WG_DEFAULT_MTU}
  assert_port_available "$port" wg
  [[ -z $init_peer ]] && init_peer="peer1"
  valid_wg_peer_name "$init_peer" || die "无效的 Peer 名称: ${init_peer} (仅允许 1-32 位字母、数字、下划线或短横线)."
  valid_wg_mtu "$mtu" || die "无效的 WireGuard MTU: ${mtu} (允许范围 1280-1500)."

  local old_backend=""
  if [[ -f $WG_SERVER_META ]]; then
    old_backend=$(meta_get "$WG_SERVER_META" WG_BACKEND)
  fi

  if [[ $WG_BACKEND_PREF == "auto" && ( $old_backend == "kernel" || $old_backend == "userspace" ) ]]; then
    if [[ $SKIP_SYSTEMD == "1" ]]; then
      WG_RESOLVED_BACKEND=$old_backend
    else
      resolve_wg_backend "$old_backend"
    fi
  else
    resolve_wg_backend "$WG_BACKEND_PREF"
  fi
  local backend=$WG_RESOLVED_BACKEND

  if [[ -n $old_backend && $old_backend != "$backend" ]]; then
    if [[ $SKIP_SYSTEMD != "1" ]]; then
      systemctl disable --now "$WG_KERNEL_UNIT_NAME" "$WG_USERSPACE_UNIT_NAME" >/dev/null 2>&1 || true
    fi
    rm -f "$WG_USERSPACE_UNIT" "$WG_KERNEL_CFG" "$WG_SINGBOX_CFG"
  fi

  local has_v6=0
  has_ipv6 && has_v6=1

  local s_priv="" s_pub=""
  if [[ -f $WG_SERVER_META ]]; then
    s_priv=$(meta_get "$WG_SERVER_META" WG_SERVER_PRIV)
    s_pub=$(meta_get "$WG_SERVER_META" WG_SERVER_PUB)
  fi
  if [[ ${#s_priv} -ne 44 || ${#s_pub} -ne 44 ]]; then
    wg_gen_keypair
    s_priv=$WG_GEN_PRIV
    s_pub=$WG_GEN_PUB
  fi

  if [[ $backend == "userspace" ]]; then
    ensure_anytls_binary
  else
    wg_configure_sysctl "$has_v6"
  fi

  local eg4="" eg6=""
  eg4=$(wg_detect_egress_if4)
  [[ $has_v6 == "1" ]] && eg6=$(wg_detect_egress_if6)

  wg_backend=$backend
  wg_port=$port
  wg_mtu=$mtu
  wg_has_ipv6=$has_v6
  wg_server_priv=$s_priv
  wg_server_pub=$s_pub
  wg_egress_if4=$eg4
  wg_egress_if6=$eg6
  write_wg_server_meta

  if (( $(wg_peer_count) == 0 )); then
    local oct psk
    oct=$(wg_next_free_octet)
    wg_gen_keypair
    psk=$(wg_gen_psk)
    peer_name=$init_peer
    peer_id=$oct
    peer_ipv4="${WG_SUBNET_V4}.${oct}"
    peer_ipv6="${WG_SUBNET_V6}${oct}"
    peer_priv=$WG_GEN_PRIV
    peer_pub=$WG_GEN_PUB
    peer_psk=$psk
    write_wg_peer_meta
  fi

  wg_render_server_config
  wg_render_all_client_confs

  if [[ $backend == "userspace" ]]; then
    write_systemd_unit "$WG_USERSPACE_UNIT" "WireGuard Userspace Service (sing-box)" "${ANYTLS_BIN} run -c ${WG_SINGBOX_CFG}"
  fi

  firewall_open "$port" udp
  systemd_apply_and_verify wg "$port"

  local pcount
  pcount=$(wg_peer_count)
  hr
  echo -e " WireGuard 已部署"
  echo -e " 引擎  ：$(gn "$backend")"
  echo -e " 端口  ：$(gn "${port}/udp")"
  echo -e " MTU   ：$(gn "$mtu")"
  echo -e " 公钥  ：$(gn "$wg_server_pub")"
  echo -e " 设备数：$(gn "$pcount")"
  hr
}

wg_add_peer_core() {
  proto_installed wg || die "WireGuard 尚未安装，请先安装 WireGuard."
  local name=${1:-}
  if [[ -z $name ]]; then
    name=$(wg_next_auto_peer_name)
  fi
  valid_wg_peer_name "$name" || die "无效的 Peer 名称: ${name} (仅允许 1-32 位字母、数字、下划线或短横线)."
  if wg_peer_exists "$name"; then
    die "Peer '${name}' 已存在，请更换名称."
  fi

  read_wg_server_meta
  local oct psk
  oct=$(wg_next_free_octet)
  wg_gen_keypair
  psk=$(wg_gen_psk)
  peer_name=$name
  peer_id=$oct
  peer_ipv4="${WG_SUBNET_V4}.${oct}"
  peer_ipv6="${WG_SUBNET_V6}${oct}"
  peer_priv=$WG_GEN_PRIV
  peer_pub=$WG_GEN_PUB
  peer_psk=$psk
  write_wg_peer_meta

  wg_render_server_config
  wg_render_client_conf "$name"
  wg_reload_peers

  WG_LAST_ADDED_PEER=$name
  info "已新增 WireGuard Peer: ${name} (${peer_ipv4}/32)"
}

wg_del_peer_core() {
  proto_installed wg || die "WireGuard 尚未安装."
  local name=${1:-}
  [[ -n $name ]] || die "请指定要删除的 Peer 名称 (用法: ./ss-rust.sh wg-del <peer_name>)."
  valid_wg_peer_name "$name" || die "无效的 Peer 名称: ${name}"
  wg_peer_exists "$name" || die "Peer '${name}' 不存在."

  local cnt
  cnt=$(wg_peer_count)
  if (( cnt <= 1 )); then
    die "不能删除最后一个 Peer '${name}'；如需彻底移除请执行 ./ss-rust.sh uninstall wg 或先新增其他 Peer."
  fi

  rm -f "$(wg_peer_meta_path "$name")" "$(wg_peer_client_path "$name")"
  wg_render_server_config
  wg_reload_peers
  info "已删除 WireGuard Peer: ${name}"
}

wg_update_port() {
  local new_port=$1
  proto_installed wg || die "WireGuard 尚未安装."
  assert_port_available "$new_port" wg
  read_wg_server_meta
  wg_port=$new_port
  write_wg_server_meta
  wg_render_server_config
  wg_render_all_client_confs
  firewall_open "$new_port" udp
  systemd_apply_and_verify wg "$new_port"
  info "WireGuard 监听端口已更新为 ${new_port}/udp，并已同步所有客户端配置."
}

wg_update_mtu() {
  local new_mtu=$1
  proto_installed wg || die "WireGuard 尚未安装."
  valid_wg_mtu "$new_mtu" || die "无效的 WireGuard MTU: ${new_mtu} (允许范围 1280-1500)."
  read_wg_server_meta
  wg_mtu=$new_mtu
  write_wg_server_meta
  wg_render_server_config
  wg_render_all_client_confs
  if [[ $SKIP_SYSTEMD != "1" ]] && proto_running wg; then
    systemctl restart "$(unit_name_for wg)"
  fi
  info "WireGuard MTU 已更新为 ${new_mtu}，并已同步所有客户端配置."
}

wg_list_peers() {
  proto_installed wg || die "WireGuard 尚未安装."
  read_wg_server_meta
  echo && echo -e "$(cn "WireGuard Peer 列表 (${wg_backend}, :${wg_port}/udp, MTU=${wg_mtu})：")"
  echo "————————————————————————————————————————————————————————————————————————————————"
  printf " %-16s %-16s %-22s %-44s %s\n" "Peer" "IPv4" "IPv6" "PublicKey" "ConfPath"
  echo "————————————————————————————————————————————————————————————————————————————————"
  local pname v6_col conf_path
  while IFS= read -r pname; do
    [[ -n $pname ]] || continue
    read_wg_peer_meta "$pname"
    v6_col="-"
    [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && v6_col="${peer_ipv6}/128"
    conf_path=$(wg_peer_client_path "$peer_name")
    printf " %-16s %-16s %-22s %-44s %s\n" "$peer_name" "${peer_ipv4}/32" "$v6_col" "$peer_pub" "$conf_path"
  done < <(wg_list_peer_names)
  echo "————————————————————————————————————————————————————————————————————————————————" && echo
}

view_wg_peer() {
  local target_peer=$1
  read_wg_server_meta
  read_wg_peer_meta "$target_peer"

  local ipv4 ipv6 host_ip tag node conf_file allowed_ips
  ipv4=$(get_ip4); ipv6=$(get_ip6); tag=$(node_tag)
  host_ip=$ipv4; [[ $host_ip == IPv4_Error ]] && host_ip=$ipv6
  [[ $host_ip == IPv6_Error || -z $host_ip ]] && host_ip="YOUR_SERVER_IP"
  node="${tag}-WG-${peer_name}"
  conf_file=$(wg_peer_client_path "$peer_name")
  wg_render_client_conf "$peer_name" "$host_ip"

  allowed_ips="0.0.0.0/0"
  [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && allowed_ips="0.0.0.0/0, ::/0"

  echo && echo -e "$(cn "WireGuard Peer 配置 [${peer_name}] (${wg_backend}, :${wg_port}/udp, MTU=${wg_mtu})：")"
  echo "————————————————————————————————————————"
  [[ $ipv4 != IPv4_Error ]] && echo -e " 地址 (IPv4)：$(gn "$ipv4")"
  [[ $ipv6 != IPv6_Error ]] && echo -e " 地址 (IPv6)：$(gn "$ipv6")"
  echo -e " 后端引擎 ：$(gn "$wg_backend")"
  echo -e " 监听端口 ：$(gn "${wg_port}/udp")"
  echo -e " 内网 IPv4：$(gn "${peer_ipv4}/32")"
  [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && echo -e " 内网 IPv6：$(gn "${peer_ipv6}/128")"
  echo -e " MTU      ：$(gn "$wg_mtu")"
  echo -e " 配置文件 ：$(gn "$conf_file")"
  echo "————————————————————————————————————————"
  echo -e "$(yn "1) 标准 WireGuard .conf (${conf_file})：")"
  cat "$conf_file"
  if command -v qrencode >/dev/null 2>&1; then
    echo
    echo -e "$(yn "终端二维码 (WireGuard App 扫码导入)：")"
    qrencode -t ansiutf8 < "$conf_file" || true
  else
    note "未安装 qrencode，跳过终端二维码输出 (可复制上方 .conf 导入)."
  fi
  echo "————————————————————————————————————————"
  echo -e "$(yn "2) Surge 配置：")"
  local surge_sec="wg-${peer_name}"
  cat <<EOF
[Proxy]
${node} = wireguard, section-name = ${surge_sec}

[WireGuard ${surge_sec}]
private-key = ${peer_priv}
self-ip = ${peer_ipv4}
EOF
  [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && echo "self-ip-v6 = ${peer_ipv6}"
  cat <<EOF
dns-server = 1.1.1.1, 8.8.8.8
mtu = ${wg_mtu}
peer = (public-key = ${wg_server_pub}, preshared-key = ${peer_psk}, allowed-ips = "${allowed_ips}", endpoint = $(uri_host "$host_ip"):${wg_port}, keepalive = 25)
EOF
  echo "————————————————————————————————————————"
  echo -e "$(yn "3) Clash (Mihomo) YAML：")"
  cat <<EOF
- name: "${node}"
  type: wireguard
  server: ${host_ip}
  port: ${wg_port}
  ip: ${peer_ipv4}
EOF
  [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]] && echo "  ipv6: ${peer_ipv6}"
  cat <<EOF
  private-key: "${peer_priv}"
  public-key: "${wg_server_pub}"
  pre-shared-key: "${peer_psk}"
  mtu: ${wg_mtu}
  udp: true
  remote-dns-resolve: true
  dns: [1.1.1.1, 8.8.8.8]
EOF
  echo "————————————————————————————————————————"
  echo -e "$(yn "4) Sing-box Endpoints JSON (v1.11+)：")"
  local sb_addr_json="\"${peer_ipv4}/32\"" sb_allowed_json="\"0.0.0.0/0\""
  if [[ $wg_has_ipv6 == "1" && -n $peer_ipv6 ]]; then
    sb_addr_json+=", \"${peer_ipv6}/128\""
    sb_allowed_json+=", \"::/0\""
  fi
  cat <<EOF
{
  "type": "wireguard",
  "tag": "${node}",
  "system": false,
  "mtu": ${wg_mtu},
  "address": [${sb_addr_json}],
  "private_key": "$(json_escape "$peer_priv")",
  "peers": [
    {
      "address": "$(json_escape "$host_ip")",
      "port": ${wg_port},
      "public_key": "$(json_escape "$wg_server_pub")",
      "pre_shared_key": "$(json_escape "$peer_psk")",
      "allowed_ips": [${sb_allowed_json}],
      "persistent_keepalive_interval": 25
    }
  ]
}
EOF
  echo "————————————————————————————————————————" && echo
}

view_wg() {
  proto_installed wg || die "WireGuard 尚未安装."
  local target_peer=${1:-} pname
  if [[ -n $target_peer ]]; then
    wg_peer_exists "$target_peer" || die "Peer '${target_peer}' 不存在."
    view_wg_peer "$target_peer"
    return 0
  fi
  wg_list_peers
  while IFS= read -r pname; do
    [[ -n $pname ]] || continue
    view_wg_peer "$pname"
  done < <(wg_list_peer_names)
}

# ==========================================================
# 卸载、服务控制、更新与状态查询
# ==========================================================
cleanup_shared_ss_binary_if_unused() {
  if ! proto_installed ss && ! proto_installed socks; then
    rm -f "$SS_BIN_SVC" "$SS_BIN_LEGACY" "$SS_BIN_SERVER" "$SS_BIN_LOCAL"
  fi
}

cleanup_shared_anytls_binary_if_unused() {
  if ! proto_installed anytls && ! wg_uses_anytls_binary; then
    rm -f "$ANYTLS_BIN"
  fi
}

uninstall_proto() {
  local proto=$1 unit unit_file
  case "$proto" in
    ss)
      unit=$(unit_name_for ss)
      unit_file=$(unit_path_for ss)
      if [[ $SKIP_SYSTEMD != "1" ]]; then
        systemctl disable --now "$unit" >/dev/null 2>&1 || true
      fi
      rm -f "$unit_file" "$SS_CFG"
      cleanup_shared_ss_binary_if_unused
      ;;
    socks)
      unit=$(unit_name_for socks)
      unit_file=$(unit_path_for socks)
      if [[ $SKIP_SYSTEMD != "1" ]]; then
        systemctl disable --now "$unit" >/dev/null 2>&1 || true
      fi
      rm -f "$unit_file" "$SOCKS_CFG" "$SOCKS_AUTH"
      cleanup_shared_ss_binary_if_unused
      ;;
    snell)
      unit=$(unit_name_for snell)
      unit_file=$(unit_path_for snell)
      if [[ $SKIP_SYSTEMD != "1" ]]; then
        systemctl disable --now "$unit" >/dev/null 2>&1 || true
      fi
      rm -f "$unit_file" "$SNELL_CFG" "$SNELL_META" "$SNELL_BIN"
      ;;
    anytls)
      unit=$(unit_name_for anytls)
      unit_file=$(unit_path_for anytls)
      if [[ $SKIP_SYSTEMD != "1" ]]; then
        systemctl disable --now "$unit" >/dev/null 2>&1 || true
      fi
      rm -f "$unit_file" "$ANYTLS_CFG" "$ANYTLS_CRT" "$ANYTLS_KEY" "$ANYTLS_META"
      cleanup_shared_anytls_binary_if_unused
      ;;
    wg)
      if [[ $SKIP_SYSTEMD != "1" ]]; then
        systemctl disable --now "$WG_KERNEL_UNIT_NAME" "$WG_USERSPACE_UNIT_NAME" >/dev/null 2>&1 || true
        rm -f "$WG_SYSCTL_FILE"
        command -v sysctl >/dev/null 2>&1 && sysctl --system >/dev/null 2>&1 || true
      fi
      rm -f "$WG_USERSPACE_UNIT" "$WG_KERNEL_CFG"
      rm -rf "$WG_DIR"
      [[ $WG_SYSCONFDIR != "/etc/wireguard" ]] && { rmdir "$WG_SYSCONFDIR" 2>/dev/null || true; }
      cleanup_shared_anytls_binary_if_unused
      ;;
    *)
      die "未知协议: ${proto}"
      ;;
  esac
  rmdir "$CFGDIR" 2>/dev/null || true
  if [[ $SKIP_SYSTEMD != "1" ]]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  info "已卸载 $(proto_display_name "$proto")."
}

uninstall_all() {
  local p
  for p in ss socks snell anytls; do
    if [[ $SKIP_SYSTEMD != "1" ]]; then
      systemctl disable --now "$(unit_name_for "$p")" >/dev/null 2>&1 || true
    fi
    rm -f "$(unit_path_for "$p")"
  done
  if [[ $SKIP_SYSTEMD != "1" ]]; then
    systemctl disable --now "$WG_KERNEL_UNIT_NAME" "$WG_USERSPACE_UNIT_NAME" >/dev/null 2>&1 || true
    rm -f "$WG_SYSCTL_FILE"
    command -v sysctl >/dev/null 2>&1 && sysctl --system >/dev/null 2>&1 || true
  fi
  rm -f "$WG_USERSPACE_UNIT" "$WG_KERNEL_CFG"
  [[ $WG_SYSCONFDIR != "/etc/wireguard" ]] && { rmdir "$WG_SYSCONFDIR" 2>/dev/null || true; }
  rm -f "$SS_BIN_SVC" "$SS_BIN_LEGACY" "$SS_BIN_SERVER" "$SS_BIN_LOCAL" "$SNELL_BIN" "$ANYTLS_BIN"
  rm -rf "$CFGDIR"
  if [[ $SKIP_SYSTEMD != "1" ]]; then
    systemctl daemon-reload >/dev/null 2>&1 || true
  fi
  info "已彻底卸载全部协议及配置."
}

svc_action_proto() {
  local action=$1 proto=$2 unit
  proto_installed "$proto" || { note "$(proto_display_name "$proto") 尚未安装，跳过."; return 0; }
  [[ $SKIP_SYSTEMD == "1" ]] && { note "SS_RUST_SKIP_SYSTEMD=1，跳过 systemctl ${action} $(unit_name_for "$proto")."; return 0; }
  unit=$(unit_name_for "$proto")
  systemctl "$action" "$unit"
  info "已执行: systemctl ${action} ${unit}"
}

svc_action_all() {
  local action=$1 p any=0
  for p in ss socks snell anytls wg; do
    if proto_installed "$p"; then
      any=1
      svc_action_proto "$action" "$p"
    fi
  done
  (( any == 1 )) || note "当前没有已安装的协议服务."
}

do_update_all() {
  local updated=0 snell_v
  if proto_installed ss || proto_installed socks; then
    download_ss_binary
    proto_installed ss && svc_action_proto restart ss
    proto_installed socks && svc_action_proto restart socks
    updated=1
  fi
  if proto_installed snell; then
    snell_v=$(detect_snell_version)
    download_snell_binary "$snell_v"
    svc_action_proto restart snell
    updated=1
  fi
  if proto_installed anytls || wg_uses_anytls_binary; then
    download_anytls_binary
    if proto_installed anytls; then
      "$ANYTLS_BIN" check -c "$ANYTLS_CFG" >/dev/null || die "更新后 AnyTLS 配置校验失败."
      svc_action_proto restart anytls
    fi
    if wg_uses_anytls_binary; then
      "$ANYTLS_BIN" check -c "$WG_SINGBOX_CFG" >/dev/null || die "更新后 WireGuard (sing-box) 配置校验失败."
      svc_action_proto restart wg
    fi
    updated=1
  elif proto_installed wg; then
    note "WireGuard 使用系统内核模块 (kernel)，由系统包管理维护."
  fi
  if (( updated == 0 )); then
    note "未发现需要通过本脚本更新二进制的已安装协议."
  else
    info "已更新所有已安装组件并重启服务，配置完整保留."
  fi
}

view_all() {
  local target=${1:-all} peer=${2:-} any=0
  case "$target" in
    ss) view_ss ;;
    socks) view_socks ;;
    snell) view_snell ;;
    anytls) view_anytls ;;
    wg) view_wg "$peer" ;;
    all)
      if proto_installed ss; then view_ss; any=1; fi
      if proto_installed socks; then view_socks; any=1; fi
      if proto_installed snell; then view_snell; any=1; fi
      if proto_installed anytls; then view_anytls; any=1; fi
      if proto_installed wg; then view_wg "$peer"; any=1; fi
      (( any == 1 )) || note "当前没有已安装的协议."
      ;;
    *)
      die "未知查看目标: ${target} (可选: ss|socks|snell|anytls|wg|all)"
      ;;
  esac
}

view_status() {
  local p port badge ver listen_ok
  echo && echo -e "$(cn "Multi-Protocol 服务状态与端口监听：")"
  echo "————————————————————————————————————————"
  for p in ss socks snell anytls wg; do
    badge=$(status_badge "$p")
    if proto_installed "$p"; then
      port=$(config_port_for "$p" || true)
      case "$p" in
        ss)
          read_ss_config
          ver=$("$SS_BIN_SVC" --version 2>/dev/null | head -n1 || echo "未知")
          echo -e " $(proto_display_name "$p"): [${badge}] | 端口: $(gn "${port:-?}") | 加密: ${ss_cipher} | ${ver}"
          ;;
        socks)
          read_socks_config
          ver=$("$SS_BIN_SVC" --version 2>/dev/null | head -n1 || echo "未知")
          echo -e " $(proto_display_name "$p"): [${badge}] | 端口: $(gn "${port:-?}") | 用户: ${socks_user} | ${ver}"
          ;;
        snell)
          read_snell_config
          ver=$("$SNELL_BIN" -v 2>&1 | head -n1 || echo "snell-server v${snell_ver}")
          echo -e " $(proto_display_name "$p"): [${badge}] | 端口: $(gn "${port:-?}") | 版本: v${snell_ver} | ${ver}"
          ;;
        anytls)
          read_anytls_config
          ver=$("$ANYTLS_BIN" version 2>/dev/null | head -n1 || echo "sing-box")
          echo -e " $(proto_display_name "$p"): [${badge}] | 端口: $(gn "${port:-?}") | SNI: ${anytls_sni} | ${ver}"
          ;;
        wg)
          read_wg_server_meta
          local pcount; pcount=$(wg_peer_count)
          if [[ $wg_backend == "kernel" ]]; then
            ver=$(wg --version 2>/dev/null | head -n1 || echo "wireguard-kernel")
          else
            ver=$("$ANYTLS_BIN" version 2>/dev/null | head -n1 || echo "sing-box")
          fi
          echo -e " $(proto_display_name "$p"): [${badge}] | 端口: $(gn "${port:-?}/udp") | 引擎: ${wg_backend} | Peers: ${pcount} | ${ver}"
          ;;
      esac
      if [[ $SKIP_SYSTEMD != "1" && -n $port ]]; then
        listen_ok=0
        if [[ $p == "wg" ]]; then
          wg_port_listening "$port" && listen_ok=1
        else
          port_in_use_by_system "$port" && listen_ok=1
        fi
        if (( listen_ok == 0 )); then
          note "   警告: 端口 ${port} 当前未监听!"
        fi
      fi
    else
      echo -e " $(proto_display_name "$p"): [${badge}]"
    fi
  done
  echo "————————————————————————————————————————" && echo
}

update_sh() {
  local tmp
  tmp=$(mktemp)
  curl -fsSL --retry 3 -o "$tmp" "$SELF_URL" || { rm -f "$tmp"; die '脚本更新失败.'; }
  bash -n "$tmp" || { rm -f "$tmp"; die '脚本语法校验失败.'; }
  chmod 0755 "$tmp"
  mv -f "$tmp" "$0"
  info "脚本已更新到最新版，请重新运行生效."
  exit 0
}

# ==========================================================
# 交互式向导 (xOS 风格)
# ==========================================================
prompt_port_for() {
  local proto=$1 def msg
  def=$(default_port_for "$proto")
  if ! port_conflict_reason "$def" "$proto" >/dev/null 2>&1; then
    def=$(random_free_port "$proto")
  fi
  while true; do
    echo -e "请输入 $(proto_display_name "$proto") 监听端口 [1-65535]"
    read -r -e -p "(默认：${def})：" input_port
    [[ -z $input_port ]] && input_port=$def
    if msg=$(port_conflict_reason "$input_port" "$proto"); then
      echo && hr && echo -e " 端口：$(gn "$input_port")" && hr && echo
      return 0
    fi
    echo -e "${RED}${msg}${RESET}"
  done
}

prompt_ss_cipher() {
  while true; do
    hr
    echo -e "请选择 Shadowsocks 加密方式："
    echo -e " $(gn "1.") aes-128-gcm"
    echo -e " $(gn "2.") aes-256-gcm $(gn "(默认/推荐)")"
    echo -e " $(gn "3.") chacha20-ietf-poly1305"
    echo -e " $(gn "4.") 2022-blake3-aes-128-gcm $(yn "(16字节 Base64)")"
    echo -e " $(gn "5.") 2022-blake3-aes-256-gcm $(yn "(32字节 Base64)")"
    echo -e " $(gn "6.") 2022-blake3-chacha20-poly1305 $(yn "(32字节 Base64)")"
    hr
    read -r -e -p "(默认：2. aes-256-gcm)：" input_cipher
    [[ -z $input_cipher ]] && input_cipher="2"
    local m
    if m=$(method_by_num "$input_cipher"); [[ -n $m ]]; then
      input_cipher=$m
    fi
    if valid_method "$input_cipher"; then
      echo && hr && echo -e " 加密：$(gn "$input_cipher")" && hr && echo
      return 0
    fi
    echo "输入错误，请输入 1-6 或完整加密名称。"
  done
}

prompt_ss_password() {
  local cipher=$1 bytes
  while true; do
    echo -e "请输入 Shadowsocks 密码"
    if [[ $cipher == 2022-* ]]; then
      bytes=$(ss2022_key_bytes "$cipher")
      note "当前 ${cipher} 须为标准 Base64 (${bytes} 字节，保留 '=' 填充；留空自动生成)"
    fi
    read -r -e -p "(默认：随机生成)：" input_pass
    if [[ -z $input_pass ]]; then
      ensure_ss_binary
      input_pass=$(gen_ss_password "$cipher")
      echo && hr && echo -e " 密码：$(gn "$input_pass")" && hr && echo
      return 0
    fi
    if ss_password_ok "$cipher" "$input_pass"; then
      echo && hr && echo -e " 密码：$(gn "$input_pass")" && hr && echo
      return 0
    fi
    echo -e "${RED}密码格式与 ${cipher} 不兼容，请重试。${RESET}"
  done
}

prompt_ss_tfo() {
  hr
  echo -e "是否开启 TCP Fast Open ？"
  echo -e " $(gn "1.") 开启  $(gn "2.") 关闭"
  hr
  read -r -e -p "(默认：1. 开启)：" input_tfo
  [[ -z $input_tfo ]] && input_tfo="1"
  if [[ $input_tfo == "1" ]]; then
    input_tfo=true
  else
    input_tfo=false
  fi
  echo && hr && echo -e " TFO 状态：$(gn "$input_tfo")" && hr && echo
}

wizard_install_ss() {
  prompt_port_for ss
  prompt_ss_cipher
  prompt_ss_password "$input_cipher"
  prompt_ss_tfo
  install_ss_core "$input_port" "$input_cipher" "$input_pass" "$input_tfo"
  view_ss
}

prompt_socks_creds() {
  while true; do
    echo -e "请输入 SOCKS5 用户名 (RFC 1929 强制认证，留空自动生成 10 位随机用户名)"
    read -r -e -p "(默认：随机生成)：" input_socks_user
    [[ -z $input_socks_user ]] && input_socks_user=$(gen_socks_username)
    if validate_safe_credential "$input_socks_user" "SOCKS5 用户名" && (( ${#input_socks_user} <= 255 )); then
      break
    fi
  done
  while true; do
    echo -e "请输入 SOCKS5 密码 (留空自动生成 16 位强随机密码)"
    read -r -e -p "(默认：随机生成)：" input_socks_pass
    [[ -z $input_socks_pass ]] && input_socks_pass=$(gen_socks_password)
    if validate_safe_credential "$input_socks_pass" "SOCKS5 密码" && (( ${#input_socks_pass} <= 255 )); then
      break
    fi
  done
  echo && hr
  echo -e " 用户名：$(gn "$input_socks_user")"
  echo -e " 密码  ：$(gn "$input_socks_pass")"
  hr && echo
}

wizard_install_socks() {
  prompt_port_for socks
  prompt_socks_creds
  install_socks_core "$input_port" "$input_socks_user" "$input_socks_pass"
  view_socks
}

prompt_snell_version() {
  while true; do
    hr
    echo -e "请选择 Snell 服务端版本："
    echo -e " $(gn "1.") Snell v6 (${SNELL_V6_VER}) $(gn "(默认/推荐)")"
    echo -e " $(gn "2.") Snell v5 (${SNELL_V5_VER}) $(yn "(兼容 Surge 5)")"
    hr
    read -r -e -p "(默认：1. v6)：" v_choice
    case "${v_choice:-1}" in
      1|6|v6) input_snell_ver="6"; return 0 ;;
      2|5|v5) input_snell_ver="5"; return 0 ;;
      *) echo "输入错误，请输入 1 或 2。" ;;
    esac
  done
}

prompt_snell_psk() {
  while true; do
    echo -e "请输入 Snell PSK 密钥 (12-255 字符，留空自动生成 32 位随机密钥)"
    read -r -e -p "(默认：随机生成)：" input_snell_psk
    [[ -z $input_snell_psk ]] && input_snell_psk=$(gen_snell_psk)
    if snell_psk_ok "$input_snell_psk"; then
      echo && hr && echo -e " PSK：$(gn "$input_snell_psk")" && hr && echo
      return 0
    fi
  done
}

wizard_install_snell() {
  prompt_snell_version
  prompt_port_for snell
  prompt_snell_psk
  install_snell_core "$input_port" "$input_snell_psk" "$input_snell_ver"
  view_snell
}

prompt_anytls_password() {
  while true; do
    echo -e "请输入 AnyTLS 密码 (留空自动生成 20 位随机密码)"
    read -r -e -p "(默认：随机生成)：" input_anytls_pass
    [[ -z $input_anytls_pass ]] && input_anytls_pass=$(gen_anytls_password)
    if validate_safe_credential "$input_anytls_pass" "AnyTLS 密码"; then
      echo && hr && echo -e " 密码：$(gn "$input_anytls_pass")" && hr && echo
      return 0
    fi
  done
}

prompt_anytls_sni_and_cert() {
  while true; do
    echo -e "请输入 AnyTLS 伪装域名 / SNI"
    read -r -e -p "(默认：www.bing.com)：" input_anytls_sni
    [[ -z $input_anytls_sni ]] && input_anytls_sni="www.bing.com"
    if valid_sni "$input_anytls_sni"; then
      break
    fi
    echo -e "${RED}无效域名，请重新输入。${RESET}"
  done
  hr
  echo -e "请选择 TLS 证书模式："
  echo -e " $(gn "1.") 自动生成 10 年自签 ECDSA 证书 $(gn "(默认/无需域名)")"
  echo -e " $(gn "2.") 指定已有证书与私钥文件路径"
  hr
  read -r -e -p "(默认：1. 自动自签)：" cert_choice
  if [[ ${cert_choice:-1} == "2" ]]; then
    input_anytls_cert_mode="custom"
    while true; do
      read -r -e -p "请输入证书文件完整路径 (.crt/.pem)：" input_anytls_crt
      [[ -r $input_anytls_crt ]] && break
      echo -e "${RED}文件不存在或不可读。${RESET}"
    done
    while true; do
      read -r -e -p "请输入私钥文件完整路径 (.key)：" input_anytls_key
      [[ -r $input_anytls_key ]] && break
      echo -e "${RED}文件不存在或不可读。${RESET}"
    done
  else
    input_anytls_cert_mode="self-signed"
    input_anytls_crt="$ANYTLS_CRT"
    input_anytls_key="$ANYTLS_KEY"
  fi
}

wizard_install_anytls() {
  prompt_port_for anytls
  prompt_anytls_password
  prompt_anytls_sni_and_cert
  install_anytls_core "$input_port" "$input_anytls_pass" "$input_anytls_sni" "$input_anytls_cert_mode" "$input_anytls_crt" "$input_anytls_key"
  view_anytls
}

prompt_wg_peer_name() {
  local def=${1:-peer1}
  while true; do
    echo -e "请输入初始设备 / Peer 名称 (1-32 位字母、数字、_ 或 -)"
    read -r -e -p "(默认：${def})：" input_wg_peer
    [[ -z $input_wg_peer ]] && input_wg_peer=$def
    if valid_wg_peer_name "$input_wg_peer"; then
      echo && hr && echo -e " Peer 名称：$(gn "$input_wg_peer")" && hr && echo
      return 0
    fi
    echo -e "${RED}Peer 名称格式无效，仅支持 1-32 位字母、数字、下划线或短横线。${RESET}"
  done
}

prompt_wg_mtu() {
  local def=${1:-$WG_DEFAULT_MTU}
  while true; do
    echo -e "请输入 WireGuard MTU [1280-1500]"
    read -r -e -p "(默认：${def})：" input_wg_mtu
    [[ -z $input_wg_mtu ]] && input_wg_mtu=$def
    if valid_wg_mtu "$input_wg_mtu"; then
      echo && hr && echo -e " MTU：$(gn "$input_wg_mtu")" && hr && echo
      return 0
    fi
    echo -e "${RED}MTU 必须是 1280-1500 的整数。${RESET}"
  done
}

wizard_install_wg() {
  prompt_port_for wg
  prompt_wg_peer_name peer1
  install_wg_core "$input_port" "$input_wg_peer" "$WG_DEFAULT_MTU"
  view_wg
}

wg_manage_menu() {
  proto_installed wg || { echo -e "${RED}WireGuard 尚未安装。${RESET}"; return 1; }
  while true; do
    read_wg_server_meta
    local pcount
    pcount=$(wg_peer_count)
    echo && hr
    echo -e " WireGuard 多设备与参数管理 (${wg_backend}, :${wg_port}/udp, MTU=${wg_mtu}, 设备数=${pcount})"
    hr
    echo -e " $(gn "1.") 新增设备 Peer (自动分配下一空闲内网 IP)"
    echo -e " $(gn "2.") 查看设备列表与配置 / 二维码"
    echo -e " $(gn "3.") 删除 / 吊销设备 Peer"
    echo -e " $(gn "4.") 修改监听端口 (${wg_port}/udp)"
    echo -e " $(gn "5.") 修改 MTU (${wg_mtu})"
    echo -e " $(gn "0.") 返回"
    hr
    read -r -e -p "请输入选项 [0-5]：" wch
    case "${wch:-0}" in
      1)
        local def_name
        def_name=$(wg_next_auto_peer_name)
        read -r -e -p "请输入新设备名称 (默认：${def_name})：" new_peer
        [[ -z $new_peer ]] && new_peer=$def_name
        if ! valid_wg_peer_name "$new_peer"; then
          echo -e "${RED}Peer 名称格式无效，仅支持 1-32 位字母、数字、下划线或短横线。${RESET}"
        elif wg_peer_exists "$new_peer"; then
          echo -e "${RED}Peer '${new_peer}' 已存在。${RESET}"
        else
          wg_add_peer_core "$new_peer"
          view_wg_peer "$new_peer"
        fi
        ;;
      2)
        wg_list_peers
        read -r -e -p "输入要查看详情/二维码的 Peer 名称 (回车查看全部)：" vp
        if [[ -z $vp ]]; then
          view_wg
        elif wg_peer_exists "$vp"; then
          view_wg_peer "$vp"
        else
          echo -e "${RED}Peer '${vp}' 不存在。${RESET}"
        fi
        ;;
      3)
        wg_list_peers
        read -r -e -p "请输入要删除吊销的 Peer 名称 (留空取消)：" dp
        if [[ -n $dp ]]; then
          if ! valid_wg_peer_name "$dp" || ! wg_peer_exists "$dp"; then
            echo -e "${RED}Peer '${dp}' 不存在或名称无效。${RESET}"
          elif (( $(wg_peer_count) <= 1 )); then
            echo -e "${RED}不能删除最后一个 Peer '${dp}'；请先新增其他 Peer 或卸载 WireGuard。${RESET}"
          else
            wg_del_peer_core "$dp"
          fi
        fi
        ;;
      4)
        prompt_port_for wg
        wg_update_port "$input_port"
        ;;
      5)
        prompt_wg_mtu "$wg_mtu"
        wg_update_mtu "$input_wg_mtu"
        ;;
      0) return 0 ;;
      *) echo "输入错误，请输入 0-5。" ;;
    esac
  done
}

wizard_install_all() {
  info "开始一键安装全部 5 个隔离协议..."
  wizard_install_ss
  wizard_install_socks
  wizard_install_snell
  wizard_install_anytls
  wizard_install_wg
  info "全部 5 个协议部署完成！"
}

select_proto_menu() {
  local prompt_title=$1 include_all=${2:-1}
  SELECTED_PROTO=""
  echo && hr && echo -e "$prompt_title"
  echo -e " $(gn "1.") Shadowsocks / SS2022"
  echo -e " $(gn "2.") SOCKS5"
  echo -e " $(gn "3.") Snell"
  echo -e " $(gn "4.") AnyTLS"
  echo -e " $(gn "5.") WireGuard"
  [[ $include_all == "1" ]] && echo -e " $(gn "6.") 全部已安装协议"
  hr
  read -r -e -p "(默认：取消)：" sel
  case "${sel:-}" in
    1) SELECTED_PROTO='ss' ;;
    2) SELECTED_PROTO='socks' ;;
    3) SELECTED_PROTO='snell' ;;
    4) SELECTED_PROTO='anytls' ;;
    5) SELECTED_PROTO='wg' ;;
    6) [[ $include_all == "1" ]] && SELECTED_PROTO='all' || SELECTED_PROTO='' ;;
    *) SELECTED_PROTO='' ;;
  esac
}

config_menu() {
  local target
  select_proto_menu "请选择要修改配置的协议：" 0
  target=$SELECTED_PROTO
  [[ -n $target ]] || { echo "已取消..."; return 0; }
  proto_installed "$target" || { echo -e "${RED}$(proto_display_name "$target") 尚未安装。${RESET}"; return 1; }
  case "$target" in
    ss)
      read_ss_config
      echo && hr
      echo -e " $(gn "1.") 修改 端口 (${ss_port})"
      echo -e " $(gn "2.") 修改 加密 (${ss_cipher})"
      echo -e " $(gn "3.") 修改 密码"
      echo -e " $(gn "4.") 修改 TFO (${ss_tfo})"
      echo -e " $(gn "5.") 修改 全部配置"
      hr
      read -r -e -p "(默认：取消)：" ch
      case "${ch:-}" in
        1) prompt_port_for ss; install_ss_core "$input_port" "$ss_cipher" "$ss_password" "$ss_tfo" ;;
        2) prompt_ss_cipher
           if ! ss_password_ok "$input_cipher" "$ss_password"; then
             note "原密码与 ${input_cipher} 不兼容，需重新设置密码。"
             prompt_ss_password "$input_cipher"
             ss_password=$input_pass
           fi
           install_ss_core "$ss_port" "$input_cipher" "$ss_password" "$ss_tfo" ;;
        3) prompt_ss_password "$ss_cipher"; install_ss_core "$ss_port" "$ss_cipher" "$input_pass" "$ss_tfo" ;;
        4) prompt_ss_tfo; install_ss_core "$ss_port" "$ss_cipher" "$ss_password" "$input_tfo" ;;
        5) wizard_install_ss ;;
        *) echo "已取消..." ;;
      esac
      ;;
    socks)
      read_socks_config
      echo && hr
      echo -e " $(gn "1.") 修改 端口 (${socks_port})"
      echo -e " $(gn "2.") 修改 用户名/密码"
      echo -e " $(gn "3.") 修改 全部配置"
      hr
      read -r -e -p "(默认：取消)：" ch
      case "${ch:-}" in
        1) prompt_port_for socks; install_socks_core "$input_port" "$socks_user" "$socks_pass" ;;
        2) prompt_socks_creds; install_socks_core "$socks_port" "$input_socks_user" "$input_socks_pass" ;;
        3) wizard_install_socks ;;
        *) echo "已取消..." ;;
      esac
      ;;
    snell)
      read_snell_config
      echo && hr
      echo -e " $(gn "1.") 修改 端口 (${snell_port})"
      echo -e " $(gn "2.") 修改 PSK"
      echo -e " $(gn "3.") 切换 Snell 版本 (当前 v${snell_ver})"
      echo -e " $(gn "4.") 修改 全部配置"
      hr
      read -r -e -p "(默认：取消)：" ch
      case "${ch:-}" in
        1) prompt_port_for snell; install_snell_core "$input_port" "$snell_psk" "$snell_ver" ;;
        2) prompt_snell_psk; install_snell_core "$snell_port" "$input_snell_psk" "$snell_ver" ;;
        3) prompt_snell_version; install_snell_core "$snell_port" "$snell_psk" "$input_snell_ver" ;;
        4) wizard_install_snell ;;
        *) echo "已取消..." ;;
      esac
      ;;
    anytls)
      read_anytls_config
      echo && hr
      echo -e " $(gn "1.") 修改 端口 (${anytls_port})"
      echo -e " $(gn "2.") 修改 密码"
      echo -e " $(gn "3.") 修改 SNI 与 TLS 证书 (${anytls_sni} / ${anytls_cert_mode})"
      echo -e " $(gn "4.") 修改 全部配置"
      hr
      read -r -e -p "(默认：取消)：" ch
      case "${ch:-}" in
        1) prompt_port_for anytls; install_anytls_core "$input_port" "$anytls_pass" "$anytls_sni" "$anytls_cert_mode" "$anytls_crt" "$anytls_key" ;;
        2) prompt_anytls_password; install_anytls_core "$anytls_port" "$input_anytls_pass" "$anytls_sni" "$anytls_cert_mode" "$anytls_crt" "$anytls_key" ;;
        3) prompt_anytls_sni_and_cert; install_anytls_core "$anytls_port" "$anytls_pass" "$input_anytls_sni" "$input_anytls_cert_mode" "$input_anytls_crt" "$input_anytls_key" ;;
        4) wizard_install_anytls ;;
        *) echo "已取消..." ;;
      esac
      ;;
    wg)
      read_wg_server_meta
      echo && hr
      echo -e " $(gn "1.") 修改 监听端口 (${wg_port}/udp)"
      echo -e " $(gn "2.") 修改 MTU (${wg_mtu})"
      echo -e " $(gn "3.") 多设备 Peer 管理 (新增 / 查看 / 删除)"
      echo -e " $(gn "4.") 重新部署 WireGuard"
      hr
      read -r -e -p "(默认：取消)：" ch
      case "${ch:-}" in
        1) prompt_port_for wg; wg_update_port "$input_port" ;;
        2) prompt_wg_mtu "$wg_mtu"; wg_update_mtu "$input_wg_mtu" ;;
        3) wg_manage_menu ;;
        4) wizard_install_wg ;;
        *) echo "已取消..." ;;
      esac
      ;;
  esac
}

menu_uninstall() {
  local target
  select_proto_menu "请选择要卸载的协议：" 1
  target=$SELECTED_PROTO
  [[ -n $target ]] || { echo "已取消..."; return 0; }
  if [[ $target == "all" ]]; then
    uninstall_all
  else
    uninstall_proto "$target"
  fi
}

menu_svc() {
  local action=$1 target
  select_proto_menu "请选择要 ${action} 的服务：" 1
  target=$SELECTED_PROTO
  [[ -n $target ]] || { echo "已取消..."; return 0; }
  if [[ $target == "all" ]]; then
    svc_action_all "$action"
  else
    svc_action_proto "$action" "$target"
  fi
}

menu_view() {
  local target
  select_proto_menu "请选择要查看配置的协议：" 1
  target=$SELECTED_PROTO
  [[ -n $target ]] || { echo "已取消..."; return 0; }
  view_all "$target"
}

banner_detail() {
  local p=$1 port
  if ! proto_installed "$p"; then
    return 0
  fi
  port=$(config_port_for "$p" || true)
  case "$p" in
    ss)
      local c; c=$(json_read_str "$SS_CFG" '.method // empty' 'method')
      printf ' (%s:%s)' "${port:-?}" "${c:-?}"
      ;;
    socks)
      printf ' (:%s RFC1929)' "${port:-?}"
      ;;
    snell)
      local v; v=$(detect_snell_version)
      printf ' (:%s v%s)' "${port:-?}" "$v"
      ;;
    anytls)
      local s; s=$(json_read_str "$ANYTLS_CFG" '.inbounds[0].tls.server_name // empty' 'server_name')
      printf ' (:%s %s)' "${port:-?}" "${s:-?}"
      ;;
    wg)
      local b cnt
      b=$(wg_installed_backend)
      cnt=$(wg_peer_count)
      printf ' (%s :%s/udp peers:%s)' "${b:-?}" "${port:-?}" "${cnt:-0}"
      ;;
  esac
}

start_menu() {
  while true; do
    echo -e "$(yn " Multi-Protocol 代理一键管理脚本") $(rn "[v${SH_VER}]")

==================状态==================
 Shadowsocks / SS2022 : [$(status_badge ss)]$(banner_detail ss)
 SOCKS5 (强制认证)    : [$(status_badge socks)]$(banner_detail socks)
 Snell                : [$(status_badge snell)]$(banner_detail snell)
 AnyTLS               : [$(status_badge anytls)]$(banner_detail anytls)
 WireGuard (双引擎)   : [$(status_badge wg)]$(banner_detail wg)
========================================
 $(gn " 0.") 更新脚本
==================安装==================
 $(gn " 1.") 安装 Shadowsocks / SS2022
 $(gn " 2.") 安装 SOCKS5 (强制用户名密码认证)
 $(gn " 3.") 安装 Snell (默认 v6，可选 v5)
 $(gn " 4.") 安装 AnyTLS (sing-box 内核)
 $(gn " 5.") 安装 WireGuard (自动内核优先 + 静态回退)
 $(gn " 6.") 一键安装全部 5 协议
==================管理==================
 $(gn " 7.") 更新已安装组件内核
 $(gn " 8.") 卸载协议 (单个或全部)
 $(gn " 9.") 启动服务 (单个或全部)
 $(gn "10.") 停止服务 (单个或全部)
 $(gn "11.") 重启服务 (单个或全部)
 $(gn "12.") 修改配置 (按协议)
 $(gn "13.") 查看配置与客户端分享链接
 $(gn "14.") 查看运行状态与监听端口
 $(gn "15.") WireGuard 多设备 Peer 管理
========================================
 $(gn "00.") 退出脚本
========================================" && echo
    read -r -e -p " 请输入数字 [0-15] (退出输入 00)：" num
    case "$num" in
      0) update_sh ;;
      1) wizard_install_ss ;;
      2) wizard_install_socks ;;
      3) wizard_install_snell ;;
      4) wizard_install_anytls ;;
      5) wizard_install_wg ;;
      6) wizard_install_all ;;
      7) do_update_all ;;
      8) menu_uninstall ;;
      9) menu_svc start ;;
      10) menu_svc stop ;;
      11) menu_svc restart ;;
      12) config_menu ;;
      13) menu_view ;;
      14) view_status ;;
      15) wg_manage_menu ;;
      00) exit 0 ;;
      *) echo "请输入正确数字 [0-15] (退出输入 00)" ;;
    esac
    echo && echo -n " 按回车键返回主菜单..." && read -r
    clear 2>/dev/null || true
  done
}

# ==========================================================
# 帮助与非交互 CLI 入口
# ==========================================================
show_help() {
  cat <<EOF
ss-rust.sh v${SH_VER} - 多协议代理一键管理脚本 (SS/SS2022, SOCKS5, Snell, AnyTLS, WireGuard)

用法:
  ./ss-rust.sh                              交互式主菜单
  ./ss-rust.sh <port> [method] [password]   兼容旧版：非交互安装 Shadowsocks (默认 aes-256-gcm)
  ./ss-rust.sh ss [port] [method] [password]
                                            非交互安装 Shadowsocks / SS2022
  ./ss-rust.sh socks [port] [user] [pass]   非交互安装 SOCKS5 (强制 RFC 1929 认证；省略账密自动生成)
  ./ss-rust.sh snell [port] [psk] [version] 非交互安装 Snell (version: 6 或 5，默认 6)
  ./ss-rust.sh anytls [port] [pass] [sni]   非交互安装 AnyTLS (默认 10 年自签证书，SNI 默认 www.bing.com)
  ./ss-rust.sh wg [port] [peer_name] [mtu]  非交互安装 WireGuard (默认端口 51820/udp, peer1, MTU 1280)
  ./ss-rust.sh wg-add [peer_name]           新增 WireGuard Peer (省略名称自动编号 peer2/peer3...) 并打印配置
  ./ss-rust.sh wg-del <peer_name>           删除并吊销指定 WireGuard Peer (至少保留 1 个)
  ./ss-rust.sh wg-list                      列出所有 WireGuard Peers 及内网 IP / .conf 路径
  ./ss-rust.sh view [ss|socks|snell|anytls|wg|all] [peer_name]
                                            查看已安装配置与分享链接 (默认 all)
  ./ss-rust.sh status                       查看所有协议运行状态与监听端口
  ./ss-rust.sh uninstall [ss|socks|snell|anytls|wg|all]
                                            卸载指定或全部协议 (默认 all)
  ./ss-rust.sh -h | --help | help           显示此帮助

Shadowsocks 支持加密 (6 种):
  aes-128-gcm, aes-256-gcm (默认), chacha20-ietf-poly1305,
  2022-blake3-aes-128-gcm, 2022-blake3-aes-256-gcm, 2022-blake3-chacha20-poly1305

沙箱与 WireGuard 环境变量:
  SS_RUST_CFGDIR, SS_RUST_BINDIR, SS_RUST_UNITDIR,
  SS_RUST_SKIP_SYSTEMD=1, SS_RUST_SKIP_FIREWALL=1,
  SS_RUST_PUBLIC_IPV4, SS_RUST_PUBLIC_IPV6,
  SS_RUST_WG_BACKEND (auto|kernel|userspace), SS_RUST_WG_SYSCONFDIR
EOF
}

require_root_or_sandbox() {
  if [[ $EUID -eq 0 ]]; then
    return 0
  fi
  if [[ $SKIP_SYSTEMD == "1" && $SKIP_FIREWALL == "1" \
     && $CFGDIR != "/etc/ss-rust" && $BINDIR != "/usr/local/bin" && $UNITDIR != "/etc/systemd/system" ]]; then
    return 0
  fi
  die '请以 root 运行.'
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    -h|--help|help)
      show_help
      exit 0
      ;;
  esac
fi

require_root_or_sandbox

if [[ $# -gt 0 ]]; then
  cmd=$1
  shift
  case "$cmd" in
    ss)
      ss_port=$(choose_cli_port ss "${1:-}")
      ss_cipher=${2:-aes-256-gcm}
      ss_pass=${3:-}
      install_ss_core "$ss_port" "$ss_cipher" "$ss_pass" true
      view_ss
      ;;
    socks)
      sk_port=$(choose_cli_port socks "${1:-}")
      install_socks_core "$sk_port" "${2:-}" "${3:-}"
      view_socks
      ;;
    snell)
      sn_port=$(choose_cli_port snell "${1:-}")
      install_snell_core "$sn_port" "${2:-}" "${3:-6}"
      view_snell
      ;;
    anytls)
      an_port=$(choose_cli_port anytls "${1:-}")
      install_anytls_core "$an_port" "${2:-}" "${3:-www.bing.com}"
      view_anytls
      ;;
    wg)
      wg_cli_port=$(choose_cli_port wg "${1:-}")
      wg_cli_peer=${2:-}
      wg_cli_mtu=${3:-$WG_DEFAULT_MTU}
      install_wg_core "$wg_cli_port" "${wg_cli_peer:-peer1}" "$wg_cli_mtu"
      if [[ -n $wg_cli_peer ]] && wg_peer_exists "$wg_cli_peer"; then
        view_wg "$wg_cli_peer"
      else
        view_wg
      fi
      ;;
    wg-add)
      wg_add_peer_core "${1:-}"
      view_wg_peer "$WG_LAST_ADDED_PEER"
      ;;
    wg-del)
      wg_del_peer_core "${1:-}"
      ;;
    wg-list)
      wg_list_peers
      ;;
    view)
      view_all "${1:-all}" "${2:-}"
      ;;
    status)
      view_status
      ;;
    uninstall)
      case "${1:-all}" in
        ss|socks|snell|anytls|wg) uninstall_proto "$1" ;;
        all) uninstall_all ;;
        *) die "未知卸载目标: ${1} (可选: ss|socks|snell|anytls|wg|all)" ;;
      esac
      ;;
    *)
      if [[ $cmd =~ ^[0-9]+$ ]]; then
        ss_port=$(choose_cli_port ss "$cmd")
        ss_cipher=${1:-aes-256-gcm}
        ss_pass=${2:-}
        install_ss_core "$ss_port" "$ss_cipher" "$ss_pass" true
        view_ss
      else
        echo -e "${RED}未知命令或参数: ${cmd}${RESET}" >&2
        show_help >&2
        exit 1
      fi
      ;;
  esac
else
  start_menu
fi

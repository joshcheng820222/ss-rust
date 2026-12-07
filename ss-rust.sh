#!/usr/bin/env bash
# ss-rust.sh - 多协议代理一键管理脚本 (Shadowsocks/SS2022, SOCKS5, Snell v6/v5, AnyTLS)
# 基于 musl / 静态编译二进制，兼容各类 Debian / Ubuntu 发行版，无需高版本 glibc。
set -euo pipefail

SH_VER="2.0.0"
SELF_URL="https://raw.githubusercontent.com/joshcheng820222/ss-rust/master/ss-rust.sh"

# ---------- 可通过环境变量覆盖，便于沙箱化自动化测试 ----------
CFGDIR="${SS_RUST_CFGDIR:-/etc/ss-rust}"
BINDIR="${SS_RUST_BINDIR:-/usr/local/bin}"
UNITDIR="${SS_RUST_UNITDIR:-/etc/systemd/system}"
SKIP_SYSTEMD="${SS_RUST_SKIP_SYSTEMD:-0}"
SKIP_FIREWALL="${SS_RUST_SKIP_FIREWALL:-0}"
PUBLIC_IPV4_OVERRIDE="${SS_RUST_PUBLIC_IPV4:-}"
PUBLIC_IPV6_OVERRIDE="${SS_RUST_PUBLIC_IPV6:-}"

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
  esac
}

default_port_for() {
  case "$1" in
    ss) printf '2525' ;;
    socks) printf '10808' ;;
    snell) printf '6160' ;;
    anytls) printf '8443' ;;
  esac
}

proto_display_name() {
  case "$1" in
    ss) printf 'Shadowsocks / SS2022' ;;
    socks) printf 'SOCKS5' ;;
    snell) printf 'Snell' ;;
    anytls) printf 'AnyTLS' ;;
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

port_conflict_reason() {
  local port=$1 self_proto=${2:-} p p_port own_port=""
  if ! valid_port "$port"; then
    echo "端口必须是 1-65535 的整数."
    return 1
  fi
  for p in ss socks snell anytls; do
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
unit_name_for() {
  case "$1" in
    ss) printf '%s' "$SS_UNIT_NAME" ;;
    socks) printf '%s' "$SOCKS_UNIT_NAME" ;;
    snell) printf '%s' "$SNELL_UNIT_NAME" ;;
    anytls) printf '%s' "$ANYTLS_UNIT_NAME" ;;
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
    ufw allow "$p/tcp" >/dev/null 2>&1 || true
    [[ $mode == tcp_udp ]] && ufw allow "$p/udp" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$p/tcp" >/dev/null 2>&1 || true
    [[ $mode == tcp_udp ]] && firewall-cmd --permanent --add-port="$p/udp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  else
    local label="TCP"
    [[ $mode == tcp_udp ]] && label="TCP+UDP"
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
  local proto=$1 port=$2 unit i
  if [[ $SKIP_SYSTEMD == "1" ]]; then
    return 0
  fi
  unit=$(unit_name_for "$proto")
  systemctl daemon-reload
  systemctl enable --now "$unit" >/dev/null 2>&1 || systemctl enable "$unit" >/dev/null 2>&1 || true
  systemctl restart "$unit"
  for ((i = 0; i < 10; i++)); do
    if proto_running "$proto" && port_in_use_by_system "$port"; then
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
# 卸载、服务控制、更新与状态查询
# ==========================================================
cleanup_shared_ss_binary_if_unused() {
  if ! proto_installed ss && ! proto_installed socks; then
    rm -f "$SS_BIN_SVC" "$SS_BIN_LEGACY" "$SS_BIN_SERVER" "$SS_BIN_LOCAL"
  fi
}

uninstall_proto() {
  local proto=$1 unit unit_file
  unit=$(unit_name_for "$proto")
  unit_file=$(unit_path_for "$proto")
  if [[ $SKIP_SYSTEMD != "1" ]]; then
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
  fi
  rm -f "$unit_file"
  case "$proto" in
    ss)
      rm -f "$SS_CFG"
      cleanup_shared_ss_binary_if_unused
      ;;
    socks)
      rm -f "$SOCKS_CFG" "$SOCKS_AUTH"
      cleanup_shared_ss_binary_if_unused
      ;;
    snell)
      rm -f "$SNELL_CFG" "$SNELL_META" "$SNELL_BIN"
      ;;
    anytls)
      rm -f "$ANYTLS_CFG" "$ANYTLS_CRT" "$ANYTLS_KEY" "$ANYTLS_META" "$ANYTLS_BIN"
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
  for p in ss socks snell anytls; do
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
  if proto_installed anytls; then
    download_anytls_binary
    "$ANYTLS_BIN" check -c "$ANYTLS_CFG" >/dev/null || die "更新后 AnyTLS 配置校验失败."
    svc_action_proto restart anytls
    updated=1
  fi
  if (( updated == 0 )); then
    note "未发现任何已安装的协议."
  else
    info "已更新所有已安装组件并重启服务，配置完整保留."
  fi
}

view_all() {
  local target=${1:-all} any=0
  case "$target" in
    ss|socks|snell|anytls)
      case "$target" in
        ss) view_ss ;;
        socks) view_socks ;;
        snell) view_snell ;;
        anytls) view_anytls ;;
      esac
      ;;
    all)
      if proto_installed ss; then view_ss; any=1; fi
      if proto_installed socks; then view_socks; any=1; fi
      if proto_installed snell; then view_snell; any=1; fi
      if proto_installed anytls; then view_anytls; any=1; fi
      (( any == 1 )) || note "当前没有已安装的协议."
      ;;
    *)
      die "未知查看目标: ${target} (可选: ss|socks|snell|anytls|all)"
      ;;
  esac
}

view_status() {
  local p port badge ver
  echo && echo -e "$(cn "Multi-Protocol 服务状态与端口监听：")"
  echo "————————————————————————————————————————"
  for p in ss socks snell anytls; do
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
      esac
      if [[ $SKIP_SYSTEMD != "1" && -n $port ]] && ! port_in_use_by_system "$port"; then
        note "   警告: 端口 ${port} 当前未监听!"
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

wizard_install_all() {
  info "开始一键安装全部 4 个隔离协议..."
  wizard_install_ss
  wizard_install_socks
  wizard_install_snell
  wizard_install_anytls
  info "全部 4 个协议部署完成！"
}

select_proto_menu() {
  local prompt_title=$1 include_all=${2:-1}
  echo && hr && echo -e "$prompt_title"
  echo -e " $(gn "1.") Shadowsocks / SS2022"
  echo -e " $(gn "2.") SOCKS5"
  echo -e " $(gn "3.") Snell"
  echo -e " $(gn "4.") AnyTLS"
  [[ $include_all == "1" ]] && echo -e " $(gn "5.") 全部已安装协议"
  hr
  read -r -e -p "(默认：取消)：" sel
  case "${sel:-}" in
    1) printf 'ss' ;;
    2) printf 'socks' ;;
    3) printf 'snell' ;;
    4) printf 'anytls' ;;
    5) [[ $include_all == "1" ]] && printf 'all' || printf '' ;;
    *) printf '' ;;
  esac
}

config_menu() {
  local target
  target=$(select_proto_menu "请选择要修改配置的协议：" 0)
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
  esac
}

menu_uninstall() {
  local target
  target=$(select_proto_menu "请选择要卸载的协议：" 1)
  [[ -n $target ]] || { echo "已取消..."; return 0; }
  if [[ $target == "all" ]]; then
    uninstall_all
  else
    uninstall_proto "$target"
  fi
}

menu_svc() {
  local action=$1 target
  target=$(select_proto_menu "请选择要 ${action} 的服务：" 1)
  [[ -n $target ]] || { echo "已取消..."; return 0; }
  if [[ $target == "all" ]]; then
    svc_action_all "$action"
  else
    svc_action_proto "$action" "$target"
  fi
}

menu_view() {
  local target
  target=$(select_proto_menu "请选择要查看配置的协议：" 1)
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
========================================
 $(gn " 0.") 更新脚本
==================安装==================
 $(gn " 1.") 安装 Shadowsocks / SS2022
 $(gn " 2.") 安装 SOCKS5 (强制用户名密码认证)
 $(gn " 3.") 安装 Snell (默认 v6，可选 v5)
 $(gn " 4.") 安装 AnyTLS (sing-box 内核)
 $(gn " 5.") 一键安装全部 4 协议
==================管理==================
 $(gn " 6.") 更新已安装组件内核
 $(gn " 7.") 卸载协议 (单个或全部)
 $(gn " 8.") 启动服务 (单个或全部)
 $(gn " 9.") 停止服务 (单个或全部)
 $(gn "10.") 重启服务 (单个或全部)
 $(gn "11.") 修改配置 (按协议)
 $(gn "12.") 查看配置与客户端分享链接
 $(gn "13.") 查看运行状态与监听端口
========================================
 $(gn "00.") 退出脚本
========================================" && echo
    read -r -e -p " 请输入数字 [0-13] (退出输入 00)：" num
    case "$num" in
      0) update_sh ;;
      1) wizard_install_ss ;;
      2) wizard_install_socks ;;
      3) wizard_install_snell ;;
      4) wizard_install_anytls ;;
      5) wizard_install_all ;;
      6) do_update_all ;;
      7) menu_uninstall ;;
      8) menu_svc start ;;
      9) menu_svc stop ;;
      10) menu_svc restart ;;
      11) config_menu ;;
      12) menu_view ;;
      13) view_status ;;
      00) exit 0 ;;
      *) echo "请输入正确数字 [0-13] (退出输入 00)" ;;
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
ss-rust.sh v${SH_VER} - 多协议代理一键管理脚本 (SS/SS2022, SOCKS5, Snell, AnyTLS)

用法:
  ./ss-rust.sh                              交互式主菜单
  ./ss-rust.sh <port> [method] [password]   兼容旧版：非交互安装 Shadowsocks (默认 aes-256-gcm)
  ./ss-rust.sh ss [port] [method] [password]
                                            非交互安装 Shadowsocks / SS2022
  ./ss-rust.sh socks [port] [user] [pass]   非交互安装 SOCKS5 (强制 RFC 1929 认证；省略账密自动生成)
  ./ss-rust.sh snell [port] [psk] [version] 非交互安装 Snell (version: 6 或 5，默认 6)
  ./ss-rust.sh anytls [port] [pass] [sni]   非交互安装 AnyTLS (默认 10 年自签证书，SNI 默认 www.bing.com)
  ./ss-rust.sh view [ss|socks|snell|anytls|all]
                                            查看已安装配置与分享链接 (默认 all)
  ./ss-rust.sh status                       查看所有协议运行状态与监听端口
  ./ss-rust.sh uninstall [ss|socks|snell|anytls|all]
                                            卸载指定或全部协议 (默认 all)
  ./ss-rust.sh -h | --help | help           显示此帮助

Shadowsocks 支持加密 (6 种):
  aes-128-gcm, aes-256-gcm (默认), chacha20-ietf-poly1305,
  2022-blake3-aes-128-gcm, 2022-blake3-aes-256-gcm, 2022-blake3-chacha20-poly1305

沙箱测试环境变量:
  SS_RUST_CFGDIR, SS_RUST_BINDIR, SS_RUST_UNITDIR,
  SS_RUST_SKIP_SYSTEMD=1, SS_RUST_SKIP_FIREWALL=1,
  SS_RUST_PUBLIC_IPV4, SS_RUST_PUBLIC_IPV6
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
    view)
      view_all "${1:-all}"
      ;;
    status)
      view_status
      ;;
    uninstall)
      case "${1:-all}" in
        ss|socks|snell|anytls) uninstall_proto "$1" ;;
        all) uninstall_all ;;
        *) die "未知卸载目标: ${1} (可选: ss|socks|snell|anytls|all)" ;;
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

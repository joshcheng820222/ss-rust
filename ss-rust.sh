#!/usr/bin/env bash
set -euo pipefail

GREEN=''; YELLOW=''; RED=''; RESET=''
if [[ -t 1 ]]; then GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; RESET=$'\033[0m'; fi
say(){ printf '%b%s%b\n' "$1" "$2" "$RESET"; }
die(){ say "$RED" "Error: $1" >&2; exit 1; }
info(){ say "$GREEN" "$1"; }
warn(){ say "$YELLOW" "$1"; }
b64nopad(){ local s; s=$(printf '%s' "$1" | base64 -w0); printf '%s' "${s%%=*}"; }

BIN=/usr/local/bin/ss-rust; CFGDIR=/etc/ss-rust; CFG=$CFGDIR/config.json; UNIT=/etc/systemd/system/ss-rust.service
METHODS=(aes-256-gcm aes-128-gcm chacha20-ietf-poly1305 2022-blake3-aes-256-gcm 2022-blake3-chacha20-poly1305)
valid_method(){ local m=$1 x; for x in "${METHODS[@]}"; do [[ $m == "$x" ]] && return 0; done; return 1; }
random_chars(){ local n=$1 chars=$2 out='' b i; for ((i=0;i<n;i++)); do b=$(od -An -tu1 -N1 /dev/urandom | tr -d ' \n'); out+="${chars:b%${#chars}:1}"; done; printf '%s' "$out"; }
urlencode(){ local s=$1 out='' c i; LC_ALL=C; for ((i=0;i<${#s};i++)); do c=${s:i:1}; if [[ $c =~ [a-zA-Z0-9._~-] ]]; then out+=$c; else printf -v c '%%%02X' "'${c}"; out+=$c; fi; done; printf '%s' "$out"; }
get_ip(){ curl -fsS4 --max-time 5 https://ip.sb 2>/dev/null || curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || printf 'YOUR_SERVER_IP'; }

choose_version(){ local json tag; if json=$(curl -fsS --max-time 15 https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest 2>/dev/null) && tag=$(printf '%s\n' "$json" | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'); then [[ -n $tag ]] && { printf '%s' "$tag"; return; }; fi; printf 'v1.25.0'; }
arch_target(){ case "$(uname -m)" in x86_64) printf x86_64-unknown-linux-musl;; aarch64) printf aarch64-unknown-linux-musl;; *) die "Unsupported architecture: $(uname -m). Supported: x86_64, aarch64.";; esac; }
download_binary(){ local ver=$1 target=$2 tmp archive sha; tmp=$(mktemp -d); archive="shadowsocks-${ver}.${target}.tar.xz"; sha="${archive}.sha256"; info "Downloading shadowsocks-rust ${ver} (${target})..."; curl -fL --retry 3 -o "$tmp/$archive" "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${ver}/${archive}" || { rm -rf "$tmp"; die 'Download failed.'; }; curl -fL --retry 3 -o "$tmp/$sha" "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${ver}/${sha}" || { rm -rf "$tmp"; die 'Checksum download failed.'; }; (cd "$tmp" && sha256sum -c "$sha") || { rm -rf "$tmp"; die 'Checksum verification failed.'; }; mkdir -p "$tmp/extract"; tar -xJf "$tmp/$archive" -C "$tmp/extract" ssserver || { rm -rf "$tmp"; die 'Extraction failed.'; }; [[ -f $tmp/extract/ssserver ]] || { rm -rf "$tmp"; die 'ssserver not found in release archive.'; }; install -m 0755 "$tmp/extract/ssserver" "$BIN.new"; rm -rf "$tmp"; }
write_unit(){ cat > "$UNIT" <<'EOF'
[Unit]
Description=Shadowsocks Rust Service
After=network-online.target
Wants=network-online.target

[Service]
LimitNOFILE=32767
Type=simple
User=root
Restart=on-failure
RestartSec=5s
ExecStartPre=/bin/sh -c 'ulimit -n 51200'
ExecStart=/usr/local/bin/ss-rust -c /etc/ss-rust/config.json

[Install]
WantedBy=multi-user.target
EOF
}
firewall(){ local p=$1; if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then ufw allow "$p/tcp" >/dev/null; ufw allow "$p/udp" >/dev/null; elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then firewall-cmd --permanent --add-port="$p/tcp" >/dev/null; firewall-cmd --permanent --add-port="$p/udp" >/dev/null; firewall-cmd --reload >/dev/null; fi; }
install_or_update(){ local port=$1 method=$2 ver target password; [[ $port =~ ^[0-9]+$ && $port -ge 1 && $port -le 65535 ]] || die 'Port must be an integer between 1 and 65535.'; valid_method "$method" || die "Unsupported method: $method"; target=$(arch_target); ver=$(choose_version); if [[ $method == 2022-* ]]; then password=$(random_chars 22 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'); else password=$(random_chars 16 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'); fi; [[ -f "$BIN" && ! -f "$BIN.glibc-bak" ]] && mv "$BIN" "$BIN.glibc-bak"; download_binary "$ver" "$target"; mv "$BIN.new" "$BIN"; mkdir -p "$CFGDIR"; cat > "$CFG" <<EOF
{"server":"::","server_port":$port,"password":"$password","method":"$method","fast_open":true,"mode":"tcp_and_udp","user":"nobody","timeout":300,"nameserver":"1.1.1.1"}
EOF
 write_unit; firewall "$port"; systemctl daemon-reload; systemctl enable --now ss-rust.service; systemctl restart ss-rust.service; sleep 2; if [[ $(systemctl is-active ss-rust.service 2>/dev/null) != active ]] || ! ss -tlnp 2>/dev/null | grep -q ":$port\b"; then journalctl -u ss-rust.service -n 20 --no-pager >&2; exit 1; fi; info "Shadowsocks-Rust is active on port $port ($method)."; }
uninstall(){ systemctl disable --now ss-rust.service 2>/dev/null || true; rm -f "$BIN" "$UNIT"; rm -rf "$CFGDIR"; systemctl daemon-reload; info 'Uninstalled ss-rust.'; }
view_config(){ cat "$CFG"; local p m pw ip; p=$(sed -n 's/.*"server_port":\([0-9]*\).*/\1/p' "$CFG"); m=$(sed -n 's/.*"method":"\([^"]*\)".*/\1/p' "$CFG"); pw=$(sed -n 's/.*"password":"\([^"]*\)".*/\1/p' "$CFG"); ip=$(get_ip); printf 'ss://%s@%s:%s#HiNet\n' "$(b64nopad "$m:$pw")" "$ip" "$p"; printf 'ss://%s:%s@%s:%s\n' "$m" "$(urlencode "$pw")" "$ip" "$p"; }

if [[ $EUID -ne 0 ]]; then die 'Run as root.'; fi
prompt_install(){ local port method i=1 x; printf '%s\n' 'Supported methods:'; for x in "${METHODS[@]}"; do printf '  %d. %s\n' "$i" "$x"; i=$((i+1)); done; read -r -p 'Port [random 20000-60000]: ' port; [[ -z $port ]] && port=$((20000 + RANDOM % 40001)); read -r -p 'Method [1-5 or name, default aes-256-gcm]: ' method; [[ -z $method ]] && method=aes-256-gcm; if [[ $method =~ ^[1-5]$ ]]; then method=${METHODS[$((method-1))]}; fi; info "Selected port: $port"; info "Selected method: $method"; install_or_update "$port" "$method"; }
if [[ $# -eq 0 && -x "$BIN" ]]; then printf '1. install\n2. uninstall\n3. update\n4. view config\nChoice: '; read -r choice; case $choice in 1) prompt_install;; 2) uninstall; exit;; 3) [[ -f $CFG ]] || die 'Config missing.'; port=$(sed -n 's/.*"server_port":\([0-9]*\).*/\1/p' "$CFG"); method=$(sed -n 's/.*"method":"\([^"]*\)".*/\1/p' "$CFG"); target=$(arch_target); ver=$(choose_version); download_binary "$ver" "$target"; mv "$BIN.new" "$BIN"; systemctl restart ss-rust.service; exit;; 4) view_config; exit;; *) die 'Invalid choice.';; esac; fi
if [[ $# -eq 0 ]]; then prompt_install; exit; fi
port=${1:-$((20000 + RANDOM % 40001))}; method=${2:-aes-256-gcm}; info "Selected port: $port"; info "Selected method: $method"; install_or_update "$port" "$method"

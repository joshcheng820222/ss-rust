#!/usr/bin/env bash
# ss-rust.sh - Shadowsocks Rust 管理脚本 (musl 静态版)
# Interaction model follows xOS/Shadowsocks-Rust; install core rewritten for musl-static
# so it works on any Debian/Ubuntu regardless of glibc (fixes "GLIBC_2.38 not found").
set -euo pipefail

SH_VER="1.1.0"
SELF_URL="https://raw.githubusercontent.com/joshcheng820222/ss-rust/master/ss-rust.sh"
BIN=/usr/local/bin/ss-rust
CFGDIR=/etc/ss-rust
CFG=$CFGDIR/config.json
UNIT=/etc/systemd/system/ss-rust.service
METHODS=(aes-128-gcm aes-256-gcm chacha20-ietf-poly1305 2022-blake3-aes-256-gcm 2022-blake3-chacha20-poly1305)

GREEN=''; YELLOW=''; RED=''; BGRED=''; RESET=''
if [[ -t 1 ]]; then GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; BGRED=$'\033[41m'; RESET=$'\033[0m'; fi
gn(){ printf '%s%s%s' "$GREEN" "$1" "$RESET"; }      # green number/value
yn(){ printf '%s%s%s' "$YELLOW" "$1" "$RESET"; }     # yellow note
rn(){ printf '%s%s%s' "$RED" "$1" "$RESET"; }        # red value
hr(){ echo "========================================"; }
die(){ printf '%b\n' "${RED}Error: $1${RESET}" >&2; exit 1; }
info(){ printf '%b\n' "${GREEN}$1${RESET}"; }
note(){ printf '%b\n' "${YELLOW}$1${RESET}"; }

# ---------- helpers ----------
valid_method(){ local m=$1 x; for x in "${METHODS[@]}"; do [[ $m == "$x" ]] && return 0; done; return 1; }
method_by_num(){ local n=$1; [[ $n =~ ^[1-5]$ ]] && printf '%s' "${METHODS[$((n-1))]}"; }
random_chars(){ local n=$1 chars=$2 out='' b i; for ((i=0;i<n;i++)); do b=$(od -An -tu1 -N1 /dev/urandom | tr -d ' \n'); out+="${chars:b%${#chars}:1}"; done; printf '%s' "$out"; }
gen_password(){ local m=$1; if [[ $m == 2022-* ]]; then head -c 32 /dev/urandom | base64 | tr -d '=\n'; else random_chars 16 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789'; fi; }
password_ok(){ local m=$1 p=$2 d; [[ $m != 2022-* ]] && return 0; d=$(printf '%s' "$p" | base64 -d 2>/dev/null | wc -c | tr -d ' '); [[ $d == 32 ]] && return 0; return 1; }
b64nopad(){ local s; s=$(printf '%s' "$1" | base64 -w0); printf '%s' "${s%%=*}"; }
urlencode(){ local s=$1 out='' c i; LC_ALL=C; for ((i=0;i<${#s};i++)); do c=${s:i:1}; if [[ $c =~ [a-zA-Z0-9._~-] ]]; then out+=$c; else printf -v c '%%%02X' "'${c}"; out+=$c; fi; done; printf '%s' "$out"; }
get_ip4(){ curl -fsS4 --max-time 5 https://ip.sb 2>/dev/null || curl -fsS4 --max-time 5 https://ifconfig.me 2>/dev/null || printf 'IPv4_Error'; }
get_ip6(){ curl -fsS6 --max-time 5 https://api64.ip.sb 2>/dev/null || printf 'IPv6_Error'; }
choose_version(){ local json tag; if json=$(curl -fsS --max-time 15 https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest 2>/dev/null) && tag=$(printf '%s\n' "$json" | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/') && [[ -n $tag ]]; then printf '%s' "$tag"; else printf 'v1.25.0'; fi; }
arch_target(){ case "$(uname -m)" in x86_64) printf x86_64-unknown-linux-musl;; aarch64) printf aarch64-unknown-linux-musl;; *) die "Unsupported arch: $(uname -m). Supported: x86_64, aarch64.";; esac; }
installed(){ [[ -x $BIN ]]; }
running(){ [[ $(systemctl is-active ss-rust.service 2>/dev/null) == active ]]; }
status_show(){ if ! installed; then rn "未安装"; elif running; then printf '%s' "$(gn 已安装) 且 $(gn 运行中)"; else printf '%s' "$(gn 已安装) 但 $(yn 未运行)"; fi; }

# ---------- download / verify (musl static) ----------
download_binary(){ local ver=$1 target=$2 tmp archive sha; tmp=$(mktemp -d); archive="shadowsocks-${ver}.${target}.tar.xz"; sha="${archive}.sha256"
  info "下载 shadowsocks-rust ${ver} (${target})..."
  curl -fL --retry 3 -o "$tmp/$archive" "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${ver}/${archive}" || { rm -rf "$tmp"; die '下载失败.'; }
  curl -fL --retry 3 -o "$tmp/$sha" "https://github.com/shadowsocks/shadowsocks-rust/releases/download/${ver}/${sha}" || { rm -rf "$tmp"; die '校验文件下载失败.'; }
  (cd "$tmp" && sha256sum -c "$sha") || { rm -rf "$tmp"; die 'SHA256 校验失败.'; }
  mkdir -p "$tmp/extract"; tar -xJf "$tmp/$archive" -C "$tmp/extract" ssserver || { rm -rf "$tmp"; die '解压失败.'; }
  [[ -f $tmp/extract/ssserver ]] || { rm -rf "$tmp"; die '压缩包内未找到 ssserver.'; }
  install -m 0755 "$tmp/extract/ssserver" "$BIN.new"; rm -rf "$tmp"; }

# ---------- config / unit / firewall ----------
write_config(){ local port=$1 cipher=$2 password=$3 tfo=$4; mkdir -p "$CFGDIR"
  cat > "$CFG" <<EOF
{"server":"::","server_port":${port},"password":"${password}","method":"${cipher}","fast_open":${tfo},"mode":"tcp_and_udp","user":"nobody","timeout":300,"nameserver":"1.1.1.1"}
EOF
}
read_config(){ port=$(sed -n 's/.*"server_port":\([0-9]*\).*/\1/p' "$CFG"); cipher=$(sed -n 's/.*"method":"\([^"]*\)".*/\1/p' "$CFG"); password=$(sed -n 's/.*"password":"\([^"]*\)".*/\1/p' "$CFG"); tfo=$(sed -n 's/.*"fast_open":\(true\|false\).*/\1/p' "$CFG"); }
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
firewall(){ local p=$1
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then ufw allow "$p/tcp" >/dev/null; ufw allow "$p/udp" >/dev/null
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then firewall-cmd --permanent --add-port="$p/tcp" >/dev/null; firewall-cmd --permanent --add-port="$p/udp" >/dev/null; firewall-cmd --reload >/dev/null
  else note "未检测到 ufw/firewalld，如开机箱请手动放行 ${p} TCP+UDP ！"; fi; }
enable_systfo(){ command -v sysctl >/dev/null 2>&1 && sysctl -q -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1 || true; }

# ---------- install core ----------
install_core(){ local port=$1 cipher=$2 password=$3 tfo=$4 ver target
  [[ $port =~ ^[0-9]+$ ]] && (( port>=1 && port<=65535 )) || die '端口必须是 1-65535 的整数.'
  valid_method "$cipher" || die "不支持的加密方式: $cipher"
  password_ok "$cipher" "$password" || die '密码与 2022 加密不兼容 (需 Base64 解码后 32 字节).'
  target=$(arch_target); ver=$(choose_version)
  [[ -f "$BIN" && ! -f "$BIN.glibc-bak" ]] && mv "$BIN" "$BIN.glibc-bak"
  download_binary "$ver" "$target"; mv "$BIN.new" "$BIN"
  write_config "$port" "$cipher" "$password" "$tfo"; write_unit; firewall "$port"
  [[ $tfo == true ]] && enable_systfo
  systemctl daemon-reload; systemctl enable --now ss-rust.service >/dev/null 2>&1 || systemctl enable ss-rust.service >/dev/null 2>&1
  systemctl restart ss-rust.service; sleep 2
  if ! running || ! ss -tlnp 2>/dev/null | grep -q ":${port}\b"; then journalctl -u ss-rust.service -n 20 --no-pager >&2 || true; die "安装后校验失败, 请查看上方日志."; fi
  hr; echo -e " 端口：$(gn " ${port} ")"; echo -e " 密码：$(gn " ${password} ")"; echo -e " 加密：$(gn " ${cipher} ")"; echo -e " TFO ：$(gn " ${tfo} ")"; hr
  info " Shadowsocks-Rust 已安装并启动 !"; }

# ---------- xOS-style wizard steps ----------
set_port(){ while true; do echo -e "请输入 Shadowsocks Rust 端口 [1-65535]"; read -r -e -p "(默认：2525)：" port
    [[ -z "${port}" ]] && port="2525"
    if [[ $port =~ ^[0-9]+$ ]] && (( port>=1 && port<=65535 )); then echo && hr && echo -e " 端口：$(rn " ${port} ")" && hr && echo; break; fi
    echo "输入错误, 请输入正确的端口。"; done; }
set_cipher(){ hr; echo -e "请选择 Shadowsocks Rust 加密方式
 $(gn " 1.") aes-128-gcm
 $(gn " 2.") aes-256-gcm $(gn "(默认/推荐)")
 $(gn " 3.") chacha20-ietf-poly1305
 $(gn " 4.") 2022-blake3-aes-256-gcm $(gn "(推荐)")
 $(gn " 5.") 2022-blake3-chacha20-poly1305"
 hr
 echo -e " $(yn "提示") AEAD 2022 加密 密码须为 Base64(32字节) 格式
 $(yn "提示") 如需其它加密方式请手动修改配置文件 !"; echo
  read -r -e -p "(默认: 2. aes-256-gcm)：" cipher
  [[ -z "${cipher}" ]] && cipher="2"
  if m=$(method_by_num "$cipher"); [[ -n $m ]]; then cipher="$m"; fi
  valid_method "$cipher" || { echo "输入错误, 请输入正确的加密方式。"; set_cipher; return; }
  echo && hr && echo -e " 加密：$(rn " ${cipher} ")" && hr && echo; }
set_password(){ local m=$cipher
  echo -e "请输入 Shadowsocks Rust 密码 [0-9][a-z][A-Z]"
  [[ $m == 2022-* ]] && note "当前加密 ${m} 需 Base64 解码后 32 字节密钥 (留空自动生成)"
  read -r -e -p "(默认：随机生成)：" password
  if [[ -z "${password}" ]]; then
    if [[ $m == 2022-* ]]; then note "为 ${m} 生成 32 字节 Base64 密钥..."; else note "生成 16 位随机密码..."; fi
    password=$(gen_password "$m")
  elif ! password_ok "$m" "$password"; then
    echo "密码格式与加密方式 ${m} 不兼容！"; set_password; return
  fi
  echo && hr && echo -e " 密码：$(rn " ${password} ")" && hr && echo; }
set_tfo(){ hr; echo -e "是否开启 TCP Fast Open ？
 $(gn " 1.") 开启  $(gn " 2.") 关闭"
 hr; read -r -e -p "(默认：1.开启)：" tfo_choice
  [[ -z "${tfo_choice}" ]] && tfo_choice="1"
  if [[ ${tfo_choice} == "1" ]]; then tfo=true; enable_systfo; else tfo=false; fi
  echo && hr && echo -e " TCP Fast Open 开启状态：$(rn " ${tfo} ")" && hr && echo; }

# ---------- actions ----------
do_install(){ set_port; set_cipher; set_password; set_tfo; install_core "$port" "$cipher" "$password" "$tfo"; }
do_update(){ installed || die '尚未安装.'; [[ -f $CFG ]] || die '配置文件缺失.'
  read_config; local ver target; target=$(arch_target); ver=$(choose_version)
  download_binary "$ver" "$target"; mv "$BIN.new" "$BIN"; systemctl restart ss-rust.service
  info "已更新到 ${ver}, 配置保留."; }
do_uninstall(){ systemctl disable --now ss-rust.service 2>/dev/null || true; rm -f "$BIN" "$UNIT"; rm -rf "$CFGDIR"; systemctl daemon-reload; info '已卸载 ss-rust.'; }
svc(){ local a=$1; installed || die '尚未安装.'; systemctl "$a" ss-rust.service; info "已执行: $a"; }
change_one(){ local what=$1; read_config
  case $what in
    port) set_port; install_core "$port" "$cipher" "$password" "$tfo";;
    cipher) set_cipher; if ! password_ok "$cipher" "$password"; then note "当前密码与新加密 ${cipher} 不兼容, 需先修改密码."; set_password; fi; install_core "$port" "$cipher" "$password" "$tfo";;
    password) set_password; install_core "$port" "$cipher" "$password" "$tfo";;
    tfo) set_tfo; install_core "$port" "$cipher" "$password" "$tfo";;
    all) set_port; set_cipher; set_password; set_tfo; install_core "$port" "$cipher" "$password" "$tfo";;
  esac; }
config_menu(){ installed || die '尚未安装.'
  echo && hr && echo -e "你要做什么？
 $(gn "1.")  修改 端口配置
 $(gn "2.")  修改 加密配置
 $(gn "3.")  修改 密码配置
 $(gn "4.")  修改 TFO 配置"
 hr
 echo -e " $(gn "5.")  修改 全部配置"; echo
  read -r -e -p "(默认：取消)：" modify
  [[ -z "${modify}" ]] && { echo "已取消..."; return; }
  case ${modify} in 1) change_one port;; 2) change_one cipher;; 3) change_one password;; 4) change_one tfo;; 5) change_one all;; *) echo "输入错误.";; esac; }
view_config(){ installed || die '尚未安装.'; read_config; local ipv4 ipv6 link4 link6 tag
  ipv4=$(get_ip4); ipv6=$(get_ip6); tag="HiNet"
  link4=""; link6=""
  if [[ $ipv4 != IPv4_Error ]]; then link4=" ss://$(b64nopad "${cipher}:${password}")@${ipv4}:${port}#${tag}"; fi
  if [[ $ipv6 != IPv6_Error ]]; then link6=" ss://$(b64nopad "${cipher}:${password}")@${ipv6}:${port}#${tag}"; fi
  echo && echo -e "Shadowsocks Rust 配置："
  echo -e "————————————————————————————————————————"
  [[ $ipv4 != IPv4_Error ]] && echo -e " 地址：$(gn "${ipv4}")"
  [[ $ipv6 != IPv6_Error ]] && echo -e " 地址：$(gn "${ipv6}")"
  echo -e " 端口：$(gn "${port}")"
  echo -e " 密码：$(gn "${password}")"
  echo -e " 加密：$(gn "${cipher}")"
  echo -e " TFO ：$(gn "${tfo}")"
  echo -e "————————————————————————————————————————"
  [[ -n $link4 ]] && echo -e "$link4"
  [[ -n $link6 ]] && echo -e "$link6"
  echo -e "—————————————————————————"
  echo -e "$(yn "Surge 配置：")"
  local ip=$ipv4; [[ $ip == IPv4_Error ]] && ip=$ipv6
  echo -e "$(uname -n) = ss, ${ip},${port}, encrypt-method=${cipher}, password=${password}, tfo=${tfo}, udp-relay=true, ecn=true"
  echo -e "—————————————————————————" && echo; }
view_status(){ installed || die '尚未安装.'
  echo && echo -e "Shadowsocks Rust 状态："
  echo -e "————————————————————————————————————————"
  if running; then echo -e " 服务状态：$(gn "运行中")"; else echo -e " 服务状态：$(rn "未运行")"; fi
  echo -e " 版本：$($BIN --version 2>/dev/null || echo '未知')"
  read_config
  echo -e " 监听：$(gn "${port}/tcp,udp")"
  ss -tlnp 2>/dev/null | grep ":${port}\b" || note " 端口 ${port} 未监听 !"
  echo -e "————————————————————————————————————————" && echo; }
update_sh(){ local tmp; tmp=$(mktemp); curl -fsSL --retry 3 -o "$tmp" "$SELF_URL" || { rm -f "$tmp"; die '脚本更新失败.'; }
  bash -n "$tmp" || { rm -f "$tmp"; die '脚本更新校验失败.'; }
  mv "$tmp" "$0"; chmod +x "$0"; info "脚本已更新到最新版, 重新运行生效."; exit 0; }

# ---------- main menu (xOS style) ----------
start_menu(){ while true; do
  local ss_status; ss_status=$(status_show)
  echo -e "$(yn " Shadowsocks Rust 管理脚本 (musl 版)") $(rn "[v${SH_VER}]")

==================状态==================
 Shadowsocks Rust  : [${ss_status}]
========================================
 $(gn " 0.") 更新脚本
==================菜单==================
 $(gn " 1.") 安装 Shadowsocks Rust
 $(gn " 2.") 更新 Shadowsocks Rust
 $(gn " 3.") 卸载 Shadowsocks Rust
————————————————————————————————————————
 $(gn " 4.") 启动 Shadowsocks Rust
 $(gn " 5.") 停止 Shadowsocks Rust
 $(gn " 6.") 重启 Shadowsocks Rust
————————————————————————————————————————
 $(gn " 7.") 配置 Shadowsocks Rust 相关
 $(gn " 8.") 查看 Shadowsocks Rust 配置
 $(gn " 9.") 查看 Shadowsocks Rust 状态
========================================
 $(gn "00.") 退出脚本
========================================" && echo
  read -r -e -p " 请输入数字 [0-9]：" num
  case "$num" in
    0) update_sh;;
    1) do_install;;
    2) do_update;;
    3) do_uninstall;;
    4) svc start;;
    5) svc stop;;
    6) svc restart;;
    7) config_menu;;
    8) view_config;;
    9) view_status;;
    00) exit 0;;
    *) echo "请输入正确数字 [0-9] (退出输入00)";;
  esac
  echo && echo -n " 按回车键返回主菜单..." && read -r
  clear 2>/dev/null || true
done; }

# ---------- entry ----------
[[ $EUID -ne 0 ]] && die '请以 root 运行.'
if [[ $# -gt 0 ]]; then
  # non-interactive path: ./ss-rust.sh [port] [method]
  port=${1:-2525}; cipher=${2:-aes-256-gcm}; tfo=true
  password=$(gen_password "$cipher")
  install_core "$port" "$cipher" "$password" "$tfo"
else
  start_menu
fi

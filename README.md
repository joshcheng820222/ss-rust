# ss-rust.sh (v2.4.2 Multi-Protocol Installer)

Production-oriented one-click installer and lifecycle manager for **6 isolated, coexisting proxy & VPN protocols** on Debian and Ubuntu (`x86_64` / `aarch64`), powered by musl / static binaries that work regardless of host `glibc` version (avoiding `GLIBC_2.38 not found` errors on Debian 12 and older systems).

## Supported Protocols

| Protocol | Engine / Binary | Systemd Unit | Config Path(s) | Default Port |
| --- | --- | --- | --- | --- |
| **Shadowsocks / SS2022** | `shadowsocks-rust` (`ssservice` / `ssserver`) | `ss-rust.service` | `/etc/ss-rust/config.json` | `2525` (TCP/UDP) |
| **SOCKS5 (Mandatory Auth)** | `shadowsocks-rust` (`sslocal`, RFC 1929) | `ss-rust-socks.service` | `/etc/ss-rust/socks.json`, `/etc/ss-rust/socks-auth.json` | `10808` (TCP/UDP) |
| **Snell (v6 / v5)** | Official `snell-server` (`v6.0.0` default, `v5.0.1` optional) | `ss-rust-snell.service` | `/etc/ss-rust/snell.conf`, `/etc/ss-rust/snell.meta` | `6160` (TCP/UDP) |
| **AnyTLS** | Static `sing-box` installed as `ss-rust-anytls` | `ss-rust-anytls.service` | `/etc/ss-rust/anytls.json`, `anytls.crt`, `anytls.key`, `anytls.meta` | `8443` (TCP) |
| **WireGuard (Multi-Peer)** | Dual-engine: Linux kernel `wg-quick` (`wg-ssrust`, preferred) + static `sing-box` (`ss-rust-anytls`, automatic fallback) | `wg-quick@wg-ssrust.service` *(kernel)* / `ss-rust-wg.service` *(userspace)* | `/etc/wireguard/wg-ssrust.conf` *(kernel)* or `/etc/ss-rust/wg/wg-singbox.json` *(userspace)*, `/etc/ss-rust/wg/{server.meta,peers/*.meta,clients/*.conf}` | `51820` (UDP, MTU `1280`) |
| **OpenVPN (Multi-Client)** | System `openvpn` + built-in `openssl` RSA 2048 PKI (`tun-ssrust`) | `ss-rust-openvpn.service` | `/etc/ss-rust/openvpn/{server.meta,server.conf,nat.sh,pki/*,clients/*.ovpn}` | `1194` (UDP, optional TCP) |

## Key Design Highlights

- **6 Isolated Coexisting Services**: Deploy any single protocol, any subset, or all 6 side-by-side without disrupting one another. Each protocol has its own config file(s) and systemd unit.
- **Dual-Engine WireGuard**: Probes native Linux kernel WireGuard + `iptables` NAT first (dedicated `wg-ssrust` interface, never colliding with `wg0`), and automatically falls back to userspace WireGuard via the static `sing-box` (`ss-rust-anytls`) binary when kernel modules or NAT tables are unavailable (e.g. restricted containers/VPS).
- **Least-Privilege Permissions**: `/etc/ss-rust`, `/etc/ss-rust/wg/{peers,clients}`, `/etc/ss-rust/openvpn/{pki,clients}`, and `/etc/wireguard` (when created by the script) use `0700` permissions, and every config, credential, key, certificate, metadata, and generated client `.conf`/`.ovpn` file is written with `0600`.
- **Port Conflict Prevention**: Enforces port checks across all 6 managed configs AND active host TCP/UDP listeners (`ss`/`netstat`). Reconfiguring a protocol allows keeping its own currently assigned port while rejecting ports in use by other protocols or external processes.
- **Automatic IPv6 Fallback**: Inspects `/proc/net/if_inet6`; on IPv4-only hosts, dual-stack listen addresses automatically fall back from `::` (or `0.0.0.0:<port>,[::]:<port>` / `::0:<port>`) to `0.0.0.0` (and WireGuard disables `fd42:66:66::/64` tunnel addressing) so services never fail to bind.
- **Natural Server Tagging**: Generated URIs, Surge proxy lines, Clash YAML, and sing-box JSON snippets label nodes using the host's sanitized hostname (`uname -n`) instead of a hardcoded tag.
- **Firewall & Verification**: Automatically opens required TCP/UDP ports in active `ufw` or `firewalld` and verifies systemd startup (single clean `enable` + `restart`) and socket binding (UDP listener check via `ss`/`netstat` with kernel `wg show` fallback for WireGuard, TCP/UDP check for other protocols).

---

## Quick Start

### Interactive Menu

Run as `root` with no arguments to open the interactive status banner & management menu:

```sh
chmod +x ss-rust.sh
./ss-rust.sh
```

Interactive capabilities:
- Live status banner showing install/running state, port, and cipher/version/SNI/backend & peer/client count for all 6 protocols, plus a third-party/legacy conflict indicator
- Install any single protocol (`1`-`6`) or all 6 at once (`7`) — OpenVPN wizard prompts for port (default `1194`), transport protocol (`1. UDP` default or `2. TCP`), and initial client name (default `client1`); WireGuard wizard prompts for UDP port (default `51820`) and initial peer name (default `peer1`), and uses `MTU = 1280` automatically; interactive wizards also prompt to clean up conflicting legacy/third-party implementations of the same protocol before installing
- Check upstream versions & update binaries transactionally with automatic rollback (`8`) — compares installed vs. latest versions across all protocols + `ss-rust.sh` itself, supports updating all or individual components (or `--force`) without losing configuration
- Uninstall individually or all at once (`9`)
- Start / stop / restart individually or all at once (`10`-`12`)
- Modify port, credentials, cipher, TFO, Snell version (`v5`/`v6`), AnyTLS SNI/TLS cert mode, WireGuard port / MTU (`1280`-`1500`) & peer management, or OpenVPN port / TCP-UDP transport & client management (`13`)
- View full configuration & client share outputs (`14`) and active listener status (`15`)
- Dedicated WireGuard multi-peer submenu (`16`): add peer, list peers & view `.conf`/QR code, revoke/delete peer, change port, change MTU
- Dedicated OpenVPN management submenu (`17`): add client, list clients & view `.ovpn`, revoke/delete client (updates CRL), change port, switch TCP/UDP transport (automatically regenerates all `.ovpn` profiles)
- Detect & safely uninstall third-party or legacy proxy protocols (`18`): lists conflicting/other services, ports, binaries, configs, and `apt` packages with two-step confirmation

### Non-Interactive One-Click CLI

```sh
# Legacy backward-compatible syntax (installs Shadowsocks; default cipher: aes-256-gcm)
./ss-rust.sh 443
./ss-rust.sh 8443 chacha20-ietf-poly1305

# Shadowsocks / SS2022: ./ss-rust.sh ss [port] [method] [password]
./ss-rust.sh ss
./ss-rust.sh ss 2525 2022-blake3-aes-256-gcm

# SOCKS5 (mandatory RFC 1929 auth; omitted credentials are auto-generated):
# ./ss-rust.sh socks [port] [username] [password]
./ss-rust.sh socks
./ss-rust.sh socks 10808 alice StrongPass123!

# Snell (default v6.0.0; pass 5 as 4th arg for Surge 5 compatibility):
# ./ss-rust.sh snell [port] [psk] [version]
./ss-rust.sh snell
./ss-rust.sh snell 6160 "" 5

# AnyTLS (default SNI www.bing.com, 10-year self-signed ECDSA P-256 cert):
# ./ss-rust.sh anytls [port] [password] [sni] [--acme-cf] [--cf-token <token>] [--cf-zone-id <id>] [--wildcard]
./ss-rust.sh anytls
./ss-rust.sh anytls 8443 MyAnyTLSPass123 www.microsoft.com
# Auto-issue & auto-renew Let's Encrypt cert via Cloudflare DNS-01 (no port 80/443 required):
CF_Token="YOUR_CF_API_TOKEN" ./ss-rust.sh anytls 8443 "" example.com --acme-cf
CF_Token="YOUR_CF_API_TOKEN" ./ss-rust.sh anytls 8443 "" example.com --acme-cf --wildcard
./ss-rust.sh anytls-renew           # manually check/renew AnyTLS Let's Encrypt certificate

# WireGuard (default UDP port 51820, initial peer "peer1", MTU 1280):
# ./ss-rust.sh wg [port] [peer_name] [mtu]
./ss-rust.sh wg
./ss-rust.sh wg 51820 laptop 1280

# WireGuard multi-peer management
./ss-rust.sh wg-add            # auto-names peer2, peer3, ... and prints all 4 client formats
./ss-rust.sh wg-add iphone     # adds named peer "iphone"
./ss-rust.sh wg-list           # table of all peers (IPv4, IPv6, PublicKey, .conf path)
./ss-rust.sh wg-del iphone     # revokes peer (cannot delete the last remaining peer)

# OpenVPN (default 1194/udp, initial client "client1"; alias "ovpn"; udp/tcp case-insensitive):
# ./ss-rust.sh openvpn [port] [client_name] [udp|tcp] [--proto udp|tcp]
./ss-rust.sh openvpn
./ss-rust.sh openvpn tcp            # default/auto port, TCP transport
./ss-rust.sh openvpn 443 tcp        # port 443, TCP transport (no client_name needed)
./ss-rust.sh openvpn 1194 laptop
./ss-rust.sh ovpn 443 phone tcp
./ss-rust.sh ovpn --proto tcp 443 phone

# OpenVPN transport switch & multi-client management
./ss-rust.sh ovpn-proto tcp         # switch installed OpenVPN to TCP and sync all .ovpn files
./ss-rust.sh ovpn-proto udp         # switch installed OpenVPN back to UDP and sync all .ovpn files
./ss-rust.sh ovpn-add               # auto-names client2, client3, ... and prints inline .ovpn
./ss-rust.sh ovpn-add ipad          # adds named client "ipad"
./ss-rust.sh ovpn-list              # table of all clients and .ovpn paths
./ss-rust.sh ovpn-del ipad          # revokes certificate (updates CRL) and removes client

# Inspect, update & manage
./ss-rust.sh view [ss|socks|snell|anytls|wg|openvpn|all] [name]
./ss-rust.sh status
./ss-rust.sh detect
./ss-rust.sh clean-legacy [id|all] [--yes]
./ss-rust.sh check-update
./ss-rust.sh update [ss|socks|snell|anytls|wg|openvpn|self|all] [--force]
./ss-rust.sh uninstall [ss|socks|snell|anytls|wg|openvpn|all]
./ss-rust.sh --help
```

---

## Protocol Details & Client Outputs

### 1. Shadowsocks & SS2022

- Downloads official musl-static `shadowsocks-rust` release (`x86_64-unknown-linux-musl` or `aarch64-unknown-linux-musl`, fallback `v1.25.0`) and verifies `.sha256`.
- Installs `/usr/local/bin/ssservice` (`0755`) and symlinks `ss-rust`, `ssserver`, and `sslocal` to `ssservice` (backing up a prior non-symlink `/usr/local/bin/ss-rust` to `/usr/local/bin/ss-rust.glibc-bak` once if not yet backed up).
- `ss-rust.service` executes `/usr/local/bin/ssserver -c /etc/ss-rust/config.json`.
- **Supported ciphers (6 total)**:
  1. `aes-128-gcm`
  2. `aes-256-gcm` *(Default)*
  3. `chacha20-ietf-poly1305`
  4. `2022-blake3-aes-128-gcm` *(16-byte key, standard padded Base64, 24 chars ending with `==`)*
  5. `2022-blake3-aes-256-gcm` *(32-byte key, standard padded Base64, 44 chars ending with `=`)*
  6. `2022-blake3-chacha20-poly1305` *(32-byte key, standard padded Base64, 44 chars ending with `=`)*
- SS2022 keys are generated via `ssservice genkey -m <cipher>` (preserving `=` Base64 padding required by `shadowsocks-rust`), and manual SS2022 keys are validated strictly for padded Base64 format and exact 16/32-byte decoded length.
- **Outputs**: SIP022 (`2022-*`) or SIP002 (classic AEAD) `ss://` share URIs (IPv4 & IPv6), Surge proxy line (`udp-relay=true, ecn=true`), and Clash (Mihomo) YAML node snippet.

### 2. SOCKS5 (Mandatory Authentication)

- Powered by `/usr/local/bin/sslocal` (symlinked to `ssservice`; no separate download required).
- Enforces **RFC 1929 Username/Password authentication** (`socks5_auth_config_path` in `/etc/ss-rust/socks.json`, credentials in `/etc/ss-rust/socks-auth.json`). There is **no unauthenticated / no-auth mode**.
- Auto-generates strong alphanumeric credentials (10-char username, 16-char password) if omitted, and rejects unsafe control characters, quotes, or backslashes.
- **Outputs**: `socks5://user:pass@host:port#tag` URIs, Surge `socks5` line (`udp-relay=true`), Clash (Mihomo) YAML snippet (`type: socks5`), and ready-to-run `curl --socks5-hostname` self-test command.

### 3. Snell (v6 / v5)

- Downloads official `snell-server` (resolving the latest release dynamically via Surge Knowledge Base + HTTP `HEAD` verification, with pinned fallbacks):
  - **v6** (fallback `v6.0.0` default): `https://dl.nssurge.com/snell/snell-server-v6.0.0-linux-{amd64,aarch64}.zip` (automatically ensures `unzip` and `libstdc++6` are present on Debian/Ubuntu). Writes `listen = 0.0.0.0:<port>,[::]:<port>` when IPv6 is enabled (or `0.0.0.0:<port>` on IPv4-only hosts), `mode = default`, `dns-ip-preference = default`.
  - **v5** (fallback `v5.0.1` optional): `https://dl.nssurge.com/snell/snell-server-v5.0.1-linux-{amd64,aarch64}.zip` for Surge 5 compatibility (`listen = ::0:<port>` + `ipv6 = true`, or `0.0.0.0:<port>` + `ipv6 = false`).
- Supports 12-255 char manual PSK or auto-generated 32-char alphanumeric PSK.
- **Outputs**: Surge `snell` proxy lines (IPv4 & IPv6, `reuse=true, tfo=true`).

### 4. AnyTLS

- Downloads official `SagerNet/sing-box` Linux release (fallback `v1.14.11`, with GitHub redirect rate-limit fallback and release SHA-256 verification when available) and installs it strictly as `/usr/local/bin/ss-rust-anytls` so it never conflicts with a system `sing-box` binary.
- **3 TLS certificate modes**:
  1. **Self-signed (zero-domain default)**: Generates a 10-year self-signed ECDSA P-256 certificate (`/etc/ss-rust/anytls.crt` & `/etc/ss-rust/anytls.key`) for the configured SNI (default `www.bing.com`) and computes its 64-char SHA-256 DER fingerprint.
  2. **Cloudflare DNS-01 Let's Encrypt (`acme-cf`, recommended for own domains)**: Installs isolated `acme.sh` under `/etc/ss-rust/acme` (`0700`), issues an EC-384 Let's Encrypt certificate (single domain or `+ *.domain` wildcard) via Cloudflare DNS-01 without touching ports 80/443, and enables a daily systemd timer (`ss-rust-anytls-renew.timer`) that auto-renews and restarts `ss-rust-anytls.service`.
  3. **Custom certificate (`custom`)**: Points to existing certificate and key paths.
- Validates every generated `/etc/ss-rust/anytls.json` with `ss-rust-anytls check -c` before starting systemd.
- **Outputs**: `anytls://` share URIs, Surge line, Clash (Mihomo) YAML snippet, and `sing-box` outbound JSON snippet. For `acme-cf` / `custom` certificates, clients are automatically configured with `insecure=0` / `skip-cert-verify=false` and without leaf fingerprint pinning so automatic certificate renewals never break clients; for `self-signed` certificates, Surge uses MITM-safe `server-cert-fingerprint-sha256=<fp>` pinning.

### 5. WireGuard (Dual-Engine + Multi-Peer)

- **Backend auto-probing & fallback (`SS_RUST_WG_BACKEND=auto|kernel|userspace`)**:
  - **Kernel backend (preferred)**: Ensures `wireguard-tools`, `iptables`, and best-effort `qrencode` are installed, probes `modprobe wireguard`, creating/deleting a temporary `ssrustwgprobe0` interface, and `iptables -t nat -L -n`. Uses dedicated interface `wg-ssrust` (`/etc/wireguard/wg-ssrust.conf`, `0600`) managed by `wg-quick@wg-ssrust.service`, writes `/etc/sysctl.d/99-ss-rust-wg.conf` (`net.ipv4.ip_forward=1`, plus `net.ipv6.conf.all.forwarding=1` when IPv6 is present), and sets `PostUp`/`PostDown` `iptables`/`ip6tables` NAT masquerading, forwarding, conntrack, and TCP MSS clamping rules.
  - **Userspace backend (automatic fallback)**: Reuses the static `sing-box` binary at `/usr/local/bin/ss-rust-anytls` with the `sing-box` `v1.11+` `endpoints` WireGuard schema (`/etc/ss-rust/wg/wg-singbox.json`, validated via `ss-rust-anytls check -c`) and runs under `ss-rust-wg.service`.
- **Multi-peer IP allocation & live reload**:
  - Server tunnel address: `10.66.66.1/24` (plus `fd42:66:66::1/64` when IPv6 is enabled).
  - Each peer receives the lowest unused host octet in `2..254` (`10.66.66.2/32`, `10.66.66.3/32`, ... and `fd42:66:66::2/128`, ...), its own Curve25519 keypair, and a unique 32-byte `PresharedKey`.
  - Adding/revoking peers reloads active kernel tunnels live via `wg syncconf wg-ssrust` (`wg-quick strip`) without dropping existing tunnels (falling back to service restart if needed).
  - Default `MTU = 1280` (automatically applied during install without prompting; editable in `1280-1500` via menu or 3rd CLI arg). Port and MTU updates automatically regenerate both server config and all existing `clients/*.conf` files.
  - Prevents duplicate peer names and refuses deleting the last remaining peer (use `uninstall wg` or add another peer first).
- **Outputs (4 client formats per peer)**:
  1. Standard WireGuard `.conf` (`/etc/ss-rust/wg/clients/<peer>.conf`, `0600`) + terminal QR code via `qrencode -t ansiutf8` when installed.
  2. Surge `[Proxy]` + `[WireGuard <section>]` block (`private-key`, `self-ip`, optional `self-ip-v6`, `dns-server`, `mtu`, `peer = (public-key = ..., preshared-key = ..., allowed-ips = ..., endpoint = ..., keepalive = 25)`).
  3. Clash (Mihomo) YAML (`type: wireguard`, `pre-shared-key`, `remote-dns-resolve: true`, `udp: true`).
  4. Sing-box `endpoints` JSON (`v1.11+`, `"type": "wireguard"`, `"pre_shared_key"`, `"persistent_keepalive_interval": 25`).

### 6. OpenVPN (Built-in OpenSSL PKI + Multi-Client `.ovpn`)

- **Zero `easy-rsa` dependency**: Uses `openssl` directly to generate a 10-year RSA 2048 CA, server certificate, per-client certificates (PKCS#8 keys), 2048-bit `tls-crypt` static key, and a 10-year CRL (`crl.pem`), all stored inside `/etc/ss-rust/openvpn/pki/` (`0700`/`0600`).
- **Isolated TUN & NAT**: Uses dedicated interface `tun-ssrust`, isolated subnet `10.67.67.0/24` (plus `fd42:67:67::/64` when IPv6 is enabled, never overlapping WireGuard's `10.66.66.0/24`), independent `/etc/sysctl.d/99-ss-rust-openvpn.conf`, and systemd-managed `nat.sh up/down` `iptables`/`ip6tables` NAT + MSS clamping rules under `ss-rust-openvpn.service`.
- **Flexible Port, Transport & Multi-Client**: Supports custom port (default `1194`), transport (`udp` default or `tcp`, case-insensitive, selectable interactively, via `--proto udp|tcp` / positional CLI args, or switched anytime with `./ss-rust.sh ovpn-proto <udp|tcp>` with automatic rollback on bind/start failure), and custom client names (default `client1`). Adding/revoking clients updates `crl.pem` immediately; changing port or transport automatically regenerates `server.conf` and all `.ovpn` files.
- **Output**: Self-contained single-file `/etc/ss-rust/openvpn/clients/<client>.ovpn` (`0600`) in UniFi UCG / Nyr-compatible format (`proto tcp|udp`, `auth SHA512`, `ignore-unknown-option block-outside-dns`, inline `<cert>`, `<key>`, `<ca>`, `<tls-crypt>`), ready for UniFi Cloud Gateway (UCG), OpenVPN Connect, OpenVPN GUI, and Tunnelblick.

---

## Installed Files & Permissions

- **Config directory**: `/etc/ss-rust/` (`0700`)
  - `/etc/ss-rust/config.json` (`0600`) — Shadowsocks / SS2022 config
  - `/etc/ss-rust/socks.json` (`0600`) — SOCKS5 listener config
  - `/etc/ss-rust/socks-auth.json` (`0600`) — SOCKS5 RFC 1929 users
  - `/etc/ss-rust/snell.conf` & `/etc/ss-rust/snell.meta` (`0600`) — Snell config & version metadata
  - `/etc/ss-rust/anytls.json`, `/etc/ss-rust/anytls.crt`, `/etc/ss-rust/anytls.key`, `/etc/ss-rust/anytls.meta` (`0600`) & `/etc/ss-rust/acme/` (`0700`, Cloudflare DNS-01 ACME state when enabled) — AnyTLS config, TLS cert/key, & mode metadata
  - `/etc/ss-rust/wg/`, `/etc/ss-rust/wg/peers/`, `/etc/ss-rust/wg/clients/` (`0700`) — WireGuard state directory
    - `server.meta`, `wg-singbox.json`, `peers/<peer>.meta`, `clients/<peer>.conf` (`0600`)
  - `/etc/ss-rust/openvpn/`, `/etc/ss-rust/openvpn/pki/`, `/etc/ss-rust/openvpn/clients/` (`0700`) — OpenVPN state directory
    - `server.meta`, `server.conf`, `nat.sh` (`0700`), `pki/{ca,server,<client>}.{crt,key}`, `pki/tls-crypt.key`, `pki/crl.pem`, `clients/<client>.meta`, `clients/<client>.ovpn` (`0600`)
- **Kernel WireGuard & OpenVPN sysctl**:
  - `/etc/wireguard/wg-ssrust.conf` (`0600`, inside `0700` dir when created by `ss-rust.sh`, kernel WireGuard only)
  - `/etc/sysctl.d/99-ss-rust-wg.conf` (`0644`, kernel WireGuard only)
  - `/etc/sysctl.d/99-ss-rust-openvpn.conf` (`0644`, OpenVPN only)
- **Binaries**: `/usr/local/bin/` (`0755`)
  - `ssservice` + symlinks `ss-rust`, `ssserver`, `sslocal`
  - `ss-rust.glibc-bak` (preserved backup if a legacy non-symlink `ss-rust` existed)
  - `snell-server`
  - `ss-rust-anytls` *(shared by AnyTLS and userspace WireGuard)*
- **Systemd units**: `/etc/systemd/system/`
  - `ss-rust.service`, `ss-rust-socks.service`, `ss-rust-snell.service`, `ss-rust-anytls.service`, `ss-rust-anytls-renew.{service,timer}` *(when AnyTLS ACME auto-renewal is enabled)*, `ss-rust-wg.service` *(userspace WireGuard)*, `wg-quick@wg-ssrust.service` *(kernel WireGuard)*, and `ss-rust-openvpn.service` *(OpenVPN)*

---

## Sandbox / Testing Environment Overrides

For automated testing without modifying live host state:

| Variable | Default | Purpose |
| --- | --- | --- |
| `SS_RUST_CFGDIR` | `/etc/ss-rust` | Override config/key directory |
| `SS_RUST_BINDIR` | `/usr/local/bin` | Override binary install directory |
| `SS_RUST_UNITDIR` | `/etc/systemd/system` | Override systemd unit directory |
| `SS_RUST_SKIP_SYSTEMD` | `0` | Set `1` to skip `systemctl`, `sysctl`, and `journalctl` calls |
| `SS_RUST_SKIP_FIREWALL` | `0` | Set `1` to skip `ufw` / `firewall-cmd` rules |
| `SS_RUST_PUBLIC_IPV4` | *(auto-detected)* | Override public IPv4 in generated share output |
| `SS_RUST_PUBLIC_IPV6` | *(auto-detected)* | Override public IPv6 in generated share output |
| `SS_RUST_WG_BACKEND` | `auto` | Force WireGuard backend (`auto`, `kernel`, or `userspace`) |
| `SS_RUST_WG_SYSCONFDIR` | `/etc/wireguard` | Override kernel WireGuard config directory (`wg-ssrust.conf`) |
| `SS_RUST_OVPN_BIN` | *(auto-detected)* | Override `openvpn` binary path for sandboxed testing |
| `SS_RUST_ACME_BIN` | *(auto-installed)* | Override `acme.sh` path for sandboxed testing |
| `SS_RUST_OFFLINE_FALLBACK` | `0` | Set `1` to skip online upstream lookups and use pinned fallback versions |
| `SS_RUST_UPSTREAM_TIMEOUT` | `12` | Timeout in seconds for upstream version API / web checks |
| `SS_RUST_LEGACY_ROOT` | *(empty)* | Prefix root path for testing third-party/legacy protocol detection & cleanup safely |

---

## Third-Party / Legacy Protocol Detection & Cleanup

`ss-rust.sh` detects non-script-managed / legacy installations across both the 6 supported protocol families and common mainstream proxies before they conflict or leave orphan listeners behind:

- **Same 6 protocol families**:
  - Shadowsocks: `shadowsocks-libev`, third-party `shadowsocks-rust` / `ssserver`, legacy non-symlink `/usr/local/bin/ss-rust`, `go-shadowsocks2` / `shadowsocks-go` / `shadowsocksr`
  - SOCKS5: `danted` (`dante-server`), `gost`, `microsocks`, `3proxy`
  - Snell: third-party `snell.service` / `snell-server.service` / `/etc/snell*` / `/usr/local/snell` / `/opt/snell`
  - AnyTLS / sing-box: standalone `anytls-server` / `anytls-rs` and system/third-party `sing-box`
  - WireGuard: non-`wg-ssrust` interfaces (`wg0.conf`, `wg-quick@*.service`, `awg-quick@*.service`) without touching `wireguard-tools`
  - OpenVPN: third-party scripts (such as Nyr `git.io/vpn` / Angristan): `openvpn@*.service`, `openvpn-server@*.service`, `openvpn-iptables.service`, `iptables-openvpn.service`, `/etc/openvpn/{,server/}*.conf`, `easy-rsa` PKI, `99-openvpn-forward.conf`, and drop-ins, while keeping the `openvpn` package and ignoring the idle distro `openvpn.service` umbrella unit
- **Common mainstream proxies & panels**: `xray`, `v2ray`, `hysteria` (`hy2`), `tuic`, `trojan` / `trojan-go`, `x-ui` / `3x-ui`, and `mihomo` / `clash`.
- **Safety guarantees**:
  - Canonical path validation & strict allowlist: deletes only explicitly allowlisted proxy files (`rm -f`) and proxy-owned directories (`rm -rf`), rejecting traversal (`..`), `//`, symlinks escaping `SS_RUST_LEGACY_ROOT`, system directories (`/etc`, `/usr/local/bin`, `/etc/wireguard`, `/lib/systemd/system`), and `dpkg`-owned binaries (handled via `apt-get purge`).
  - Protects all active `ss-rust.sh`-managed units/configs/binaries (with explicit exception for legacy non-managed `ss-rust.service` + `/etc/ss-rust/config.json` only when managed Shadowsocks is not installed); unfamiliar `ExecStart` binary/config paths are reported as informational notes only and never auto-deleted.
  - Verifies service shutdown, file/directory removal, and residual vendor units before reporting success; interactive removal previews all actions and requires typing `yes`, while non-interactive `./ss-rust.sh clean-legacy <id|all> --yes` refuses deletion without `--yes`.

---

## Upstream Tracking & Safe Updates

- **Dynamic Upstream Resolution**:
  - `shadowsocks-rust` (`ss` / `socks`) and `SagerNet/sing-box` (`anytls` / userspace `wg`) resolve latest tags via GitHub API, fall back to rate-limit-free GitHub `/releases/latest` HTTP redirects when API calls are throttled, and use pinned fallback versions + pinned `sing-box` SHA-256 digests when offline (distinctly labeled as fallback in `check-update`).
  - `snell-server` (`v6` / `v5`) queries Surge's official Knowledge Base, combines and version-sorts URL & text candidates, and verifies `dl.nssurge.com` archive availability via HTTP `HEAD`, while alerting if a new major Snell version (`v7+`) appears upstream.
  - Kernel WireGuard upgrades `wireguard-tools` via `apt-get install --only-upgrade` when newer candidate packages exist.
- **Transactional Upgrades with Rollback**:
  - New binaries are staged, SHA-256 verified (always for `ssservice` via `.sha256`, and via official/pinned SHA-256 for `sing-box` when available, rejecting malformed digests), and executable-tested before backup/swap; `sing-box` upgrades pre-validate existing AnyTLS & WireGuard JSON configs via `check -c` prior to swap.
  - Backup creation is required before replacement, prior service running/enabled states are preserved, and post-restart checks verify PID-owned socket binding and stability; on any failure the previous binary/links are restored and restoration is explicitly verified.
- **Repository Daily Upstream Monitor**:
  - [upstream-watch.yml](.github/workflows/upstream-watch.yml) splits execution into two jobs: an unprivileged `smoke` job (`permissions: {}`, `persist-credentials: false`, no `GITHUB_TOKEN`) running `scripts/check-upstream.py --smoke-only` with stripped subprocess env to validate `sing-box` AnyTLS, dual-stack WireGuard, and IPv4-only WireGuard configs and output a strict verdict + SHA-256; and a privileged `publish` job (`--apply --no-smoke --smoke-report`, never executing downloaded binaries) that independently resolves all upstream versions/SHA-256 digests/alerts, cross-checks the smoke verdict against official digests, and validates `ss-rust.sh` & `README.md` diffs before opening/updating PRs or deduplicated GitHub Issues.

---

## Uninstall

Remove an individual protocol cleanly:
- Shared `ssservice` binary is only removed once both `ss` and `socks` are uninstalled.
- Shared `ss-rust-anytls` binary is only removed once neither `anytls` nor userspace `wg` remains installed.

```sh
./ss-rust.sh uninstall ss
./ss-rust.sh uninstall socks
./ss-rust.sh uninstall snell
./ss-rust.sh uninstall anytls
./ss-rust.sh uninstall wg
./ss-rust.sh uninstall openvpn
```

Or remove all 6 protocols, binaries, systemd units, `/etc/wireguard/wg-ssrust.conf`, `/etc/sysctl.d/99-ss-rust-wg.conf`, `/etc/sysctl.d/99-ss-rust-openvpn.conf`, and `/etc/ss-rust`:

```sh
./ss-rust.sh uninstall all
```

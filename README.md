# ss-rust.sh (v2.0.0 Multi-Protocol Installer)

Production-oriented one-click installer and lifecycle manager for **4 isolated, coexisting proxy protocols** on Debian and Ubuntu (`x86_64` / `aarch64`), powered by musl / static binaries that work regardless of host `glibc` version (avoiding `GLIBC_2.38 not found` errors on Debian 12 and older systems).

## Supported Protocols

| Protocol | Engine / Binary | Systemd Unit | Config Path(s) | Default Port |
| --- | --- | --- | --- | --- |
| **Shadowsocks / SS2022** | `shadowsocks-rust` (`ssservice` / `ssserver`) | `ss-rust.service` | `/etc/ss-rust/config.json` | `2525` |
| **SOCKS5 (Mandatory Auth)** | `shadowsocks-rust` (`sslocal`, RFC 1929) | `ss-rust-socks.service` | `/etc/ss-rust/socks.json`, `/etc/ss-rust/socks-auth.json` | `10808` |
| **Snell (v6 / v5)** | Official `snell-server` (`v6.0.0` default, `v5.0.1` optional) | `ss-rust-snell.service` | `/etc/ss-rust/snell.conf`, `/etc/ss-rust/snell.meta` | `6160` |
| **AnyTLS** | Static `sing-box` installed as `ss-rust-anytls` | `ss-rust-anytls.service` | `/etc/ss-rust/anytls.json`, `anytls.crt`, `anytls.key`, `anytls.meta` | `8443` |

## Key Design Highlights

- **4 Isolated Coexisting Services**: Deploy any single protocol, any subset, or all 4 side-by-side without disrupting one another. Each protocol has its own config file and systemd unit.
- **Least-Privilege Permissions**: `/etc/ss-rust` is created with `0700` permissions and every config, credential, key, and metadata file is written with `0600`.
- **Port Conflict Prevention**: Enforces port checks across all 4 managed configs AND active host TCP/UDP listeners (`ss`/`netstat`). Reconfiguring a protocol allows keeping its own currently assigned port while rejecting ports in use by other protocols or external processes.
- **Automatic IPv6 Fallback**: Inspects `/proc/net/if_inet6`; on IPv4-only hosts, dual-stack listen addresses automatically fall back from `::` (or `0.0.0.0:<port>,[::]:<port>` / `::0:<port>`) to `0.0.0.0` so services never fail to bind.
- **Natural Server Tagging**: Generated URIs, Surge proxy lines, Clash YAML, and sing-box JSON snippets label nodes using the host's sanitized hostname (`uname -n`) instead of a hardcoded tag.
- **Firewall & Verification**: Automatically opens TCP/UDP ports in active `ufw` or `firewalld` and verifies systemd startup and socket binding.

---

## Quick Start

### Interactive Menu

Run as `root` with no arguments to open the interactive status banner & management menu:

```sh
chmod +x ss-rust.sh
./ss-rust.sh
```

Interactive capabilities:
- Live status banner showing install/running state, port, and cipher/version/SNI for all 4 protocols
- Install any single protocol (`1`-`4`) or all 4 at once (`5`)
- Update binaries for installed protocols without losing configuration (`6`)
- Uninstall individually or all at once (`7`)
- Start / stop / restart individually or all at once (`8`-`10`)
- Modify port, credentials, cipher, TFO, Snell version (`v5`/`v6`), or AnyTLS SNI/TLS cert mode (`11`)
- View full configuration & client share outputs (`12`) and active listener status (`13`)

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
# ./ss-rust.sh anytls [port] [password] [sni]
./ss-rust.sh anytls
./ss-rust.sh anytls 8443 MyAnyTLSPass123 www.microsoft.com

# Inspect & manage
./ss-rust.sh view [ss|socks|snell|anytls|all]
./ss-rust.sh status
./ss-rust.sh uninstall [ss|socks|snell|anytls|all]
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

- Downloads official `snell-server`:
  - **v6** (`v6.0.0`, default): `https://dl.nssurge.com/snell/snell-server-v6.0.0-linux-{amd64,aarch64}.zip` (automatically ensures `unzip` and `libstdc++6` are present on Debian/Ubuntu). Writes `listen = 0.0.0.0:<port>,[::]:<port>` when IPv6 is enabled (or `0.0.0.0:<port>` on IPv4-only hosts), `mode = default`, `dns-ip-preference = default`.
  - **v5** (`v5.0.1`, optional): `https://dl.nssurge.com/snell/snell-server-v5.0.1-linux-{amd64,aarch64}.zip` for Surge 5 compatibility (`listen = ::0:<port>` + `ipv6 = true`, or `0.0.0.0:<port>` + `ipv6 = false`).
- Supports 12-255 char manual PSK or auto-generated 32-char alphanumeric PSK.
- **Outputs**: Surge `snell` proxy lines (IPv4 & IPv6, `reuse=true, tfo=true`).

### 4. AnyTLS

- Downloads official `SagerNet/sing-box` Linux release (fallback `v1.14.8`, verified against release SHA-256 when available) and installs it strictly as `/usr/local/bin/ss-rust-anytls` so it never conflicts with a system `sing-box` binary.
- Zero-domain default generates a **10-year self-signed ECDSA P-256 certificate** (`/etc/ss-rust/anytls.crt` & `/etc/ss-rust/anytls.key`) for the configured SNI (default `www.bing.com`) and computes its 64-char lowercase SHA-256 DER fingerprint. Interactive mode also supports pointing to custom certificate & key paths (`insecure=0` / `skip-cert-verify=false`).
- Validates every generated `/etc/ss-rust/anytls.json` with `ss-rust-anytls check -c` before starting systemd.
- **Outputs**: `anytls://` share URIs, Surge line with `server-cert-fingerprint-sha256=<fp>` (MITM-safe pinning for self-signed certs), Surge `skip-cert-verify` fallback line, Clash (Mihomo) YAML snippet, and `sing-box` outbound JSON snippet.

---

## Installed Files & Permissions

- **Config directory**: `/etc/ss-rust/` (`0700`)
  - `/etc/ss-rust/config.json` (`0600`) — Shadowsocks / SS2022 config
  - `/etc/ss-rust/socks.json` (`0600`) — SOCKS5 listener config
  - `/etc/ss-rust/socks-auth.json` (`0600`) — SOCKS5 RFC 1929 users
  - `/etc/ss-rust/snell.conf` & `/etc/ss-rust/snell.meta` (`0600`) — Snell config & version metadata
  - `/etc/ss-rust/anytls.json`, `/etc/ss-rust/anytls.crt`, `/etc/ss-rust/anytls.key`, `/etc/ss-rust/anytls.meta` (`0600`) — AnyTLS config, TLS cert/key, & mode metadata
- **Binaries**: `/usr/local/bin/` (`0755`)
  - `ssservice` + symlinks `ss-rust`, `ssserver`, `sslocal`
  - `ss-rust.glibc-bak` (preserved backup if a legacy non-symlink `ss-rust` existed)
  - `snell-server`
  - `ss-rust-anytls`
- **Systemd units**: `/etc/systemd/system/`
  - `ss-rust.service`, `ss-rust-socks.service`, `ss-rust-snell.service`, `ss-rust-anytls.service`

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

---

## Uninstall

Remove an individual protocol cleanly (shared `ssservice` binary is only removed once both `ss` and `socks` are uninstalled):

```sh
./ss-rust.sh uninstall ss
./ss-rust.sh uninstall socks
./ss-rust.sh uninstall snell
./ss-rust.sh uninstall anytls
```

Or remove all 4 protocols, binaries, systemd units, and `/etc/ss-rust`:

```sh
./ss-rust.sh uninstall all
```

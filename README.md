# ss-rust installer

Production-oriented installer for the static MUSL build of [shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust) on Debian and Ubuntu. MUSL binaries are statically linked and do not require a particular host glibc version; this avoids failures such as `GLIBC_2.38 not found` on systems like Debian 12 (glibc 2.36).

## Usage

Run as root:

```sh
./ss-rust.sh                 # interactive: prompts for port and method (enter = random port / aes-256-gcm)
./ss-rust.sh 443              # chosen port, default method (non-interactive)
./ss-rust.sh 8443 chacha20-ietf-poly1305
```

With no arguments the installer is interactive: it prints the supported method list (answer by number or full name) and asks for a port and method, defaulting to a random port and aes-256-gcm when you just press enter. An existing installation instead presents an install/uninstall/update/view-config menu. Supplying arguments always performs a non-interactive install. The installer validates ports and methods, downloads the latest release (falling back to v1.25.0), verifies SHA-256, configures systemd and common firewalls, and checks that the listener is active.

Supported methods:

- `aes-256-gcm`
- `aes-128-gcm`
- `chacha20-ietf-poly1305`
- `2022-blake3-aes-256-gcm`
- `2022-blake3-chacha20-poly1305`

## Installed files

- Binary: `/usr/local/bin/ss-rust`
- Previous binary backup (when present): `/usr/local/bin/ss-rust.glibc-bak`
- Configuration: `/etc/ss-rust/config.json`
- Service: `/etc/systemd/system/ss-rust.service`

## Uninstall

Run `./ss-rust.sh` with no arguments and choose **2. uninstall**. This stops and disables the service, removes the binary, configuration, and unit, and reloads systemd.

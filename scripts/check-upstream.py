#!/usr/bin/env python3
"""Check upstream releases for ss-rust.sh dependencies and apply validated report updates."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

SNELL_KB_URL = "https://kb.nssurge.com/surge-knowledge-base/release-notes/snell"
SNELL_KB_ZH_URL = "https://kb.nssurge.com/surge-knowledge-base/zh/release-notes/snell"
SS_API_URL = "https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest"
SINGBOX_API_URL = "https://api.github.com/repos/SagerNet/sing-box/releases/latest"
ANYTLS_GO_API_URL = "https://api.github.com/repos/anytls/anytls-go/releases/latest"

STABLE_TAG_RE = re.compile(r"^v([0-9]+)\.([0-9]+)\.([0-9]+)$", re.ASCII)
SHA256_RE = re.compile(r"^[0-9a-f]{64}$", re.ASCII)
ALLOWED_FALLBACK_KEYS = {
    "SS_FALLBACK_VER",
    "SINGBOX_FALLBACK_VER",
    "SNELL_V6_FALLBACK_VER",
    "SNELL_V5_FALLBACK_VER",
}
ALLOWED_SHA256_DIFF_KEYS = {
    "SINGBOX_FALLBACK_SHA256_AMD64",
    "SINGBOX_FALLBACK_SHA256_ARM64",
}
ALLOWED_SCRIPT_DIFF_KEYS = ALLOWED_FALLBACK_KEYS | ALLOWED_SHA256_DIFF_KEYS
REQUIRED_SMOKE_KEYS = frozenset({"tag", "go_arch", "ran", "passed", "sha256_verified", "archive_sha256", "details"})


def parse_stable_semver(tag: Any) -> tuple[int, int, int] | None:
    if type(tag) is not str:
        return None
    m = STABLE_TAG_RE.fullmatch(tag)
    if not m:
        return None
    return int(m.group(1)), int(m.group(2)), int(m.group(3))


def ver_gt(a: str, b: str) -> bool:
    pa, pb = parse_stable_semver(a), parse_stable_semver(b)
    return pa is not None and pb is not None and pa > pb


def validate_sha256(val: str) -> str:
    cleaned = (val or "").strip().lower()
    if not SHA256_RE.fullmatch(cleaned):
        raise ValueError(f"Invalid SHA-256 digest: {val!r}")
    return cleaned


def sanitize_single_line(text: Any, max_len: int = 300) -> str:
    cleaned = re.sub(r"[\x00-\x1f\x7f]+", " ", str(text or ""))
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    if max_len > 3 and len(cleaned) > max_len:
        return cleaned[: max_len - 3] + "..."
    return cleaned[:max_len]


def validate_smoke_report(data: Any) -> dict[str, Any]:
    if not isinstance(data, dict):
        raise ValueError("Smoke report must be a JSON object")
    keys = set(data.keys())
    if keys != REQUIRED_SMOKE_KEYS:
        extra = sorted(keys - REQUIRED_SMOKE_KEYS)
        missing = sorted(REQUIRED_SMOKE_KEYS - keys)
        raise ValueError(f"Invalid smoke report keys (missing={missing}, extra={extra})")
    for skey in ("tag", "go_arch", "archive_sha256", "details"):
        if type(data.get(skey)) is not str:
            raise ValueError(f"Field {skey!r} in smoke report must be a string")
    for bkey in ("ran", "passed", "sha256_verified"):
        if type(data.get(bkey)) is not bool:
            raise ValueError(f"Field {bkey!r} in smoke report must be a boolean")

    tag = data["tag"]
    go_arch = data["go_arch"]
    archive_sha256 = data["archive_sha256"]
    ran = data["ran"]
    passed = data["passed"]
    sha256_verified = data["sha256_verified"]

    if go_arch not in {"amd64", "arm64"}:
        raise ValueError(f"Invalid go_arch in smoke report: {go_arch!r}")
    if archive_sha256 and not SHA256_RE.fullmatch(archive_sha256):
        raise ValueError(f"Invalid archive_sha256 in smoke report: {archive_sha256!r}")
    if ran or passed or sha256_verified or archive_sha256:
        if not STABLE_TAG_RE.fullmatch(tag):
            raise ValueError(f"Invalid or non-stable tag in smoke report: {tag!r}")
    elif tag and not STABLE_TAG_RE.fullmatch(tag):
        raise ValueError(f"Invalid or non-stable tag in smoke report: {tag!r}")

    details = sanitize_single_line(data["details"], 300)
    return {
        "tag": tag,
        "go_arch": go_arch,
        "ran": ran,
        "passed": passed,
        "sha256_verified": sha256_verified,
        "archive_sha256": archive_sha256,
        "details": details,
    }


def alert_with_marker(alert_id: str, title: str, body: str) -> dict[str, str]:
    marker = f"<!-- upstream-watch-id: {alert_id} -->"
    full_body = body.rstrip() + f"\n\n{marker}\n"
    return {"id": alert_id, "title": title, "body": full_body}


def http_get_text(url: str, headers: dict[str, str] | None = None, timeout: int = 20) -> str:
    req_headers = {"User-Agent": "ss-rust-upstream-watch/1.0"}
    if headers:
        req_headers.update(headers)
    req = urllib.request.Request(url, headers=req_headers)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", "ignore")


def http_get_json(url: str, github_token: str = "", timeout: int = 20) -> dict[str, Any]:
    headers = {"Accept": "application/vnd.github+json"}
    if github_token:
        headers["Authorization"] = f"Bearer {github_token}"
    return json.loads(http_get_text(url, headers=headers, timeout=timeout))


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

    def http_error_302(self, req, fp, code, msg, headers):
        return None

    http_error_301 = http_error_303 = http_error_307 = http_error_308 = http_error_302


def http_head_ok(url: str, timeout: int = 10) -> bool:
    req = urllib.request.Request(
        url,
        method="HEAD",
        headers={"User-Agent": "ss-rust-upstream-watch/1.0"},
    )
    opener = urllib.request.build_opener(_NoRedirectHandler)
    try:
        with opener.open(req, timeout=timeout) as resp:
            return getattr(resp, "status", None) == 200
    except urllib.error.HTTPError as exc:
        exc.close()
        return False
    except Exception:
        return False


def download_file(url: str, dest: Path, timeout: int = 60) -> None:
    req = urllib.request.Request(url, headers={"User-Agent": "ss-rust-upstream-watch/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp, dest.open("wb") as fh:
        while True:
            chunk = resp.read(65536)
            if not chunk:
                break
            fh.write(chunk)


def host_go_arch() -> str:
    mach = platform.machine().lower()
    if mach in ("x86_64", "amd64"):
        return "amd64"
    if mach in ("aarch64", "arm64"):
        return "arm64"
    return "amd64"


def read_script_fallbacks(script_text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for k in sorted(ALLOWED_SCRIPT_DIFF_KEYS):
        m = re.search(rf'^{k}="([^"]+)"', script_text, flags=re.MULTILINE)
        if not m:
            raise RuntimeError(f"Could not locate {k} in ss-rust.sh")
        out[k] = m.group(1)
    return out


def verify_sha256_file_text(text: str, expected_filename: str) -> bool:
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        m = re.match(r"^([0-9a-fA-F]{64})\s+\*?(.+)$", line)
        if m and Path(m.group(2).strip()).name == expected_filename:
            return True
    return False


def check_shadowsocks(cur_ver: str, token: str) -> dict[str, Any]:
    rel = http_get_json(SS_API_URL, token)
    raw_tag = rel.get("tag_name")
    tag = raw_tag if type(raw_tag) is str else ""
    url = rel.get("html_url", "https://github.com/shadowsocks/shadowsocks-rust/releases")
    stable_ok = parse_stable_semver(tag) is not None
    assets_by_name = {a.get("name", ""): a for a in rel.get("assets", [])}
    required = [
        f"shadowsocks-{tag}.x86_64-unknown-linux-musl.tar.xz",
        f"shadowsocks-{tag}.x86_64-unknown-linux-musl.tar.xz.sha256",
        f"shadowsocks-{tag}.aarch64-unknown-linux-musl.tar.xz",
        f"shadowsocks-{tag}.aarch64-unknown-linux-musl.tar.xz.sha256",
    ]
    missing = [name for name in required if name not in assets_by_name]
    sha256_files_verified = False
    sha256_error = ""
    if stable_ok and not missing:
        try:
            for arch_name in ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl"):
                tar_name = f"shadowsocks-{tag}.{arch_name}.tar.xz"
                sha_name = f"{tar_name}.sha256"
                sha_url = assets_by_name[sha_name].get("browser_download_url", "")
                sha_text = http_get_text(sha_url, timeout=20)
                if not verify_sha256_file_text(sha_text, tar_name):
                    sha256_error = f"Checksum file {sha_name} did not contain a valid SHA-256 line for {tar_name}"
                    break
            else:
                sha256_files_verified = True
        except Exception as exc:
            sha256_error = f"Failed to fetch/verify .sha256 files: {exc}"

    return {
        "key": "SS_FALLBACK_VER",
        "name": "shadowsocks-rust",
        "current": cur_ver,
        "latest": tag,
        "stable_tag_valid": stable_ok,
        "html_url": url,
        "assets_ok": len(missing) == 0,
        "missing_assets": missing,
        "sha256_files_verified": sha256_files_verified,
        "sha256_error": sha256_error,
        "is_newer": stable_ok and ver_gt(tag, cur_ver),
    }


def extract_single_tar_binary(tgz_path: Path, expected_member: str, dest_bin: Path) -> None:
    expected_norm = expected_member[2:] if expected_member.startswith("./") else expected_member
    with tarfile.open(tgz_path, "r:gz") as tf:
        for member in tf.getmembers():
            orig = member.name
            if not orig or orig.startswith(("/", "\\")) or "\\" in orig or ".." in orig.split("/"):
                raise RuntimeError(f"Unsafe tar member path: {orig}")
            norm = orig[2:] if orig.startswith("./") else orig
            if not norm or norm.startswith(("/", ".")) or "//" in norm or ".." in Path(norm).parts:
                raise RuntimeError(f"Unsafe tar member path: {orig}")
            if norm != expected_norm:
                continue
            if member.issym() or member.islnk() or not member.isfile():
                raise RuntimeError(f"Expected regular binary at {expected_norm}, found non-regular member")
            src = tf.extractfile(member)
            if src is None:
                raise RuntimeError(f"Could not open tar member {expected_norm}")
            with src, dest_bin.open("wb") as out_f:
                shutil.copyfileobj(src, out_f)
            dest_bin.chmod(0o755)
            return
    raise RuntimeError(f"Expected binary {expected_norm} not found inside archive")


def run_singbox_smoke_test(tag: str, assets_by_name: dict[str, dict[str, Any]]) -> dict[str, Any]:
    go_arch = host_go_arch()
    ver_no_v = tag.lstrip("v")
    archive_name = f"sing-box-{ver_no_v}-linux-{go_arch}.tar.gz"
    asset = assets_by_name.get(archive_name)
    if not asset:
        return {
            "ran": False,
            "passed": False,
            "sha256_verified": False,
            "archive_sha256": "",
            "details": sanitize_single_line(f"Missing archive {archive_name}"),
        }

    download_url = asset.get("browser_download_url", "")
    raw_digest = (asset.get("digest") or "").strip()
    digest = ""
    if raw_digest:
        stripped = raw_digest.removeprefix("sha256:").lower()
        if not SHA256_RE.fullmatch(stripped):
            return {
                "ran": False,
                "passed": False,
                "sha256_verified": False,
                "archive_sha256": "",
                "details": sanitize_single_line(f"Malformed SHA-256 digest for {archive_name}: {raw_digest}"),
            }
        digest = stripped

    with tempfile.TemporaryDirectory(prefix="singbox-smoke-") as tmpdir:
        tmp = Path(tmpdir)
        tgz = tmp / archive_name
        download_file(download_url, tgz)
        actual = hashlib.sha256(tgz.read_bytes()).hexdigest().lower()

        sha256_verified = False
        if digest:
            if actual != digest:
                return {
                    "ran": True,
                    "passed": False,
                    "sha256_verified": False,
                    "archive_sha256": actual,
                    "details": sanitize_single_line(f"SHA256 mismatch for {archive_name}: expected {digest}, got {actual}"),
                }
            sha256_verified = True

        sb_bin = tmp / "sing-box"
        try:
            extract_single_tar_binary(tgz, f"sing-box-{ver_no_v}-linux-{go_arch}/sing-box", sb_bin)
        except Exception as exc:
            return {
                "ran": True,
                "passed": False,
                "sha256_verified": sha256_verified,
                "archive_sha256": actual,
                "details": sanitize_single_line(str(exc)),
            }

        clean_env = {"PATH": os.environ.get("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin")}

        crt = tmp / "anytls.crt"
        key = tmp / "anytls.key"
        cert_res = subprocess.run(
            [
                "openssl",
                "req",
                "-x509",
                "-newkey",
                "ec",
                "-pkeyopt",
                "ec_paramgen_curve:prime256v1",
                "-nodes",
                "-keyout",
                str(key),
                "-out",
                str(crt),
                "-days",
                "30",
                "-subj",
                "/CN=www.bing.com",
            ],
            cwd=tmp,
            env=clean_env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        if cert_res.returncode != 0:
            return {
                "ran": True,
                "passed": False,
                "sha256_verified": sha256_verified,
                "archive_sha256": actual,
                "details": sanitize_single_line(f"openssl cert generation failed: {cert_res.stderr}"),
            }

        anytls_cfg = {
            "log": {"level": "warn", "timestamp": True},
            "inbounds": [
                {
                    "type": "anytls",
                    "tag": "anytls-in",
                    "listen": "::",
                    "listen_port": 8443,
                    "users": [{"name": "default", "password": "TestPassword123456"}],
                    "padding_scheme": [
                        "stop=8",
                        "0=30-30",
                        "1=100-400",
                        "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
                        "3=9-9,500-1000",
                        "4=500-1000",
                        "5=500-1000",
                        "6=500-1000",
                        "7=500-1000",
                    ],
                    "tls": {
                        "enabled": True,
                        "server_name": "www.bing.com",
                        "certificate_path": str(crt),
                        "key_path": str(key),
                    },
                }
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}],
        }
        anytls_cfg_path = tmp / "anytls.json"
        anytls_cfg_path.write_text(json.dumps(anytls_cfg, indent=2), encoding="utf-8")

        def gen_wg_pair() -> tuple[str, str]:
            kp_res = subprocess.run(
                [str(sb_bin), "generate", "wg-keypair"],
                cwd=tmp,
                env=clean_env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if kp_res.returncode != 0:
                raise RuntimeError(f"sing-box generate wg-keypair failed: {kp_res.stderr}")
            priv_m = re.search(r"PrivateKey:\s*(\S+)", kp_res.stdout)
            pub_m = re.search(r"PublicKey:\s*(\S+)", kp_res.stdout)
            if not priv_m or not pub_m:
                raise RuntimeError(f"Unexpected wg-keypair output: {kp_res.stdout}")
            return priv_m.group(1), pub_m.group(1)

        try:
            srv_priv, srv_pub = gen_wg_pair()
            peer_priv, peer_pub = gen_wg_pair()
        except Exception as exc:
            return {
                "ran": True,
                "passed": False,
                "sha256_verified": sha256_verified,
                "archive_sha256": actual,
                "details": sanitize_single_line(str(exc)),
            }

        if peer_pub == srv_pub or not peer_priv:
            return {
                "ran": True,
                "passed": False,
                "sha256_verified": sha256_verified,
                "archive_sha256": actual,
                "details": "Generated server and peer WireGuard keys were not distinct",
            }

        psk = base64.b64encode(os.urandom(32)).decode("ascii")
        wg_dual_cfg = {
            "log": {"level": "warn", "timestamp": True},
            "endpoints": [
                {
                    "type": "wireguard",
                    "tag": "wg-ep",
                    "system": False,
                    "mtu": 1280,
                    "address": ["10.66.66.1/24", "fd42:66:66::1/64"],
                    "private_key": srv_priv,
                    "listen_port": 51820,
                    "peers": [
                        {
                            "public_key": peer_pub,
                            "pre_shared_key": psk,
                            "allowed_ips": ["10.66.66.2/32", "fd42:66:66::2/128"],
                        }
                    ],
                }
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}],
            "route": {"final": "direct"},
        }
        wg_v4_cfg = {
            "log": {"level": "warn", "timestamp": True},
            "endpoints": [
                {
                    "type": "wireguard",
                    "tag": "wg-ep",
                    "system": False,
                    "mtu": 1280,
                    "address": ["10.66.66.1/24"],
                    "private_key": srv_priv,
                    "listen_port": 51820,
                    "peers": [
                        {
                            "public_key": peer_pub,
                            "pre_shared_key": psk,
                            "allowed_ips": ["10.66.66.2/32"],
                        }
                    ],
                }
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}],
            "route": {"final": "direct"},
        }

        checks_to_run = [
            ("AnyTLS", anytls_cfg_path),
            ("WireGuard dual-stack", tmp / "wg-dual.json"),
            ("WireGuard IPv4-only", tmp / "wg-v4.json"),
        ]
        (tmp / "wg-dual.json").write_text(json.dumps(wg_dual_cfg, indent=2), encoding="utf-8")
        (tmp / "wg-v4.json").write_text(json.dumps(wg_v4_cfg, indent=2), encoding="utf-8")

        for label, cfg_path in checks_to_run:
            res = subprocess.run(
                [str(sb_bin), "check", "-c", str(cfg_path)],
                cwd=tmp,
                env=clean_env,
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if res.returncode != 0:
                return {
                    "ran": True,
                    "passed": False,
                    "sha256_verified": sha256_verified,
                    "archive_sha256": actual,
                    "details": sanitize_single_line(f"{label} check failed: {(res.stderr or res.stdout).strip()}"),
                }

        return {
            "ran": True,
            "passed": True,
            "sha256_verified": sha256_verified,
            "archive_sha256": actual,
            "details": sanitize_single_line(f"AnyTLS, WireGuard dual-stack, and WireGuard IPv4-only configs validated with sing-box {tag} ({go_arch})"),
        }


def extract_asset_sha256(assets_by_name: dict[str, dict[str, Any]], asset_name: str) -> tuple[str, bool]:
    asset = assets_by_name.get(asset_name)
    if not asset:
        return "", True
    raw = (asset.get("digest") or "").strip()
    if not raw:
        return "", True
    stripped = raw.removeprefix("sha256:").lower()
    if SHA256_RE.fullmatch(stripped):
        return stripped, True
    return "", False


def check_singbox(cur_ver: str, token: str, smoke: bool) -> dict[str, Any]:
    rel = http_get_json(SINGBOX_API_URL, token)
    raw_tag = rel.get("tag_name")
    tag = raw_tag if type(raw_tag) is str else ""
    stable_ok = parse_stable_semver(tag) is not None
    ver_no_v = tag.lstrip("v")
    url = rel.get("html_url", "https://github.com/SagerNet/sing-box/releases")
    assets_by_name = {a.get("name", ""): a for a in rel.get("assets", [])}
    amd64_name = f"sing-box-{ver_no_v}-linux-amd64.tar.gz"
    arm64_name = f"sing-box-{ver_no_v}-linux-arm64.tar.gz"
    missing = [name for name in (amd64_name, arm64_name) if name not in assets_by_name]

    sha_amd64, amd64_digest_ok = extract_asset_sha256(assets_by_name, amd64_name)
    sha_arm64, arm64_digest_ok = extract_asset_sha256(assets_by_name, arm64_name)

    smoke_res = {
        "ran": False,
        "passed": True,
        "sha256_verified": False,
        "details": "skipped (--no-smoke)",
    }
    if smoke and stable_ok and not missing:
        smoke_res = run_singbox_smoke_test(tag, assets_by_name)

    return {
        "key": "SINGBOX_FALLBACK_VER",
        "name": "sing-box",
        "current": cur_ver,
        "latest": tag,
        "stable_tag_valid": stable_ok,
        "html_url": url,
        "assets_ok": len(missing) == 0,
        "missing_assets": missing,
        "sha256_amd64": sha_amd64,
        "sha256_arm64": sha_arm64,
        "digests_valid": amd64_digest_ok and arm64_digest_ok,
        "smoke_test": smoke_res,
        "is_newer": stable_ok and ver_gt(tag, cur_ver),
    }


def check_snell(cur_v6: str, cur_v5: str, latest_known_major: int) -> dict[str, Any]:
    try:
        html = http_get_text(SNELL_KB_URL)
    except Exception:
        html = http_get_text(SNELL_KB_ZH_URL)

    def resolve_major(major: int, fallback: str) -> tuple[str, bool]:
        url_matches = re.findall(
            rf"https://dl\.nssurge\.com/snell/snell-server-(v{major}\.[0-9]+\.[0-9]+)-linux-",
            html,
            flags=re.ASCII,
        )
        text_matches = re.findall(rf"\b(v{major}\.[0-9]+\.[0-9]+)\b", html, flags=re.ASCII)
        combined = {
            c
            for c in url_matches + text_matches + [fallback]
            if parse_stable_semver(c) is not None
        }
        ordered = sorted(combined, key=lambda v: parse_stable_semver(v) or (0, 0, 0), reverse=True)[:8]
        for cand in ordered:
            ok_amd64 = http_head_ok(f"https://dl.nssurge.com/snell/snell-server-{cand}-linux-amd64.zip")
            ok_arm64 = http_head_ok(f"https://dl.nssurge.com/snell/snell-server-{cand}-linux-aarch64.zip")
            if ok_amd64 and ok_arm64:
                return cand, True
        return fallback, False

    v6_latest, v6_verified = resolve_major(6, cur_v6)
    v5_latest, v5_verified = resolve_major(5, cur_v5)

    new_major_ver = ""
    new_major_num = 0
    higher_cands = sorted(
        {
            c
            for c in re.findall(r"https://dl\.nssurge\.com/snell/snell-server-(v[0-9]+\.[0-9]+\.[0-9]+)-linux-", html, flags=re.ASCII)
            if parse_stable_semver(c) is not None
        },
        key=lambda v: parse_stable_semver(v) or (0, 0, 0),
        reverse=True,
    )
    for cand in higher_cands:
        sem = parse_stable_semver(cand)
        if sem and sem[0] > latest_known_major:
            if http_head_ok(f"https://dl.nssurge.com/snell/snell-server-{cand}-linux-amd64.zip"):
                new_major_ver = cand
                new_major_num = sem[0]
                break

    return {
        "v6": {
            "key": "SNELL_V6_FALLBACK_VER",
            "name": "snell-v6",
            "current": cur_v6,
            "latest": v6_latest,
            "verified": v6_verified,
            "is_newer": v6_verified and ver_gt(v6_latest, cur_v6),
        },
        "v5": {
            "key": "SNELL_V5_FALLBACK_VER",
            "name": "snell-v5",
            "current": cur_v5,
            "latest": v5_latest,
            "verified": v5_verified,
            "is_newer": v5_verified and ver_gt(v5_latest, cur_v5),
        },
        "new_major_version": new_major_ver,
        "new_major_num": new_major_num,
        "kb_url": SNELL_KB_URL,
    }


def check_anytls_go(cur_ver: str, token: str) -> dict[str, Any]:
    rel = http_get_json(ANYTLS_GO_API_URL, token)
    raw_tag = rel.get("tag_name")
    tag = raw_tag if type(raw_tag) is str else ""
    url = rel.get("html_url", "https://github.com/anytls/anytls-go/releases")
    body = (rel.get("body") or "").strip()
    if len(body) > 1500:
        body = body[:1500] + "\n..."
    stable_ok = parse_stable_semver(tag) is not None
    return {
        "name": "anytls-go",
        "current_tracked": cur_ver,
        "latest": tag,
        "stable_tag_valid": stable_ok,
        "html_url": url,
        "is_newer": stable_ok and ver_gt(tag, cur_ver),
        "notes": body,
    }


def validate_update_entries(updates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    if not isinstance(updates, list):
        raise ValueError("updated_components must be a list")
    validated: list[dict[str, Any]] = []
    for item in updates:
        if not isinstance(item, dict):
            raise ValueError("Update entry must be an object")
        key = item.get("key")
        if type(key) is not str or key not in ALLOWED_FALLBACK_KEYS:
            raise ValueError(f"Disallowed update key in report: {key!r}")
        to_ver = item.get("to")
        if type(to_ver) is not str or not STABLE_TAG_RE.fullmatch(to_ver):
            raise ValueError(f"Refusing non-stable or unsafe target version for {key}: {to_ver!r}")
        from_ver = item.get("from", "")
        if type(from_ver) is not str or (from_ver and not STABLE_TAG_RE.fullmatch(from_ver)):
            raise ValueError(f"Invalid source version for {key}: {from_ver!r}")
        name_val = item.get("name", key)
        url_val = item.get("url", "")
        verif_val = item.get("verification", "")
        for field_name, field_val in (("name", name_val), ("url", url_val), ("verification", verif_val)):
            if type(field_val) is not str:
                raise ValueError(f"Field {field_name!r} for {key} must be a string")
        entry: dict[str, Any] = {
            "key": key,
            "name": name_val,
            "from": from_ver,
            "to": to_ver,
            "url": url_val,
            "verification": verif_val,
        }
        if key == "SINGBOX_FALLBACK_VER":
            for sha_key in ("sha256_amd64", "sha256_arm64"):
                raw_sha = item.get(sha_key)
                if type(raw_sha) is not str or not raw_sha:
                    raise ValueError(f"Missing or non-string {sha_key} for {key}")
                if not SHA256_RE.fullmatch(raw_sha):
                    raise ValueError(f"Invalid SHA-256 digest for {sha_key}: {raw_sha!r}")
                entry[sha_key] = raw_sha
        validated.append(entry)
    return validated


def replace_assignment(text: str, key: str, value: str) -> str:
    new_text, count = re.subn(
        rf'^({re.escape(key)}=")[^"]+(")',
        lambda m: f"{m.group(1)}{value}{m.group(2)}",
        text,
        count=1,
        flags=re.MULTILINE,
    )
    if count != 1:
        raise RuntimeError(f"Failed to update {key} in ss-rust.sh")
    return new_text


def apply_updates_to_files(repo_root: Path, updates: list[dict[str, Any]]) -> list[str]:
    safe_updates = validate_update_entries(updates)
    if not safe_updates:
        return []

    changed_files: list[str] = []
    sh_path = repo_root / "ss-rust.sh"
    sh_text = sh_path.read_text(encoding="utf-8")
    new_sh = sh_text
    for item in safe_updates:
        key = item["key"]
        new_ver = item["to"]
        new_sh = replace_assignment(new_sh, key, new_ver)
        if key == "SINGBOX_FALLBACK_VER":
            if item.get("sha256_amd64"):
                new_sh = replace_assignment(new_sh, "SINGBOX_FALLBACK_SHA256_AMD64", item["sha256_amd64"])
            if item.get("sha256_arm64"):
                new_sh = replace_assignment(new_sh, "SINGBOX_FALLBACK_SHA256_ARM64", item["sha256_arm64"])

    if new_sh != sh_text:
        old_lines = sh_text.splitlines()
        new_lines = new_sh.splitlines()
        if len(old_lines) != len(new_lines):
            raise RuntimeError("Unexpected line count drift while updating ss-rust.sh")
        for old_l, new_l in zip(old_lines, new_lines):
            if old_l != new_l:
                k_name = new_l.split("=", 1)[0]
                if k_name in ALLOWED_FALLBACK_KEYS:
                    ok_line = bool(re.fullmatch(r'[A-Z0-9_]+="v[0-9]+\.[0-9]+\.[0-9]+"', new_l, flags=re.ASCII))
                elif k_name in ALLOWED_SHA256_DIFF_KEYS:
                    ok_line = bool(re.fullmatch(r'[A-Z0-9_]+="[0-9a-f]{64}"', new_l, flags=re.ASCII))
                else:
                    ok_line = False
                if not ok_line:
                    raise RuntimeError(f"Disallowed modification in ss-rust.sh line: {new_l!r}")
        sh_path.write_text(new_sh, encoding="utf-8")
        changed_files.append("ss-rust.sh")

    readme_path = repo_root / "README.md"
    if readme_path.exists():
        rm_text = readme_path.read_text(encoding="utf-8")
        new_rm = rm_text
        for item in safe_updates:
            key = item["key"]
            old_ver = item["from"]
            new_ver = item["to"]
            if key == "SS_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(shadowsocks-rust[^\n]*fallback `){re.escape(old_ver)}(`)",
                    lambda m, nv=new_ver: f"{m.group(1)}{nv}{m.group(2)}",
                    new_rm,
                )
            elif key == "SINGBOX_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(sing-box[^\n]*fallback `){re.escape(old_ver)}(`)",
                    lambda m, nv=new_ver: f"{m.group(1)}{nv}{m.group(2)}",
                    new_rm,
                )
            elif key == "SNELL_V6_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(fallback `){re.escape(old_ver)}(` default)",
                    lambda m, nv=new_ver: f"{m.group(1)}{nv}{m.group(2)}",
                    new_rm,
                )
                new_rm = new_rm.replace(f"snell-server-{old_ver}-linux-", f"snell-server-{new_ver}-linux-")
            elif key == "SNELL_V5_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(fallback `){re.escape(old_ver)}(` optional)",
                    lambda m, nv=new_ver: f"{m.group(1)}{nv}{m.group(2)}",
                    new_rm,
                )
                new_rm = new_rm.replace(f"snell-server-{old_ver}-linux-", f"snell-server-{new_ver}-linux-")
        if new_rm != rm_text:
            readme_path.write_text(new_rm, encoding="utf-8")
            changed_files.append("README.md")

    return changed_files


def run_checks(
    repo_root: Path,
    smoke: bool,
    smoke_report: dict[str, Any] | Path | None = None,
) -> dict[str, Any]:
    sh_text = (repo_root / "ss-rust.sh").read_text(encoding="utf-8")
    fallbacks = read_script_fallbacks(sh_text)
    state = json.loads((repo_root / ".github" / "upstream-state.json").read_text(encoding="utf-8"))
    token = os.environ.get("GITHUB_TOKEN", "").strip()

    checks: dict[str, Any] = {}
    updated_components: list[dict[str, Any]] = []
    breaking_alerts: list[dict[str, str]] = []
    advisory_alerts: list[dict[str, str]] = []
    check_errors: list[dict[str, str]] = []

    def record_check_error(comp: str, exc: Exception) -> None:
        msg = f"Failed to check upstream `{comp}`: {exc}"
        checks[comp] = {"error": str(exc)}
        check_errors.append({"component": comp, "error": str(exc)})
        breaking_alerts.append(
            alert_with_marker(
                f"check-error-{comp}",
                f"[Upstream Watch] Check failed for {comp}",
                f"{msg}\n\nOther upstream checks continued independently.",
            )
        )

    # 1. shadowsocks-rust
    try:
        ss_info = check_shadowsocks(fallbacks["SS_FALLBACK_VER"], token)
        checks["shadowsocks_rust"] = ss_info
        if not ss_info["stable_tag_valid"]:
            breaking_alerts.append(
                alert_with_marker(
                    "ss-invalid-tag",
                    f"[Upstream Alert] shadowsocks-rust tag '{ss_info['latest']}' is not a stable vX.Y.Z tag",
                    (
                        f"Upstream `shadowsocks-rust` returned latest tag `{ss_info['latest']}` which failed "
                        f"strict `vX.Y.Z` validation.\n- Release: {ss_info['html_url']}"
                    ),
                )
            )
        elif not ss_info["assets_ok"]:
            breaking_alerts.append(
                alert_with_marker(
                    f"ss-assets-{ss_info['latest']}",
                    f"[Upstream Alert] shadowsocks-rust {ss_info['latest']} missing expected release assets",
                    (
                        f"Upstream shadowsocks-rust `{ss_info['latest']}` is missing expected musl/sha256 assets:\n"
                        f"- Missing: {', '.join(ss_info['missing_assets'])}\n"
                        f"- Release: {ss_info['html_url']}"
                    ),
                )
            )
        elif not ss_info["sha256_files_verified"]:
            breaking_alerts.append(
                alert_with_marker(
                    f"ss-sha256-{ss_info['latest']}",
                    f"[Upstream Alert] shadowsocks-rust {ss_info['latest']} .sha256 validation failed",
                    f"{ss_info['sha256_error']}\n- Release: {ss_info['html_url']}",
                )
            )
        elif ss_info["is_newer"]:
            updated_components.append(
                {
                    "key": ss_info["key"],
                    "name": ss_info["name"],
                    "from": ss_info["current"],
                    "to": ss_info["latest"],
                    "url": ss_info["html_url"],
                    "verification": "musl archives present and .sha256 checksum files verified",
                }
            )
    except Exception as exc:
        record_check_error("shadowsocks_rust", exc)

    # 2. sing-box
    try:
        sb_info = check_singbox(fallbacks["SINGBOX_FALLBACK_VER"], token, smoke=smoke)
        if not smoke and smoke_report is not None:
            try:
                raw_sr = (
                    json.loads(Path(smoke_report).read_text(encoding="utf-8"))
                    if isinstance(smoke_report, (str, Path))
                    else smoke_report
                )
                sr = validate_smoke_report(raw_sr)
                expected_sha = sb_info.get(f"sha256_{sr['go_arch']}", "")
                if sr["tag"] != sb_info["latest"]:
                    sb_info["smoke_test"] = {
                        "ran": sr["ran"],
                        "passed": False,
                        "sha256_verified": False,
                        "archive_sha256": sr["archive_sha256"],
                        "details": sanitize_single_line(
                            f"Smoke report tag {sr['tag']} does not match upstream tag {sb_info['latest']}"
                        ),
                    }
                elif not expected_sha:
                    sb_info["smoke_test"] = {
                        "ran": sr["ran"],
                        "passed": False,
                        "sha256_verified": False,
                        "archive_sha256": sr["archive_sha256"],
                        "details": sanitize_single_line(
                            f"Trusted SHA-256 digest missing for {sr['go_arch']} archive"
                        ),
                    }
                elif not sr["sha256_verified"] or sr["archive_sha256"] != expected_sha:
                    sb_info["smoke_test"] = {
                        "ran": sr["ran"],
                        "passed": False,
                        "sha256_verified": False,
                        "archive_sha256": sr["archive_sha256"],
                        "details": sanitize_single_line(
                            f"Smoke report archive SHA-256 mismatch for {sr['go_arch']}"
                        ),
                    }
                elif not sr["ran"] or not sr["passed"]:
                    sb_info["smoke_test"] = {
                        "ran": sr["ran"],
                        "passed": False,
                        "sha256_verified": True,
                        "archive_sha256": sr["archive_sha256"],
                        "details": sr["details"] or "Isolated smoke test failed",
                    }
                else:
                    sb_info["smoke_test"] = {
                        "ran": True,
                        "passed": True,
                        "sha256_verified": True,
                        "archive_sha256": sr["archive_sha256"],
                        "details": sr["details"],
                    }
            except FileNotFoundError:
                sb_info["smoke_test"] = {
                    "ran": False,
                    "passed": False,
                    "sha256_verified": False,
                    "archive_sha256": "",
                    "details": "Isolated smoke report artifact missing",
                }
            except Exception as exc:
                sb_info["smoke_test"] = {
                    "ran": False,
                    "passed": False,
                    "sha256_verified": False,
                    "archive_sha256": "",
                    "details": sanitize_single_line(f"Invalid smoke report: {exc}"),
                }
        checks["sing_box"] = sb_info
        sb_smoke = sb_info["smoke_test"]
        if not sb_info["stable_tag_valid"]:
            breaking_alerts.append(
                alert_with_marker(
                    "singbox-invalid-tag",
                    f"[Upstream Alert] sing-box tag '{sb_info['latest']}' is not a stable vX.Y.Z tag",
                    (
                        f"Upstream `sing-box` returned latest tag `{sb_info['latest']}` which failed "
                        f"strict `vX.Y.Z` validation.\n- Release: {sb_info['html_url']}"
                    ),
                )
            )
        elif not sb_info["assets_ok"]:
            breaking_alerts.append(
                alert_with_marker(
                    f"singbox-assets-{sb_info['latest']}",
                    f"[Upstream Alert] sing-box {sb_info['latest']} missing expected Linux archive assets",
                    (
                        f"Upstream sing-box `{sb_info['latest']}` is missing expected assets:\n"
                        f"- Missing: {', '.join(sb_info['missing_assets'])}\n"
                        f"- Release: {sb_info['html_url']}"
                    ),
                )
            )
        elif not sb_info["digests_valid"]:
            breaking_alerts.append(
                alert_with_marker(
                    f"singbox-digest-{sb_info['latest']}",
                    f"[Upstream Alert] sing-box {sb_info['latest']} published malformed SHA-256 digest",
                    f"One or more Linux archive assets reported a malformed `digest` field.\n- Release: {sb_info['html_url']}",
                )
            )
        elif sb_info["is_newer"] and (not sb_info["sha256_amd64"] or not sb_info["sha256_arm64"]):
            breaking_alerts.append(
                alert_with_marker(
                    f"singbox-missing-digest-{sb_info['latest']}",
                    f"[Upstream Alert] sing-box {sb_info['latest']} missing required SHA-256 digest(s)",
                    (
                        f"Upstream sing-box `{sb_info['latest']}` did not publish SHA-256 digests for both "
                        f"`amd64` and `arm64` archives. Refusing automatic fallback bump.\n"
                        f"- Release: {sb_info['html_url']}"
                    ),
                )
            )
        elif not sb_smoke["passed"]:
            breaking_alerts.append(
                alert_with_marker(
                    f"singbox-breaking-{sb_info['latest']}",
                    f"[Breaking] sing-box {sb_info['latest']} failed config compatibility check",
                    (
                        f"Smoke testing `ss-rust.sh`'s AnyTLS / WireGuard JSON templates against sing-box `{sb_info['latest']}` failed.\n"
                        f"Fallback `SINGBOX_FALLBACK_VER` was NOT updated automatically.\n\n"
                        f"- Details: `{sb_smoke['details']}`\n"
                        f"- Release: {sb_info['html_url']}"
                    ),
                )
            )
        elif sb_info["is_newer"]:
            sha_note = (
                "SHA-256 archive digest verified"
                if sb_smoke.get("sha256_verified")
                else "archive digest missing; smoke check without verified digest"
            )
            smoke_note = sb_smoke["details"] if sb_smoke.get("ran") else "smoke check skipped (--no-smoke)"
            updated_components.append(
                {
                    "key": sb_info["key"],
                    "name": sb_info["name"],
                    "from": sb_info["current"],
                    "to": sb_info["latest"],
                    "url": sb_info["html_url"],
                    "sha256_amd64": sb_info["sha256_amd64"],
                    "sha256_arm64": sb_info["sha256_arm64"],
                    "verification": f"{sha_note}; {smoke_note}",
                }
            )
    except Exception as exc:
        record_check_error("sing_box", exc)

    # 3. snell
    try:
        snell_info = check_snell(
            fallbacks["SNELL_V6_FALLBACK_VER"],
            fallbacks["SNELL_V5_FALLBACK_VER"],
            int(state.get("snell_latest_major", "6")),
        )
        checks["snell"] = snell_info
        for branch_key in ("v6", "v5"):
            s_branch = snell_info[branch_key]
            if s_branch["is_newer"]:
                updated_components.append(
                    {
                        "key": s_branch["key"],
                        "name": s_branch["name"],
                        "from": s_branch["current"],
                        "to": s_branch["latest"],
                        "url": snell_info["kb_url"],
                        "verification": "dl.nssurge.com amd64 & aarch64 zip HTTP HEAD 200 verified",
                    }
                )
        if snell_info["new_major_version"]:
            nm = snell_info["new_major_version"]
            nm_num = snell_info["new_major_num"]
            breaking_alerts.append(
                alert_with_marker(
                    f"snell-major-v{nm_num}",
                    f"[Breaking] Snell upstream released new major version v{nm_num}",
                    (
                        f"A new Snell major release (`{nm}`) was verified on `dl.nssurge.com` via Surge KB.\n"
                        f"Review configuration schema and client format changes before adding support in `ss-rust.sh`.\n\n"
                        f"- Surge KB: {snell_info['kb_url']}"
                    ),
                )
            )
    except Exception as exc:
        record_check_error("snell", exc)

    # 4. anytls-go
    try:
        anytls_go_info = check_anytls_go(state.get("anytls_go", "v0.0.0"), token)
        checks["anytls_go"] = anytls_go_info
        if anytls_go_info["is_newer"]:
            advisory_alerts.append(
                alert_with_marker(
                    f"anytls-go-{anytls_go_info['latest']}",
                    f"[Advisory] anytls-go released {anytls_go_info['latest']}",
                    (
                        f"Reference repository `anytls/anytls-go` released `{anytls_go_info['latest']}` "
                        f"(currently tracked baseline: `{anytls_go_info['current_tracked']}`).\n"
                        f"Check for any protocol or `padding_scheme` updates affecting AnyTLS.\n\n"
                        f"- Release: {anytls_go_info['html_url']}\n\n"
                        f"### Release Notes\n\n{anytls_go_info['notes']}"
                    ),
                )
            )
    except Exception as exc:
        record_check_error("anytls_go", exc)

    return {
        "checks": checks,
        "updated_components": updated_components,
        "changed_files": [],
        "breaking_alerts": breaking_alerts,
        "advisory_alerts": advisory_alerts,
        "check_errors": check_errors,
    }


def run_smoke_only() -> dict[str, Any]:
    go_arch = host_go_arch()
    resolved_valid_tag = ""
    try:
        rel = http_get_json(SINGBOX_API_URL, github_token="")
        raw_tag = rel.get("tag_name")
        tag = raw_tag if type(raw_tag) is str else ""
        if parse_stable_semver(tag) is None:
            raise RuntimeError(f"Refusing non-stable sing-box tag in smoke-only mode: {tag!r}")
        resolved_valid_tag = tag
        assets_by_name = {a.get("name", ""): a for a in rel.get("assets", [])}
        smoke_res = run_singbox_smoke_test(tag, assets_by_name)
        return validate_smoke_report(
            {
                "tag": tag,
                "go_arch": go_arch,
                "ran": smoke_res["ran"],
                "passed": smoke_res["passed"],
                "sha256_verified": smoke_res["sha256_verified"],
                "archive_sha256": smoke_res.get("archive_sha256", ""),
                "details": smoke_res["details"],
            }
        )
    except Exception as exc:
        return validate_smoke_report(
            {
                "tag": resolved_valid_tag,
                "go_arch": go_arch,
                "ran": False,
                "passed": False,
                "sha256_verified": False,
                "archive_sha256": "",
                "details": sanitize_single_line(f"Smoke check failed: {exc}", 300),
            }
        )


def main() -> int:
    parser = argparse.ArgumentParser(description="Check upstream releases for ss-rust.sh.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check-only", action="store_true", help="Run checks and output report without editing files.")
    mode.add_argument("--dry-run", action="store_true", help="Alias for --check-only.")
    mode.add_argument("--smoke-only", action="store_true", help="Download sing-box unauthenticated and output isolated smoke verdict only.")
    mode.add_argument("--apply", action="store_true", help="Run checks and apply safe fallback updates locally.")
    mode.add_argument("--apply-report", type=Path, help="Apply validated updates from an existing JSON report without running network checks.")
    parser.add_argument("--no-smoke", action="store_true", help="Skip downloading sing-box and running check -c smoke tests.")
    parser.add_argument("--smoke-report", type=Path, help="Isolated sing-box smoke verdict JSON to cross-check when --no-smoke is set.")
    parser.add_argument("--report", type=Path, help="Optional path to write JSON report.")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent

    if args.smoke_only:
        smoke_verdict = run_smoke_only()
        if args.report:
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(smoke_verdict, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(json.dumps(smoke_verdict, indent=2, ensure_ascii=False))
        return 0

    if args.apply_report is not None:
        report = json.loads(args.apply_report.read_text(encoding="utf-8"))
        changed_files = apply_updates_to_files(repo_root, report.get("updated_components", []))
        report["changed_files"] = changed_files
        if args.report:
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(json.dumps(report, indent=2, ensure_ascii=False))
        return 0

    report = run_checks(repo_root, smoke=not args.no_smoke, smoke_report=args.smoke_report)
    if args.apply and report["updated_components"]:
        report["changed_files"] = apply_updates_to_files(repo_root, report["updated_components"])

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())

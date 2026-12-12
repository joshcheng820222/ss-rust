#!/usr/bin/env python3
"""Check upstream releases for ss-rust.sh dependencies and optionally sync fallback versions."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import platform
import re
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


def parse_semver(tag: str) -> tuple[int, ...]:
    m = re.search(r"(\d+(?:\.\d+)*)", tag or "")
    if not m:
        return ()
    return tuple(int(p) for p in m.group(1).split("."))


def ver_gt(a: str, b: str) -> bool:
    pa, pb = parse_semver(a), parse_semver(b)
    if not pa or not pb:
        return False
    n = max(len(pa), len(pb))
    pa += (0,) * (n - len(pa))
    pb += (0,) * (n - len(pb))
    return pa > pb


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


def http_head_ok(url: str, timeout: int = 10) -> bool:
    req = urllib.request.Request(
        url,
        method="HEAD",
        headers={"User-Agent": "ss-rust-upstream-watch/1.0"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return 200 <= getattr(resp, "status", 200) < 400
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
    keys = [
        "SS_FALLBACK_VER",
        "SINGBOX_FALLBACK_VER",
        "SNELL_V6_FALLBACK_VER",
        "SNELL_V5_FALLBACK_VER",
    ]
    out: dict[str, str] = {}
    for k in keys:
        m = re.search(rf'^{k}="([^"]+)"', script_text, flags=re.MULTILINE)
        if not m:
            raise RuntimeError(f"Could not locate {k} in ss-rust.sh")
        out[k] = m.group(1)
    return out


def check_shadowsocks(cur_ver: str, token: str) -> dict[str, Any]:
    rel = http_get_json(SS_API_URL, token)
    tag = rel.get("tag_name", "")
    url = rel.get("html_url", "https://github.com/shadowsocks/shadowsocks-rust/releases")
    asset_names = {a.get("name", "") for a in rel.get("assets", [])}
    required = [
        f"shadowsocks-{tag}.x86_64-unknown-linux-musl.tar.xz",
        f"shadowsocks-{tag}.x86_64-unknown-linux-musl.tar.xz.sha256",
        f"shadowsocks-{tag}.aarch64-unknown-linux-musl.tar.xz",
        f"shadowsocks-{tag}.aarch64-unknown-linux-musl.tar.xz.sha256",
    ]
    missing = [name for name in required if name not in asset_names]
    return {
        "key": "SS_FALLBACK_VER",
        "name": "shadowsocks-rust",
        "current": cur_ver,
        "latest": tag,
        "html_url": url,
        "assets_ok": len(missing) == 0,
        "missing_assets": missing,
        "is_newer": ver_gt(tag, cur_ver),
    }


def run_singbox_smoke_test(tag: str, assets_by_name: dict[str, dict[str, Any]]) -> dict[str, Any]:
    go_arch = host_go_arch()
    ver_no_v = tag.lstrip("v")
    archive_name = f"sing-box-{ver_no_v}-linux-{go_arch}.tar.gz"
    asset = assets_by_name.get(archive_name)
    if not asset:
        return {"ran": False, "passed": False, "details": f"Missing archive {archive_name}"}

    download_url = asset.get("browser_download_url", "")
    digest = (asset.get("digest") or "").removeprefix("sha256:")

    with tempfile.TemporaryDirectory(prefix="singbox-smoke-") as tmpdir:
        tmp = Path(tmpdir)
        tgz = tmp / archive_name
        download_file(download_url, tgz)

        if re.fullmatch(r"[0-9a-fA-F]{64}", digest):
            actual = hashlib.sha256(tgz.read_bytes()).hexdigest()
            if actual.lower() != digest.lower():
                return {
                    "ran": True,
                    "passed": False,
                    "details": f"SHA256 mismatch for {archive_name}: expected {digest}, got {actual}",
                }

        extract_dir = tmp / "extract"
        extract_dir.mkdir(parents=True, exist_ok=True)
        with tarfile.open(tgz, "r:gz") as tf:
            tf.extractall(extract_dir)

        sb_bins = list(extract_dir.rglob("sing-box"))
        sb_bin = next((p for p in sb_bins if p.is_file()), None)
        if sb_bin is None:
            return {"ran": True, "passed": False, "details": "sing-box binary not found inside archive"}
        sb_bin.chmod(0o755)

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
            capture_output=True,
            text=True,
            check=False,
        )
        if cert_res.returncode != 0:
            return {"ran": True, "passed": False, "details": f"openssl cert generation failed: {cert_res.stderr}"}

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

        kp_res = subprocess.run([str(sb_bin), "generate", "wg-keypair"], capture_output=True, text=True, check=False)
        if kp_res.returncode != 0:
            return {"ran": True, "passed": False, "details": f"sing-box generate wg-keypair failed: {kp_res.stderr}"}
        priv_m = re.search(r"PrivateKey:\s*(\S+)", kp_res.stdout)
        pub_m = re.search(r"PublicKey:\s*(\S+)", kp_res.stdout)
        if not priv_m or not pub_m:
            return {"ran": True, "passed": False, "details": f"Unexpected wg-keypair output: {kp_res.stdout}"}

        psk = base64.b64encode(os.urandom(32)).decode("ascii")
        wg_cfg = {
            "log": {"level": "warn", "timestamp": True},
            "endpoints": [
                {
                    "type": "wireguard",
                    "tag": "wg-ep",
                    "system": False,
                    "mtu": 1280,
                    "address": ["10.66.66.1/24", "fd42:66:66::1/64"],
                    "private_key": priv_m.group(1),
                    "listen_port": 51820,
                    "peers": [
                        {
                            "public_key": pub_m.group(1),
                            "pre_shared_key": psk,
                            "allowed_ips": ["10.66.66.2/32", "fd42:66:66::2/128"],
                        }
                    ],
                }
            ],
            "outbounds": [{"type": "direct", "tag": "direct"}],
            "route": {"final": "direct"},
        }
        wg_cfg_path = tmp / "wg-singbox.json"
        wg_cfg_path.write_text(json.dumps(wg_cfg, indent=2), encoding="utf-8")

        anytls_chk = subprocess.run([str(sb_bin), "check", "-c", str(anytls_cfg_path)], capture_output=True, text=True, check=False)
        if anytls_chk.returncode != 0:
            return {
                "ran": True,
                "passed": False,
                "details": f"AnyTLS check failed: {(anytls_chk.stderr or anytls_chk.stdout).strip()}",
            }

        wg_chk = subprocess.run([str(sb_bin), "check", "-c", str(wg_cfg_path)], capture_output=True, text=True, check=False)
        if wg_chk.returncode != 0:
            return {
                "ran": True,
                "passed": False,
                "details": f"WireGuard endpoints check failed: {(wg_chk.stderr or wg_chk.stdout).strip()}",
            }

        return {"ran": True, "passed": True, "details": f"AnyTLS and WireGuard configs validated with sing-box {tag} ({go_arch})"}


def check_singbox(cur_ver: str, token: str, smoke: bool) -> dict[str, Any]:
    rel = http_get_json(SINGBOX_API_URL, token)
    tag = rel.get("tag_name", "")
    ver_no_v = tag.lstrip("v")
    url = rel.get("html_url", "https://github.com/SagerNet/sing-box/releases")
    assets_by_name = {a.get("name", ""): a for a in rel.get("assets", [])}
    required = [
        f"sing-box-{ver_no_v}-linux-amd64.tar.gz",
        f"sing-box-{ver_no_v}-linux-arm64.tar.gz",
    ]
    missing = [name for name in required if name not in assets_by_name]
    smoke_res = {"ran": False, "passed": True, "details": "skipped (--no-smoke)"}
    if smoke and not missing:
        smoke_res = run_singbox_smoke_test(tag, assets_by_name)
    return {
        "key": "SINGBOX_FALLBACK_VER",
        "name": "sing-box",
        "current": cur_ver,
        "latest": tag,
        "html_url": url,
        "assets_ok": len(missing) == 0,
        "missing_assets": missing,
        "smoke_test": smoke_res,
        "is_newer": ver_gt(tag, cur_ver),
    }


def check_snell(cur_v6: str, cur_v5: str, latest_known_major: int) -> dict[str, Any]:
    try:
        html = http_get_text(SNELL_KB_URL)
    except Exception:
        html = http_get_text(SNELL_KB_ZH_URL)

    def resolve_major(major: int, fallback: str) -> tuple[str, bool]:
        url_matches = sorted(
            set(re.findall(rf"https://dl\.nssurge\.com/snell/snell-server-(v{major}\.\d+\.\d+)-linux-", html)),
            key=parse_semver,
            reverse=True,
        )
        text_matches = sorted(
            set(re.findall(rf"\bv{major}\.\d+\.\d+\b", html)),
            key=parse_semver,
            reverse=True,
        )[:5]
        cands: list[str] = []
        for c in url_matches + text_matches + [fallback]:
            if c not in cands:
                cands.append(c)
        for cand in cands:
            ok_amd64 = http_head_ok(f"https://dl.nssurge.com/snell/snell-server-{cand}-linux-amd64.zip")
            ok_arm64 = http_head_ok(f"https://dl.nssurge.com/snell/snell-server-{cand}-linux-aarch64.zip")
            if ok_amd64 and ok_arm64:
                return cand, True
        return fallback, False

    v6_latest, v6_verified = resolve_major(6, cur_v6)
    v5_latest, v5_verified = resolve_major(5, cur_v5)

    new_major_ver = ""
    higher_cands = sorted(
        set(re.findall(r"https://dl\.nssurge\.com/snell/snell-server-(v\d+\.\d+\.\d+)-linux-", html)),
        key=parse_semver,
        reverse=True,
    )
    for cand in higher_cands:
        sem = parse_semver(cand)
        if sem and sem[0] > latest_known_major:
            if http_head_ok(f"https://dl.nssurge.com/snell/snell-server-{cand}-linux-amd64.zip"):
                new_major_ver = cand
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
        "kb_url": SNELL_KB_URL,
    }


def check_anytls_go(cur_ver: str, token: str) -> dict[str, Any]:
    rel = http_get_json(ANYTLS_GO_API_URL, token)
    tag = rel.get("tag_name", "")
    url = rel.get("html_url", "https://github.com/anytls/anytls-go/releases")
    body = (rel.get("body") or "").strip()
    if len(body) > 1500:
        body = body[:1500] + "\n..."
    return {
        "name": "anytls-go",
        "current_tracked": cur_ver,
        "latest": tag,
        "html_url": url,
        "is_newer": ver_gt(tag, cur_ver),
        "notes": body,
    }


def apply_updates_to_files(repo_root: Path, updates: list[dict[str, str]]) -> list[str]:
    if not updates:
        return []
    changed_files: list[str] = []
    sh_path = repo_root / "ss-rust.sh"
    sh_text = sh_path.read_text(encoding="utf-8")
    new_sh = sh_text
    for item in updates:
        key = item["key"]
        new_ver = item["to"]
        new_sh, count = re.subn(
            rf'^({key}=")[^"]+(")',
            rf'\g<1>{new_ver}\g<2>',
            new_sh,
            count=1,
            flags=re.MULTILINE,
        )
        if count != 1:
            raise RuntimeError(f"Failed to update {key} in ss-rust.sh")
    if new_sh != sh_text:
        sh_path.write_text(new_sh, encoding="utf-8")
        changed_files.append("ss-rust.sh")

    readme_path = repo_root / "README.md"
    if readme_path.exists():
        rm_text = readme_path.read_text(encoding="utf-8")
        new_rm = rm_text
        for item in updates:
            key = item["key"]
            old_ver = item["from"]
            new_ver = item["to"]
            if key == "SS_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(shadowsocks-rust[^\n]*fallback `){re.escape(old_ver)}(`)",
                    rf"\g<1>{new_ver}\g<2>",
                    new_rm,
                )
            elif key == "SINGBOX_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(sing-box[^\n]*fallback `){re.escape(old_ver)}(`)",
                    rf"\g<1>{new_ver}\g<2>",
                    new_rm,
                )
            elif key == "SNELL_V6_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(fallback `){re.escape(old_ver)}(` default)",
                    rf"\g<1>{new_ver}\g<2>",
                    new_rm,
                )
                new_rm = new_rm.replace(f"snell-server-{old_ver}-linux-", f"snell-server-{new_ver}-linux-")
            elif key == "SNELL_V5_FALLBACK_VER":
                new_rm = re.sub(
                    rf"(fallback `){re.escape(old_ver)}(` optional)",
                    rf"\g<1>{new_ver}\g<2>",
                    new_rm,
                )
                new_rm = new_rm.replace(f"snell-server-{old_ver}-linux-", f"snell-server-{new_ver}-linux-")
        if new_rm != rm_text:
            readme_path.write_text(new_rm, encoding="utf-8")
            changed_files.append("README.md")

    return changed_files


def main() -> int:
    parser = argparse.ArgumentParser(description="Check upstream releases for ss-rust.sh.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true", help="Report findings without editing files (default).")
    mode.add_argument("--apply", action="store_true", help="Apply safe fallback version updates to ss-rust.sh and README.md.")
    parser.add_argument("--no-smoke", action="store_true", help="Skip downloading sing-box and running check -c smoke tests.")
    parser.add_argument("--report", type=Path, help="Optional path to write JSON report.")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    sh_path = repo_root / "ss-rust.sh"
    state_path = repo_root / ".github" / "upstream-state.json"

    sh_text = sh_path.read_text(encoding="utf-8")
    fallbacks = read_script_fallbacks(sh_text)
    state = json.loads(state_path.read_text(encoding="utf-8"))
    token = os.environ.get("GITHUB_TOKEN", "").strip()

    ss_info = check_shadowsocks(fallbacks["SS_FALLBACK_VER"], token)
    sb_info = check_singbox(fallbacks["SINGBOX_FALLBACK_VER"], token, smoke=not args.no_smoke)
    snell_info = check_snell(
        fallbacks["SNELL_V6_FALLBACK_VER"],
        fallbacks["SNELL_V5_FALLBACK_VER"],
        int(state.get("snell_latest_major", "6")),
    )
    anytls_go_info = check_anytls_go(state.get("anytls_go", "v0.0.0"), token)

    updated_components: list[dict[str, str]] = []
    breaking_alerts: list[dict[str, str]] = []
    advisory_alerts: list[dict[str, str]] = []

    if not ss_info["assets_ok"]:
        breaking_alerts.append({
            "id": f"ss-assets-{ss_info['latest']}",
            "title": f"[Upstream Alert] shadowsocks-rust {ss_info['latest']} missing expected release assets",
            "body": (
                f"Upstream shadowsocks-rust `{ss_info['latest']}` is missing expected musl/sha256 assets:\n"
                f"- Missing: {', '.join(ss_info['missing_assets'])}\n"
                f"- Release: {ss_info['html_url']}\n"
            ),
        })
    elif ss_info["is_newer"]:
        updated_components.append({
            "key": ss_info["key"],
            "name": ss_info["name"],
            "from": ss_info["current"],
            "to": ss_info["latest"],
            "url": ss_info["html_url"],
        })

    sb_smoke = sb_info["smoke_test"]
    if not sb_info["assets_ok"]:
        breaking_alerts.append({
            "id": f"singbox-assets-{sb_info['latest']}",
            "title": f"[Upstream Alert] sing-box {sb_info['latest']} missing expected Linux archive assets",
            "body": (
                f"Upstream sing-box `{sb_info['latest']}` is missing expected assets:\n"
                f"- Missing: {', '.join(sb_info['missing_assets'])}\n"
                f"- Release: {sb_info['html_url']}\n"
            ),
        })
    elif sb_smoke["ran"] and not sb_smoke["passed"]:
        breaking_alerts.append({
            "id": f"singbox-breaking-{sb_info['latest']}",
            "title": f"[Breaking] sing-box {sb_info['latest']} failed config compatibility check",
            "body": (
                f"Smoke testing `ss-rust.sh`'s AnyTLS / WireGuard JSON templates against sing-box `{sb_info['latest']}` failed.\n"
                f"Fallback `SINGBOX_FALLBACK_VER` was NOT updated automatically.\n\n"
                f"- Details: `{sb_smoke['details']}`\n"
                f"- Release: {sb_info['html_url']}\n"
            ),
        })
    elif sb_info["is_newer"]:
        updated_components.append({
            "key": sb_info["key"],
            "name": sb_info["name"],
            "from": sb_info["current"],
            "to": sb_info["latest"],
            "url": sb_info["html_url"],
        })

    for branch_key in ("v6", "v5"):
        s_branch = snell_info[branch_key]
        if s_branch["is_newer"]:
            updated_components.append({
                "key": s_branch["key"],
                "name": s_branch["name"],
                "from": s_branch["current"],
                "to": s_branch["latest"],
                "url": snell_info["kb_url"],
            })

    if snell_info["new_major_version"]:
        nm = snell_info["new_major_version"]
        breaking_alerts.append({
            "id": f"snell-major-{nm}",
            "title": f"[Breaking] Snell upstream released new major version {nm}",
            "body": (
                f"A new Snell major release `{nm}` was verified on `dl.nssurge.com` via Surge KB.\n"
                f"Review configuration schema and client format changes before adding support in `ss-rust.sh`.\n\n"
                f"- Surge KB: {snell_info['kb_url']}\n"
            ),
        })

    if anytls_go_info["is_newer"]:
        advisory_alerts.append({
            "id": f"anytls-go-{anytls_go_info['latest']}",
            "title": f"[Advisory] anytls-go released {anytls_go_info['latest']}",
            "body": (
                f"Reference repository `anytls/anytls-go` released `{anytls_go_info['latest']}` "
                f"(currently tracked baseline: `{anytls_go_info['current_tracked']}`).\n"
                f"Check for any protocol or `padding_scheme` updates affecting AnyTLS.\n\n"
                f"- Release: {anytls_go_info['html_url']}\n\n"
                f"### Release Notes\n\n{anytls_go_info['notes']}\n"
            ),
        })

    changed_files: list[str] = []
    if args.apply and updated_components:
        changed_files = apply_updates_to_files(repo_root, updated_components)

    report = {
        "checks": {
            "shadowsocks_rust": ss_info,
            "sing_box": sb_info,
            "snell": snell_info,
            "anytls_go": anytls_go_info,
        },
        "updated_components": updated_components,
        "changed_files": changed_files,
        "breaking_alerts": breaking_alerts,
        "advisory_alerts": advisory_alerts,
    }

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())

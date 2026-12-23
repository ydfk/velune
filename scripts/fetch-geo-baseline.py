#!/usr/bin/env python3
"""从国内高可达 CDN 拉取并校验默认 MetaCubeX Geo 数据库基线，写入 artifacts/geo-baseline/（不提交 Git）。"""
from pathlib import Path
import argparse
import hashlib
import os
import sys
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
OUT_DIR = ROOT / "artifacts" / "geo-baseline"

MAXMIND_MAGIC = b"\xab\xcd\xefMaxMind.com"

ASSETS = [
    (
        "geoip",
        "GeoIP.dat",
        [
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://gh-proxy.com/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat",
            "https://ghfast.top/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat",
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat",
        ],
    ),
    (
        "geosite",
        "GeoSite.dat",
        [
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://gh-proxy.com/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat",
            "https://ghfast.top/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat",
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat",
        ],
    ),
    (
        "mmdb",
        "Country.mmdb",
        [
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://gh-proxy.com/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb",
            "https://ghfast.top/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb",
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb",
        ],
    ),
]


def is_plausible(kind: str, data: bytes) -> bool:
    if len(data) < 4096:
        return False
    head = data[:256].lstrip(b" \t\r\n")
    if not head or head[0] in (ord("<"), ord("{"), ord("[")):
        return False
    if kind == "mmdb":
        return MAXMIND_MAGIC in data
    return data[0] == 0x0A


def verify_existing(kind: str, filename: str) -> bool:
    target = OUT_DIR / filename
    manifest = OUT_DIR / f"{filename}.sha256"
    if not target.is_file() or not manifest.is_file():
        return False
    raw = target.read_bytes()
    expected = manifest.read_text(encoding="utf-8").strip().lower()
    actual = hashlib.sha256(raw).hexdigest()
    return actual == expected and is_plausible(kind, raw)


def download_asset(kind: str, filename: str, urls: list[str]) -> bool:
    for url in urls:
        host = url.split("/")[2]
        req = urllib.request.Request(url, headers={"User-Agent": "clash.meta/1.19.34"})
        try:
            with urllib.request.urlopen(req, timeout=25) as resp:
                if resp.status != 200:
                    print(f"[跳过] {filename} <- {host}: HTTP {resp.status}", flush=True)
                    continue
                data = resp.read(64 * 1024 * 1024 + 1)
                if len(data) > 64 * 1024 * 1024 or not is_plausible(kind, data):
                    print(f"[跳过] {filename} <- {host}: 响应内容未通过预检", flush=True)
                    continue
                digest = hashlib.sha256(data).hexdigest()
                tmp_file = OUT_DIR / f".{filename}.tmp"
                tmp_manifest = OUT_DIR / f".{filename}.sha256.tmp"
                tmp_file.write_bytes(data)
                tmp_manifest.write_text(digest, encoding="utf-8")
                os.replace(tmp_file, OUT_DIR / filename)
                os.replace(tmp_manifest, OUT_DIR / f"{filename}.sha256")
                print(f"[成功] {filename} <- {host} ({len(data)} bytes)", flush=True)
                return True
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            print(f"[失败] {filename} <- {host}: {exc}", flush=True)
    return False


def main() -> int:
    parser = argparse.ArgumentParser(description="Fetch GeoIP/GeoSite/Country.mmdb baselines from China-friendly CDNs")
    parser.add_argument("--force", action="store_true", help="强制重新下载")
    args = parser.parse_args()

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    failed = []
    for kind, filename, urls in ASSETS:
        if not args.force and verify_existing(kind, filename):
            print(f"[缓存] {filename} 已存在且校验通过，跳过下载", flush=True)
            continue
        if not download_asset(kind, filename, urls):
            failed.append(filename)
    if failed:
        print(f"[警告] 未能完成以下 Geo 基线下载：{', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

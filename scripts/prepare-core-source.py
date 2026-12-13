#!/usr/bin/env python3
"""从固定上游生成已审计并发补丁的构建副本；不修改模块缓存。"""
from pathlib import Path
import difflib
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

from core_patches import PATCH_RULES

ROOT = Path(__file__).resolve().parents[1]
MODULE = "github.com/metacubex/mihomo@v1.19.34"
EXPECTED_HASH = "5ed821bf17536b7a012506baa1fe00550451c81b7f36e291799234ccdd7940df"


def atomic_write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists() and path.read_text() == content:
        return
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as temporary:
        temporary.write(content)
        temporary.flush()
        os.fsync(temporary.fileno())
        name = temporary.name
    os.replace(name, path)


def main():
    module = json.loads(subprocess.check_output(
        ["go", "mod", "download", "-json", MODULE], cwd=ROOT/"CoreBridge", text=True
    ))
    if PATCH_RULES[0]["source"] != "log/log.go" or PATCH_RULES[0]["sha256"] != EXPECTED_HASH:
        raise SystemExit("Fixed log-source hash guard differs from patch rules")
    patched_sources = {}
    patch_differences = {}
    for rule in PATCH_RULES:
        source = Path(module["Dir"])/rule["source"]
        original = source.read_text()
        if hashlib.sha256(source.read_bytes()).hexdigest() != rule["sha256"]:
            raise SystemExit("Pinned source changed; review patch: "+rule["source"])
        base = patched_sources.get(rule["source"], original) if rule.get("baseSHA256") else original
        if rule.get("baseSHA256") and hashlib.sha256(base.encode()).hexdigest() != rule["baseSHA256"]:
            raise SystemExit("Chained patch base differs: "+rule["source"])
        if rule["source"] in patched_sources and not rule.get("baseSHA256"):
            raise SystemExit("Repeated source requires explicit chained base: "+rule["source"])
        patched = base
        for before, after, count in rule["replacements"]:
            if patched.count(before) != count:
                raise SystemExit("Patch precondition failed: "+rule["source"])
            patched = patched.replace(before, after)
        if rule.get("format"):
            patched = subprocess.check_output(["gofmt"], input=patched, text=True)
        difference = "".join(difflib.unified_diff(
            base.splitlines(True), patched.splitlines(True),
            "a/"+rule["source"], "b/"+rule["source"]
        ))
        patch_differences[rule["patch"]] = patch_differences.get(rule["patch"], "") + difference
        patched_sources[rule["source"]] = patched

    for name, difference in patch_differences.items():
        patch = ROOT/"patches/mihomo"/name
        if "--write-patch" in sys.argv:
            atomic_write(patch, difference)
        if not patch.exists() or patch.read_text() != difference:
            raise SystemExit("Checked-in patch differs from generated source: "+name)

    # Go 禁止覆盖 GOMODCACHE，使用本地构建副本和独立 modfile。
    copied = ROOT/".build/core-source/mihomo"
    if not copied.exists():
        copied.parent.mkdir(parents=True, exist_ok=True)
        temporary = Path(tempfile.mkdtemp(dir=copied.parent))
        shutil.copytree(module["Dir"], temporary/"source")
        for folder, directories, files in os.walk(temporary/"source"):
            os.chmod(folder, 0o755)
        os.replace(temporary/"source", copied)
        temporary.rmdir()
    for relative, patched in patched_sources.items():
        atomic_write(copied/relative, patched)
    # 校验构建副本仅包含已记录的补丁，拒绝残留或手工改动。
    expected = {}
    for upstream in Path(module["Dir"]).rglob("*"):
        if upstream.is_file():
            relative = str(upstream.relative_to(module["Dir"]))
            body = patched_sources[relative].encode() if relative in patched_sources else upstream.read_bytes()
            expected[relative] = hashlib.sha256(body).hexdigest()
    actual = {
        str(file.relative_to(copied)): hashlib.sha256(file.read_bytes()).hexdigest()
        for file in copied.rglob("*") if file.is_file()
    }
    if actual != expected:
        raise SystemExit("Local Mihomo build copy differs from the pinned source and approved patch")
    atomic_write(copied.parent/"source-manifest.json", json.dumps(expected, sort_keys=True, indent=2)+chr(10))

    modfile = ROOT/".build/core-source/bridge.mod"
    original_mod = (ROOT/"CoreBridge/go.mod").read_text()
    replacement = chr(10) + "replace github.com/metacubex/mihomo => " + json.dumps(str(copied)) + chr(10)
    atomic_write(modfile, original_mod + replacement)
    atomic_write(modfile.with_suffix(".sum"), (ROOT/"CoreBridge/go.sum").read_text())
    print(modfile)



if __name__ == "__main__":
    main()

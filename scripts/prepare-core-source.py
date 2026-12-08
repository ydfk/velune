#!/usr/bin/env python3
"""从固定上游生成单文件构建覆盖；不写入 Go 模块缓存或上游检出。"""
from pathlib import Path
import difflib
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile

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
    source = Path(module["Dir"])/"log/log.go"
    original = source.read_text()
    if hashlib.sha256(source.read_bytes()).hexdigest() != EXPECTED_HASH:
        raise SystemExit("Mihomo log source changed; review the atomic-level patch before building")
    patched = original
    for before, after in [
        ('"os"\n', '"os"\n\t"sync/atomic"\n'),
        ("level  = INFO", "level  atomic.Int32"),
        ("func init() {\n", "func init() {\n\tlevel.Store(int32(INFO))\n"),
        ("return level\n", "return LogLevel(level.Load())\n"),
        ("level = newLevel", "level.Store(int32(newLevel))"),
        ("data.LogLevel < level", "data.LogLevel < Level()"),
    ]:
        if patched.count(before) != 1:
            raise SystemExit("Patch precondition failed")
        patched = patched.replace(before, after)
    difference = "".join(difflib.unified_diff(
        original.splitlines(True), patched.splitlines(True), "a/log/log.go", "b/log/log.go"
    ))
    patch = ROOT/"patches/mihomo/0001-atomic-log-level.patch"
    if "--write-patch" in sys.argv:
        atomic_write(patch, difference)
    if not patch.exists() or patch.read_text() != difference:
        raise SystemExit("Checked-in patch does not match the generated source")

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
    atomic_write(copied/"log/log.go", patched)
    # 校验构建副本仅包含已记录的单文件补丁，拒绝残留或手工改动。
    expected = {}
    for upstream in Path(module["Dir"]).rglob("*"):
        if upstream.is_file():
            relative = str(upstream.relative_to(module["Dir"]))
            body = patched.encode() if relative == "log/log.go" else upstream.read_bytes()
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

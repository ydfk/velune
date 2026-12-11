#!/usr/bin/env python3
"""只读取指定模拟器中系统面板保存的合成备份，用独立 Go 验证且不输出原文。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import textwrap
import uuid

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--simulator", required=True)
parser.add_argument("--filename", required=True)
args = parser.parse_args()
uuid.UUID(args.simulator)
match = re.fullmatch(r"Velune System ([0-9A-Fa-f-]{36})\.velunebackup", args.filename)
if not match:
    raise SystemExit("Only named synthetic system-test exports are accepted")
uuid.UUID(match[1])
env = os.environ.copy()
env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
home = Path(subprocess.check_output(["xcrun", "simctl", "getenv", args.simulator, "HOME"], env=env, text=True).strip())
groups = home / "Containers/Shared/AppGroup"
# 仅定位测试给出的精确文件名，不读取其他应用文件或改动文件提供方数据库。
files = [group / "File Provider Storage" / args.filename for group in groups.iterdir()]
files = [file for file in files if file.is_file() and not file.is_symlink()]
if len(files) != 1:
    raise SystemExit("Expected exactly one saved synthetic backup in the local file provider")
result = json.loads(subprocess.check_output(["go", "run", "Prototypes/CLI/BackupVector/main.go", "verify-system-export", str(files[0])], cwd=ROOT, env=env, text=True))
source = (ROOT / "Apple/App/NodeUITestSupport.swift").read_text()
# 当前夹具是无插值的多行字面量；声明变化时明确失败，不能悄悄改用解密数据作期望值。
fixture = re.search(r'static let configuration = Data\("""\n(.*?)\n    """\.utf8\)', source, re.S)
if not fixture:
    raise SystemExit("Native fixture declaration changed; inspect the expected YAML independently")
expected = hashlib.sha256(textwrap.dedent(fixture[1]).encode("utf-8")).hexdigest()
if not result.get("passed") or result["yamlSHA256"] != expected or result["mode"] != "0600":
    raise SystemExit("System export differs from the native fixture or local permission expectation")
result.update({"simulator": args.simulator, "provider": "com.apple.FileProvider.LocalStorage", "yamlMatchesNativeFixture": True})
print(json.dumps(result, indent=2))

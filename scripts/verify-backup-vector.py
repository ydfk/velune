#!/usr/bin/env python3
"""用独立 Go/Python 标准库复核合成备份向量，不处理真实备份或口令。"""
from pathlib import Path
import hashlib
import json
import subprocess

ROOT = Path(__file__).resolve().parents[1]
expected = json.loads((ROOT / "Tests/VeluneConfigurationTests/Fixtures/backup-v1-vector.json").read_text())
actual = json.loads(subprocess.check_output(["go", "run", "Prototypes/CLI/BackupVector/main.go"], cwd=ROOT, text=True))
if actual != expected:
    raise SystemExit("FAIL: backup vector differs from independent Go output")
key = hashlib.pbkdf2_hmac("sha256", expected["password"].encode("utf-8"), bytes(range(32)), 600000, 32)
if key.hex() != expected["keyHex"]:
    raise SystemExit("FAIL: independent Python key differs")
print("PASS: independent Go AES-GCM archive and Python PBKDF2 vector")

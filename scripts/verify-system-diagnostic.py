#!/usr/bin/env python3
"""只读取专用模拟器中精确命名的合成诊断导出，独立检查允许字段和隐私边界。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--simulator", required=True)
parser.add_argument("--filename", required=True)
args = parser.parse_args()
uuid.UUID(args.simulator)
match = re.fullmatch(r"Velune Diagnostic Test ([0-9A-Fa-f-]{36})\.json", args.filename)
if not match:
    raise SystemExit("仅接受精确的合成测试诊断文件名")
uuid.UUID(match[1])
env = dict(os.environ)
env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"], env=env, text=True))["devices"]
if not any(item["udid"] == args.simulator for group in devices.values() for item in group):
    raise SystemExit("仅接受可用模拟器")
home = Path(subprocess.check_output(["xcrun", "simctl", "getenv", args.simulator, "HOME"], env=env, text=True).strip())
paths = [group / "File Provider Storage" / args.filename for group in (home / "Containers/Shared/AppGroup").iterdir()]
paths = [path for path in paths if path.is_file() and not path.is_symlink()]
if len(paths) != 1:
    raise SystemExit("预期本地文件提供方仅有一个指定测试导出")
path = paths[0]
if path.stat().st_size > 128 * 1024:
    raise SystemExit("诊断文件超限")
data = path.read_bytes()
report = json.loads(data)

def fields(value, required, optional=()):
    assert isinstance(value, dict) and set(required) <= value.keys() <= set(required) | set(optional)

fields(report, ["schemaVersion", "generatedAtMilliseconds", "environment", "host", "coreVersion", "controlProtocol", "logAccess", "entries"], ["coverage"])
assert report["schemaVersion"] == report["controlProtocol"] == 1 and report["coreVersion"] == "1.19.34"
assert report["logAccess"] == "current" and isinstance(report["generatedAtMilliseconds"], int)
fields(report["environment"], ["platform", "osMajor", "osMinor", "osPatch"], ["appVersion", "buildVersion"])
assert report["environment"]["platform"] == "iOS"
for key in ["appVersion", "buildVersion"]:
    value = report["environment"].get(key)
    assert value is None or re.fullmatch(r"[0-9]{1,4}(\.[0-9]{1,4}){0,3}", value)
fields(report["host"], ["phase", "systemStatus", "mode"], ["failure"])
assert report["host"]["mode"] == "localCore"
assert report["host"]["phase"] == "unavailable" and report["host"]["systemStatus"] == "invalid"
assert report["host"].get("failure") == "unsupportedEnvironment"
coverage = report["coverage"]
fields(coverage, ["recordedAtMilliseconds", "currentSource", "loadedOnly", "matchingAtLastRead", "retainedAtLastRead", "evictedAtLastRead", "moreAvailable", "minimumLevel"])
assert coverage["loadedOnly"] and coverage["currentSource"] and 0 <= coverage["retainedAtLastRead"] <= 256
kinds = {"runtimeStarting", "runtimeReady", "runtimeStopping", "tcp", "udp", "dns", "rule", "provider", "sniffer", "metadata", "other"}
reasons = {"none", "timeout", "refused", "tls", "resolve", "canceled", "authentication", "unknown"}
entries = report["entries"]
assert 1 <= len(entries) <= 256
for entry in entries:
    fields(entry, ["sequence", "recordedAtMilliseconds", "level", "kind", "reason"])
    assert entry["kind"] in kinds and entry["reason"] in reasons and entry["level"] in {"debug", "info", "warning", "error"}
    assert isinstance(entry["sequence"], int) and entry["sequence"] > 0
    assert isinstance(entry["recordedAtMilliseconds"], int) and entry["recordedAtMilliseconds"] > 0
assert any(entry["kind"] == "runtimeReady" for entry in entries)
assert [entry["sequence"] for entry in entries] == sorted({entry["sequence"] for entry in entries}, reverse=True)
mode = stat.S_IMODE(path.stat().st_mode)
assert mode == 0o600
print(json.dumps({"passed": True, "filename": args.filename, "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest(), "mode": "0600",
                  "entries": len(entries), "allowlistedFieldsOnly": True, "sourceMode": "localCore", "realTUNVerified": False,
                  "provider": "com.apple.FileProvider.LocalStorage"}, indent=2))

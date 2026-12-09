#!/usr/bin/env python3
"""用两个已构建的模拟器宿主验证独立合成资料库升级，不读取用户真实资料目录。"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import sqlite3
import subprocess
import time
import uuid


def run(*args, env=None):
    return subprocess.run(args, env=env, check=True, text=True, capture_output=True).stdout.strip()


def host(app):
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleIdentifier") != "dev.velune":
        raise ValueError("仅接受 Velune 正式模拟器宿主")
    binary = app / info["CFBundleExecutable"]
    return hashlib.sha256(binary.read_bytes()).hexdigest()


def encoded(value):
    return value.hex() if isinstance(value, bytes) else value


def snapshot(library):
    with sqlite3.connect(f"file:{library / 'library.sqlite'}?mode=ro", uri=True) as db:
        result = {}
        for table, fields in {
            "ZSTOREDPROFILE": ["ZORDER", "ZUPDATEDAT", "ZDIGEST", "ZETAG", "ZNAME", "ZSOURCE", "ZID", "ZREVISIONID", "ZENCODEDUSAGE"],
            "ZLIBRARYDEVICESTATE": ["ZKEY", "ZSELECTEDPROFILEID"],
            "ZSTOREDLIBRARYCHANGE": ["ZISTOMBSTONE", "ZCHANGEID", "ZPROFILEID"],
        }.items():
            result[table] = [[encoded(value) for value in row] for row in db.execute(f"SELECT {','.join(fields)} FROM {table}")]
    files = {str(path.relative_to(library)): hashlib.sha256(path.read_bytes()).hexdigest()
             for path in sorted((library / "profile-content").rglob("*.yaml"))}
    return {"models": result, "yamlSHA256": files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="专用 iOS 模拟器 UDID")
    parser.add_argument("--legacy-app", required=True, type=Path)
    parser.add_argument("--updated-app", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "--json"))["devices"]
    if not any(device["udid"] == args.device for group in devices.values() for device in group):
        raise ValueError("目标不是可用模拟器")
    old_hash, new_hash = host(args.legacy_app), host(args.updated_app)
    root_id = str(uuid.uuid4()).upper()
    env = dict(os.environ, SIMCTL_CHILD_VELUNE_UI_TEST_ROOT=root_id, SIMCTL_CHILD_VELUNE_UI_TEST_OFFLINE="1")
    previous = None
    for app in (args.legacy_app, args.updated_app):
        run("xcrun", "simctl", "install", args.device, str(app.resolve()))
        run("xcrun", "simctl", "launch", "--terminate-running-process", args.device, "dev.velune", env=env)
        container = Path(run("xcrun", "simctl", "get_app_container", args.device, "dev.velune", "data"))
        library = container / "Library/Application Support/Velune/UITests" / root_id / "library"
        deadline = time.monotonic() + 40
        while True:
            try:
                current = snapshot(library)
                ready = len(current["models"]["ZSTOREDPROFILE"]) == 1 and current["models"]["ZLIBRARYDEVICESTATE"][0][1] is not None
                if ready:
                    with sqlite3.connect(f"file:{library / 'library.sqlite'}?mode=ro", uri=True) as db:
                        columns = {row[1] for row in db.execute("PRAGMA table_info(ZSTOREDPROFILE)")}
                    if app == args.legacy_app or "ZSOURCECREDENTIALID" in columns:
                        break
            except (sqlite3.Error, IndexError, FileNotFoundError):
                pass
            if time.monotonic() > deadline:
                raise RuntimeError("合成库未完成初始化或迁移")
            time.sleep(0.25)
        run("xcrun", "simctl", "terminate", args.device, "dev.velune")
        current = snapshot(library)
        if previous is None:
            if "ZSOURCECREDENTIALID" in columns:
                raise ValueError("旧宿主已包含目标字段，不能作为历史迁移证据")
            previous = current
        else:
            if current != previous:
                raise AssertionError("升级改变了合成资料、选择、日志或 YAML")
    empty = ["ZSTOREDLIBRARYSYNCMEMBERSHIP", "ZSTOREDLIBRARYSYNCEXPORT", "ZSTOREDLIBRARYSYNCREPLICA", "ZPENDINGCREDENTIALCLEANUP", "ZSTOREDLIBRARYSYNCCONFLICT"]
    with sqlite3.connect(f"file:{library / 'library.sqlite'}?mode=ro", uri=True) as db:
        for table in empty:
            if db.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] != 0:
                raise AssertionError("升级自动创建了同步工作")
        if db.execute("SELECT ZSYNCACCOUNTDIGEST,ZSYNCACCOUNTSTORAGEID,ZSYNCSPACEID FROM ZLIBRARYDEVICESTATE").fetchall() != [(None, None, None)]:
            raise AssertionError("升级自动启用了同步空间")
        if db.execute("SELECT ZSOURCECREDENTIALID FROM ZSTOREDPROFILE").fetchall() != [(None,)]:
            raise AssertionError("旧来源凭据引用没有按兼容规则保留")
    result = {"passed": True, "fixtureOnly": True, "legacyHostSHA256": old_hash, "updatedHostSHA256": new_hash,
              "profileMetadataPreserved": True, "selectedProfilePreserved": True, "dirtyMarkerPreserved": True,
              "rawYAMLHashesPreserved": True, "newCredentialReferenceIsNil": True, "newSyncTablesEmpty": empty,
              "noAutomaticEnrollment": True, "profileCount": len(previous["models"]["ZSTOREDPROFILE"])}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()

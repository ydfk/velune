#!/usr/bin/env python3
"""历史源码用隔离插桩写库，再由当前宿主覆盖安装并以原生 UI/只读 SQL 验证保留。"""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sqlite3
import subprocess
import tarfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
TEST = "Velune-iOS-UITests/RetainedUpgradeJourneyTests/testHistoricalLibraryAndTransportRemainReadable"


def run(*args, cwd=ROOT, env=None, log=None):
    result = subprocess.run(args, cwd=cwd, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if log:
        log.write_text(result.stdout)
    if result.returncode:
        raise RuntimeError(f"command failed ({result.returncode}): {args[0]}; log={log}\n{result.stdout[-1500:]}")
    return result.stdout.strip()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def host(app):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != "dev.velune":
        raise ValueError("仅接受 Velune 正式宿主")
    if info.get("CFBundleSupportedPlatforms") != ["iPhoneSimulator"]:
        raise ValueError("仅接受模拟器产物")
    files = [app / info["CFBundleExecutable"]] + sorted(app.glob("*.dylib"))
    return {path.name: sha(path) for path in files}


def snapshot(root):
    result = {}
    for database in [root / "library/library.sqlite", *sorted((root / "sync").glob("*/*/sync.sqlite"))]:
        tables = {}
        with sqlite3.connect(f"file:{database}?mode=ro", uri=True) as db:
            names = [row[0] for row in db.execute("SELECT name FROM sqlite_master WHERE type='table'")]
            for name in sorted(names):
                if not re.fullmatch(r"Z(?:STORED|LIBRARYDEVICE|PENDINGCREDENTIAL)[A-Z0-9_]*", name):
                    continue
                fields = [row[1] for row in db.execute(f'PRAGMA table_info("{name}")') if row[1] not in {"Z_PK", "Z_ENT", "Z_OPT"}]
                rows = [[value.hex() if isinstance(value, bytes) else value for value in row]
                        for row in db.execute('SELECT ' + ','.join('"' + field + '"' for field in fields) + f' FROM "{name}"')]
                tables[name] = {"fields": fields, "rows": sorted(rows, key=lambda row: json.dumps(row, sort_keys=True))}
        result[str(database.relative_to(root))] = tables
    files = {str(path.relative_to(root)): sha(path) for path in sorted((root / "library/profile-content").rglob("*.yaml"))}
    return {"databases": result, "yamlSHA256": files}


def compare(before, after):
    if before["yamlSHA256"] != after["yamlSHA256"] or before["databases"].keys() != after["databases"].keys():
        raise AssertionError("原文或空间数据库集合发生变化")
    added = {}
    for database, tables in before["databases"].items():
        current = after["databases"][database]
        for table, old in tables.items():
            new = current[table]
            indexes = [new["fields"].index(field) for field in old["fields"]]
            projected = sorted([[row[index] for index in indexes] for row in new["rows"]], key=lambda row: json.dumps(row, sort_keys=True))
            if projected != old["rows"]:
                raise AssertionError(f"历史字段变化：{database}/{table}")
            additions = [field for field in new["fields"] if field not in old["fields"]]
            if additions:
                added[f"{database}/{table}"] = {field: [row[new["fields"].index(field)] for row in new["rows"]] for field in additions}
        for table in current.keys() - tables.keys():
            if current[table]["rows"]:
                raise AssertionError(f"自动创建了额外业务记录：{database}/{table}")
    return added


def test_run(original, target, root_id):
    data = plistlib.loads(original.read_bytes())
    # 新旧 xctestrun 格式均只改变测试进程环境，保留全部现成产品路径。
    targets = [item for config in data.get("TestConfigurations", []) for item in config.get("TestTargets", [])]
    if not targets:
        targets = [value for value in data.values() if isinstance(value, dict) and "TestBundlePath" in value]
    selected = [item for item in targets if item.get("IsUITestBundle")]
    if len(selected) != 1:
        raise ValueError("需要唯一原生 UI 测试目标")
    selected[0].setdefault("EnvironmentVariables", {})["VELUNE_UPGRADE_ROOT"] = root_id
    target.write_bytes(plistlib.dumps(data))


def legacy_build(ref, directory, device):
    commit = run("git", "rev-parse", "--verify", ref + "^{commit}")
    run("git", "merge-base", "--is-ancestor", commit, "HEAD")
    source = directory / "source"
    source.mkdir(parents=True)
    archive = subprocess.check_output(["git", "archive", "--format=tar", commit], cwd=ROOT)
    with tarfile.open(fileobj=io.BytesIO(archive)) as stream:
        # 系统 Python 可能没有 tarfile data filter；仅允许目录和普通文件，拒绝链接及越界路径。
        for member in stream.getmembers():
            if not (member.isfile() or member.isdir()):
                raise ValueError("历史归档含不支持的文件类型")
            (source / member.name).resolve().relative_to(source.resolve())
        stream.extractall(source)
    fixture = ROOT / "Tests/UpgradeFixtures/RetainedUpgradeFixture.swift"
    shutil.copy2(fixture, source / "Apple/App/RetainedUpgradeFixture.swift")
    model = source / "Apple/App/VeluneAppModel.swift"
    text = model.read_text()
    anchor = "            if let library { nodeCollection.attach(library) }"
    if text.count(anchor) != 1:
        raise ValueError("历史宿主插桩锚点不唯一")
    injection = '''
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["VELUNE_UPGRADE_SEED"] == "1",
               UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil,
               let library {
                try await RetainedUpgradeFixture.prepare(library: library, root: support)
            }
            #endif'''
    model.write_text(text.replace(anchor, anchor + injection))
    # 复用同一已验证核心库：本实验检验历史 SwiftData/同步协议，不声称重建历史内核。
    shutil.copytree(ROOT / "artifacts/core/ios-simulator", source / "artifacts/core/ios-simulator")
    run("python3", "scripts/generate-prototype-project.py", cwd=source)
    run("xcodebuild", "-quiet", "-project", "VelunePrototype.xcodeproj", "-scheme", "Velune-iOS", "-configuration", "Debug",
        "-destination", f"id={device}", "-derivedDataPath", str(directory / "derived"), "CODE_SIGNING_ALLOWED=YES", "CODE_SIGN_IDENTITY=-", "build",
        cwd=source, log=directory / "legacy-build.log")
    app = directory / "derived/Build/Products/Debug-iphonesimulator/Velune.app"
    return app, {"commit": commit, "fixtureSHA256": sha(fixture), "instrumentedHostSHA256": host(app),
                 "injectedModelSHA256": sha(model), "reusedCurrentCoreSHA256": sha(ROOT / "artifacts/core/ios-simulator/libVeluneProbe.a")}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--latest-app", type=Path, required=True)
    parser.add_argument("--xctestrun", type=Path, required=True)
    parser.add_argument("--legacy-ref", action="append", required=True, help="标签=Git提交；只构建祖先提交")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    os.environ.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    devices = json.loads(run("xcrun", "simctl", "list", "devices", "available", "--json"))["devices"]
    if not any(item["udid"] == args.device for group in devices.values() for item in group):
        raise ValueError("目标不是可用模拟器，禁止操作真实设备")
    latest_hash = host(args.latest_app)
    workspace = ROOT / ".build" / ("retained-upgrade-" + uuid.uuid4().hex)
    workspace.mkdir()
    report = {"passed": False, "fixtureOnly": True, "legacyInstrumented": True, "latestHostSHA256": latest_hash,
              "device": args.device, "workspace": str(workspace), "cases": []}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    for case in args.legacy_ref:
        name, ref = case.split("=", 1)
        if not re.fullmatch(r"[a-z0-9-]+", name):
            raise ValueError("历史标签仅允许小写字母、数字和短横线")
        directory = workspace / name
        app, provenance = legacy_build(ref, directory, args.device)
        root_id = str(uuid.uuid4()).upper()
        env = dict(os.environ, SIMCTL_CHILD_VELUNE_UI_TEST_ROOT=root_id, SIMCTL_CHILD_VELUNE_UPGRADE_SEED="1")
        run("xcrun", "simctl", "install", args.device, str(app))
        run("xcrun", "simctl", "launch", "--terminate-running-process", args.device, "dev.velune", env=env)
        container = Path(run("xcrun", "simctl", "get_app_container", args.device, "dev.velune", "data"))
        root = container / "Library/Application Support/Velune/UITests" / root_id
        deadline = time.monotonic() + 40
        while not (root / "upgrade-fixture-ready.json").exists():
            if time.monotonic() > deadline:
                raise RuntimeError(f"历史夹具未就绪：{name}")
            time.sleep(0.25)
        run("xcrun", "simctl", "terminate", args.device, "dev.velune")
        before = snapshot(root)
        (directory / "before.json").write_text(json.dumps(before, indent=2) + "\n")
        # xctestrun 放在原文件旁边，保持 __TESTROOT__ 相对产品路径有效。
        configured = args.xctestrun.parent / ("upgrade-" + root_id + ".xctestrun")
        test_run(args.xctestrun, configured, root_id)
        result = directory / "acceptance.xcresult"
        run("xcodebuild", "-quiet", "test-without-building", "-xctestrun", str(configured), "-destination", f"id={args.device}",
            "-resultBundlePath", str(result), "-only-testing:" + TEST, log=directory / "acceptance.log")
        # 测试结束进程已终止；重新解析容器，覆盖安装可能改变容器路径。
        container = Path(run("xcrun", "simctl", "get_app_container", args.device, "dev.velune", "data"))
        root = container / "Library/Application Support/Velune/UITests" / root_id
        after = snapshot(root)
        (directory / "after.json").write_text(json.dumps(after, indent=2) + "\n")
        additions = compare(before, after)
        installed = Path(run("xcrun", "simctl", "get_app_container", args.device, "dev.velune", "app"))
        if host(installed) != latest_hash:
            raise AssertionError("实际覆盖安装的宿主不是指定当前产物")
        summary = json.loads(run("xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(result), "--format", "json"))
        if summary["passedTests"] != 1 or summary["failedTests"] or summary["skippedTests"]:
            raise AssertionError("原生升级验收未实际通过")
        report["cases"].append({"name": name, **provenance, "passed": True, "rootID": root_id, "result": str(result),
                                "allHistoricalFieldsAndCiphertextPreserved": True, "rawYAMLPreserved": True,
                                "addedColumns": additions, "nativeTestsPassed": summary["passedTests"],
                                "beforeSnapshotSHA256": sha(directory / "before.json"), "afterSnapshotSHA256": sha(directory / "after.json")})
        args.output.write_text(json.dumps(report, indent=2) + "\n")
        print(f"PASS: {name} retained library and transport", flush=True)
    report["passed"] = True
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()

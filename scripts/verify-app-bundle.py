#!/usr/bin/env python3
"""检查正式宿主的扩展包装与标识，不申请签名或启动系统 VPN。"""
from pathlib import Path
import json
import os
import plistlib
import subprocess
import sys

def read_plist(path):
    with path.open("rb") as stream:
        return plistlib.load(stream)

def check(bundle, platform, distribution="standard"):
    contents = bundle / "Contents" if platform == "macos" else bundle
    main = read_plist(contents / "Info.plist")
    if main.get("CFBundleIdentifier") != "dev.velune":
        raise ValueError("host bundle identifier mismatch")
    declarations = main.get("UTExportedTypeDeclarations", [])
    backups = [item for item in declarations if item.get("UTTypeIdentifier") == "dev.velune.backup"]
    if len(backups) != 1 or "public.data" not in backups[0].get("UTTypeConformsTo", []):
        raise ValueError("encrypted backup document type missing")
    if "velunebackup" not in backups[0].get("UTTypeTagSpecification", {}).get("public.filename-extension", []):
        raise ValueError("encrypted backup extension missing")
    if any(bundle.rglob("backup-v1-vector.json")):
        raise ValueError("test backup fixture must not ship in the production host")
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    if platform == "macos":
        plugins_dir = contents / "PlugIns"
        if plugins_dir.exists() and list(plugins_dir.glob("*.appex")):
            raise ValueError("macOS bundle must not embed legacy tunnel appex")
        if (contents / "Library/SystemExtensions").exists():
            raise ValueError("unexpected system extension in macOS bundle")
        sparkle_framework = contents / "Frameworks/Sparkle.framework"
        if not sparkle_framework.exists():
            raise ValueError("missing embedded Sparkle.framework")
        if not main.get("SUFeedURL"):
            raise ValueError("missing SUFeedURL in macOS Info.plist")
        agent = read_plist(contents / "Library/LaunchAgents/dev.velune.proxy.plist")
        if agent.get("BundleProgram") != "Contents/MacOS/VeluneProxyAgent" or not (bundle / agent["BundleProgram"]).is_file():
            raise ValueError("missing local proxy agent")
        daemon = read_plist(contents / "Library/LaunchDaemons/dev.velune.tun.plist")
        if daemon.get("BundleProgram") != "Contents/MacOS/VeluneTunDaemon" or not (bundle / daemon["BundleProgram"]).is_file():
            raise ValueError("missing privileged TUN daemon")
        worker_executable = contents / "MacOS/VeluneCoreWorker"
        if not worker_executable.is_file():
            raise ValueError("missing isolated core worker")
        core_dylib = contents / "Frameworks/libVeluneCore.dylib"
        if not core_dylib.is_file():
            raise ValueError("missing embedded libVeluneCore.dylib")
        core_dylib_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(core_dylib)], env=env, text=True).strip().split()
        if core_dylib_arch != ["arm64"]:
            raise ValueError("unexpected core dylib architecture")
        core_dylib_id_lines = [
            line.strip()
            for line in subprocess.check_output(["xcrun", "otool", "-D", str(core_dylib)], env=env, text=True).splitlines()
            if line.strip()
        ]
        if len(core_dylib_id_lines) < 2 or core_dylib_id_lines[1] != "@rpath/libVeluneCore.dylib":
            raise ValueError(f"unexpected libVeluneCore.dylib install name: {core_dylib_id_lines}")
        host_link_targets = ("MacOS/Velune", "MacOS/VeluneCoreWorker", "MacOS/VeluneTunDaemon")
        for rel_exec in host_link_targets:
            exec_path = contents / rel_exec
            # Xcode Debug 构建默认启用 ENABLE_DEBUG_DYLIB，主逻辑与动态库依赖位于 Velune.debug.dylib
            if rel_exec == "MacOS/Velune" and (contents / "MacOS/Velune.debug.dylib").is_file():
                exec_path = contents / "MacOS/Velune.debug.dylib"
            linked = subprocess.check_output(["xcrun", "otool", "-L", str(exec_path)], env=env, text=True)
            if "@rpath/libVeluneCore.dylib" not in linked:
                raise ValueError(f"{exec_path.relative_to(contents)} does not link @rpath/libVeluneCore.dylib")
            if "artifacts/core" in linked:
                raise ValueError(f"{exec_path.relative_to(contents)} contains absolute artifacts/core link path")
        worker_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(worker_executable)], env=env, text=True).strip().split()
        agent_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(contents / "MacOS/VeluneProxyAgent")], env=env, text=True).strip().split()
        daemon_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(contents / "MacOS/VeluneTunDaemon")], env=env, text=True).strip().split()
        if worker_arch != ["arm64"] or agent_arch != ["arm64"] or daemon_arch != ["arm64"]:
            raise ValueError("unexpected helper architecture")
        print(json.dumps({"platform": platform, "distribution": distribution, "host": main["CFBundleIdentifier"],
                          "sparkleFrameworkPath": str(sparkle_framework.relative_to(bundle)),
                          "coreDylibPath": str(core_dylib.relative_to(bundle)),
                          "coreDylibArchitectures": core_dylib_arch,
                          "feedChannel": "private" if main.get("VelunePrivateUpdates") else "public",
                          "tunnelAppexAbsent": True,
                          "coreWorkerPath": "Contents/MacOS/VeluneCoreWorker",
                          "coreWorkerArchitectures": worker_arch,
                          "proxyAgentPath": "Contents/MacOS/VeluneProxyAgent",
                          "proxyAgentArchitectures": agent_arch,
                          "tunDaemonPath": "Contents/MacOS/VeluneTunDaemon",
                          "tunDaemonArchitectures": daemon_arch,
                          "backupDocumentType": "dev.velune.backup",
                          "testBackupFixtureAbsent": True}, indent=2))
        return
    else:
        matches = list((contents / "PlugIns").glob("*.appex"))
        if len(matches) != 2:
            raise ValueError("expected packet tunnel and widget app extensions")
        found = {}
        for ext in matches:
            ext_info = read_plist(ext / "Info.plist")
            found[ext_info.get("CFBundleIdentifier")] = (ext, ext_info)
        if "dev.velune.tunnel" not in found or "dev.velune.widget" not in found:
            raise ValueError("missing required iOS extensions (tunnel or widget)")
        extension, info = found["dev.velune.tunnel"]
        executable = extension / info["CFBundleExecutable"]
        if info.get("NSExtension", {}).get("NSExtensionPointIdentifier") != "com.apple.networkextension.packet-tunnel":
            raise ValueError("packet tunnel extension point mismatch")
        widget_ext, widget_info = found["dev.velune.widget"]
        widget_exec = widget_ext / widget_info["CFBundleExecutable"]
        if widget_info.get("NSExtension", {}).get("NSExtensionPointIdentifier") != "com.apple.widgetkit-extension":
            raise ValueError("widget extension point mismatch")
    if info.get("CFBundleIdentifier") != "dev.velune.tunnel":
        raise ValueError("provider bundle identifier mismatch")
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", str(executable)], env=env, text=True).strip().split()
    if architectures != ["arm64"]:
        raise ValueError("unexpected extension architecture")
    extra_info = {}
    if platform == "ios":
        widget_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(widget_exec)], env=env, text=True).strip().split()
        if widget_arch != ["arm64"]:
            raise ValueError("unexpected widget extension architecture")
        required_intents = {"ConnectVeluneIntent", "DisconnectVeluneIntent", "OpenVeluneToggleIntent"}
        for label, app_dir in (("host", bundle), ("widget", widget_ext)):
            actions_path = app_dir / "Metadata.appintents/extract.actionsdata"
            if not actions_path.is_file():
                raise ValueError(f"missing AppIntents metadata for {label}: {actions_path}")
            actions_data = json.loads(actions_path.read_text(encoding="utf-8"))
            action_keys = set(actions_data.get("actions", {}).keys())
            missing = sorted(required_intents - action_keys)
            if missing:
                raise ValueError(f"missing required AppIntents in {label}: {', '.join(missing)}")
        extra_info = {
            "widgetExtensionPath": str(widget_ext.relative_to(bundle)),
            "widgetArchitectures": widget_arch,
            "verifiedAppIntents": sorted(required_intents)
        }
    if platform == "macos":
        worker_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(contents / "MacOS/VeluneCoreWorker")], env=env, text=True).strip().split()
        agent_arch = subprocess.check_output(["xcrun", "lipo", "-archs", str(contents / "MacOS/VeluneProxyAgent")], env=env, text=True).strip().split()
        if worker_arch != ["arm64"] or agent_arch != ["arm64"]:
            raise ValueError("unexpected helper architecture")
        extra_info = {
            "coreWorkerPath": "Contents/MacOS/VeluneCoreWorker",
            "coreWorkerArchitectures": worker_arch,
            "proxyAgentPath": "Contents/MacOS/VeluneProxyAgent",
            "proxyAgentArchitectures": agent_arch
        }
    print(json.dumps({"platform": platform, "distribution": distribution, "host": main["CFBundleIdentifier"], "provider": info["CFBundleIdentifier"],
                      "extensionPath": str(extension.relative_to(bundle)), "architectures": architectures,
                      "backupDocumentType": "dev.velune.backup", "testBackupFixtureAbsent": True,
                      "signingAndActivationVerified": False, **extra_info}, indent=2))

if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="检查 Velune App 包结构")
    parser.add_argument("--distribution", choices=["standard", "developer-id"], default="standard")
    parser.add_argument("platform", choices=["ios", "macos"])
    parser.add_argument("bundle")
    args = parser.parse_args()
    check(Path(args.bundle), args.platform, args.distribution)

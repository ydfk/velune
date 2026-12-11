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

def check(bundle, platform):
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
    if platform == "macos":
        extension = contents / "Library/SystemExtensions/dev.velune.tunnel.systemextension"
        info = read_plist(extension / "Contents/Info.plist")
        executable = extension / "Contents/MacOS" / info["CFBundleExecutable"]
        if info.get("CFBundlePackageType") != "SYSX":
            raise ValueError("system extension packaging mismatch")
        if info.get("NetworkExtension", {}).get("NEProviderClasses", {}).get("com.apple.networkextension.packet-tunnel") is None:
            raise ValueError("system extension provider class missing")
    else:
        matches = list((contents / "PlugIns").glob("*.appex"))
        if len(matches) != 1:
            raise ValueError("exactly one packet tunnel extension is required")
        extension = matches[0]
        info = read_plist(extension / "Info.plist")
        executable = extension / info["CFBundleExecutable"]
        if info.get("NSExtension", {}).get("NSExtensionPointIdentifier") != "com.apple.networkextension.packet-tunnel":
            raise ValueError("packet tunnel extension point mismatch")
    if info.get("CFBundleIdentifier") != "dev.velune.tunnel":
        raise ValueError("provider bundle identifier mismatch")
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    architectures = subprocess.check_output(["xcrun", "lipo", "-archs", str(executable)], env=env, text=True).strip().split()
    if architectures != ["arm64"]:
        raise ValueError("unexpected extension architecture")
    print(json.dumps({"platform": platform, "host": main["CFBundleIdentifier"], "provider": info["CFBundleIdentifier"],
                      "extensionPath": str(extension.relative_to(bundle)), "architectures": architectures,
                      "backupDocumentType": "dev.velune.backup", "testBackupFixtureAbsent": True,
                      "signingAndActivationVerified": False}, indent=2))

if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in {"ios", "macos"}:
        raise SystemExit("usage: verify-app-bundle.py ios|macos /path/to/Velune.app")
    check(Path(sys.argv[2]), sys.argv[1])

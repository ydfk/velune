#!/usr/bin/env python3
"""检查明确启用 CloudKit 的构建元数据；不将此检查当作签名或联网资格验证。"""
import argparse
import json
from pathlib import Path
import plistlib

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("platform", choices=["ios", "macos"])
parser.add_argument("app", type=Path)
parser.add_argument("--container", default="iCloud.dev.velune.prototype")
args = parser.parse_args()
info_file = args.app / ("Info.plist" if args.platform == "ios" else "Contents/Info.plist")
info = plistlib.loads(info_file.read_bytes())
assert info.get("CFBundleIdentifier") == "dev.velune", "错误的正式宿主"
assert info.get("VeluneCloudContainer") == args.container, "容器没有正确注入产物"
group = info.get("VeluneSyncKeychainGroup")
assert isinstance(group, str) and group and "$(" not in group and group.endswith("dev.velune"), "共享组没有正确展开"
if args.platform == "ios":
    assert "remote-notification" in info.get("UIBackgroundModes", []), "缺少静默通知后台模式"
print(json.dumps({"platform": args.platform, "container": args.container, "keychainGroupExpanded": True,
                  "backgroundModePresent": args.platform == "ios", "signingVerified": False, "cloudNetworkVerified": False}))

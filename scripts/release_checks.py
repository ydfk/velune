"""构建输入检查与移动端分发验收，只输出检查项。"""
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def output(*args):
    return subprocess.check_output(args, cwd=ROOT, stderr=subprocess.DEVNULL, text=True).strip()


def core_ready(target):
    sdk = {"ios": "iphoneos", "ios-simulator": "iphonesimulator", "macos": "macosx"}[target]
    directory = ROOT / "artifacts/core" / target
    lib = directory / ("libVeluneCore.dylib" if target == "macos" else "libVeluneProbe.a")
    try:
        record = json.loads((directory / "build-manifest.json").read_text())
        bridge = ROOT / "CoreBridge"
        paths = [p for p in bridge.rglob("*.go") if not p.name.endswith("_test.go")]
        paths += [bridge / "go.mod", bridge / "go.sum"]
        def hashes(files):
            return {str(p.relative_to(ROOT)): digest(p) for p in files}
        tags = ["no_easytier", "with_gvisor"] if target == "macos" else ["no_easytier", "with_low_memory", "with_gvisor"]
        return (record["target"] == target and record["architecture"] == "arm64"
                and record["tags"] == tags and record["minimumOS"] == "26.0"
                and record["bridgeSources"] == hashes(paths)
                and record["patches"] == hashes((ROOT / "patches/mihomo").glob("*.patch"))
                and record["sourceManifestSHA256"] == digest(ROOT / ".build/core-source/source-manifest.json")
                and record["xcode"] == output("xcodebuild", "-version")
                and record["sdk"] == output("xcrun", "--sdk", sdk, "--show-sdk-version")
                and record["go"] == output("go", "version")
                and record["artifact"]["sha256"] == digest(lib))
    except (OSError, ValueError, KeyError, TypeError):
        return False


def ios_input(destination):
    source = Path(os.environ.get("VELUNE_IOS_HOST_INFO", "Config/Velune-iOS.plist"))
    require(source.as_posix() in ("Config/Velune-iOS.plist", "Config/Velune-Cloud-iOS.plist"), "请核对 iOS 宿主配置")
    info = plistlib.loads((ROOT / source).read_bytes())
    info["VeluneOTAManifestURL"] = os.environ["VELUNE_OTA_MANIFEST_URL"]
    destination.write_bytes(plistlib.dumps(info))


def verify_signed(app, version, build):
    devices = None
    ids = set()
    team = os.environ["APPLE_TEAM_ID"]
    for bundle in [app, *(app / "PlugIns").glob("*.appex")]:
        info = plistlib.loads((bundle / "Info.plist").read_bytes())
        ident = info["CFBundleIdentifier"]
        ids.add(ident)
        require((info["CFBundleShortVersionString"], str(info["CFBundleVersion"])) == (version, build), "宿主或扩展版本不一致")
        if bundle == app:
            require(info.get("VeluneOTAManifestURL") == os.getenv("VELUNE_OTA_MANIFEST_URL"), "内置 OTA 更新源不匹配")
        profile = plistlib.loads(output("security", "cms", "-D", "-i", bundle / "embedded.mobileprovision").encode())
        signed = plistlib.loads(output("codesign", "-d", "--entitlements", ":-", bundle).encode())
        permitted = profile["Entitlements"]
        require(team in profile["TeamIdentifier"] and signed.get("com.apple.developer.team-identifier") == team,
                "签名团队不一致")
        for entitlements in (signed, permitted):
            require(not entitlements.get("get-task-allow") and entitlements.get("application-identifier") == team + "." + ident,
                    "签名标识或分发权限异常")
            require("group.dev.velune.shared" in entitlements.get("com.apple.security.application-groups", []), "缺少共享应用组")
            if ident != "dev.velune.widget":
                require("packet-tunnel-provider" in entitlements.get("com.apple.developer.networking.networkextension", []),
                        "缺少 Network Extension 权限")
        if bundle == app:
            require(team + ".dev.velune" in signed.get("keychain-access-groups", []), "缺少钥匙串权限")
        remaining = profile["ExpirationDate"].replace(tzinfo=datetime.timezone.utc) - datetime.datetime.now(datetime.timezone.utc)
        require(remaining.total_seconds() > 0 and not profile.get("ProvisionsAllDevices"), "需要有效的 Ad Hoc 描述文件")
        if remaining.days < 30:
            print("警告：描述文件 30 天内到期")
        allowed = set(profile.get("ProvisionedDevices", []))
        devices = allowed if devices is None else devices & allowed
    require(ids == {"dev.velune", "dev.velune.widget", "dev.velune.tunnel"} and devices, "宿主和扩展没有共同授权的设备")
    print("Ad Hoc 共同授权设备数", len(devices))


if __name__ == "__main__":
    if sys.argv[1] == "plist":
        ios_input(Path(sys.argv[2]))
    elif sys.argv[1] == "signed":
        verify_signed(Path(sys.argv[2]), *sys.argv[3:])
    else:
        raise SystemExit(2)

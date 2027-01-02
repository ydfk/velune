#!/usr/bin/env bash
set -euo pipefail

# Velune iOS 未签名 IPA 打包脚本
# 产出：.build/release-ios/output/Velune-<version>-iOS-arm64-unsigned.ipa 与 .sha256

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

VERSION="${RELEASE_VERSION:-0.1.0}"
BUILD_NUMBER="${RELEASE_BUILD_NUMBER:-1}"

BUILD_DIR="${VELUNE_IOS_OUTPUT:-$ROOT/.build/release-ios}"
DERIVED_DATA="$ROOT/.build/release-cache/ios-public"
SPM_DIR="${VELUNE_SPM_DIR:-$ROOT/.build/spm-packages}"
PAYLOAD_DIR="$BUILD_DIR/payload-root/Payload"
OUTPUT_DIR="$BUILD_DIR/output"
IPA_NAME="Velune-${VERSION}-iOS-arm64-unsigned.ipa"
IPA_PATH="$OUTPUT_DIR/$IPA_NAME"

[[ "$BUILD_DIR" == "$ROOT/.build/"* && "$BUILD_DIR" != *"/../"* ]] || exit 2
rm -rf "$BUILD_DIR/payload-root"
rm -f "$IPA_PATH"
mkdir -p "$PAYLOAD_DIR" "$OUTPUT_DIR" "$SPM_DIR"

# 确保 iOS Go 内核静态库存在
if [[ ! -f "$ROOT/artifacts/core/ios/libVeluneProbe.a" || "${VELUNE_REBUILD_CORE:-0}" == "1" ]]; then
  echo "==> 构建 iOS Go 内核静态库"
  "$ROOT/scripts/build-core-probe.sh" ios
fi

echo "==> 编译 Velune-iOS (version=$VERSION, build=$BUILD_NUMBER, unsigned)"
xcodebuild build \
  -project "$ROOT/VelunePrototype.xcodeproj" \
  -scheme Velune-iOS \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED_DATA" \
  -clonedSourcePackagesDirPath "$SPM_DIR" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

BUILT_APP="$DERIVED_DATA/Build/Products/Release-iphoneos/Velune.app"
if [[ ! -d "$BUILT_APP" ]]; then
  echo "未找到编译产物: $BUILT_APP" >&2
  exit 1
fi

echo "==> 复制应用包并清理残留签名文件"
ditto "$BUILT_APP" "$PAYLOAD_DIR/Velune.app"
find "$PAYLOAD_DIR/Velune.app" -name "_CodeSignature" -type d -exec rm -rf {} +
find "$PAYLOAD_DIR/Velune.app" -name "embedded.mobileprovision" -type f -delete

echo "==> 校验主应用与扩展版本及结构"
python3 - "$PAYLOAD_DIR/Velune.app" "$VERSION" "$BUILD_NUMBER" <<'PY'
import plistlib
import sys
from pathlib import Path

app_path, expected_ver, expected_build = sys.argv[1:]
app = Path(app_path)
targets = [
    ("Velune.app", app / "Info.plist"),
    ("Velune-iOS-Tunnel.appex", app / "PlugIns/Velune-iOS-Tunnel.appex/Info.plist"),
    ("Velune-iOS-Widget.appex", app / "PlugIns/Velune-iOS-Widget.appex/Info.plist"),
]
for label, plist_path in targets:
    if not plist_path.is_file():
        raise SystemExit(f"缺少 Info.plist: {plist_path}")
    with plist_path.open("rb") as f:
        info = plistlib.load(f)
    if "VeluneOTAManifestURL" in info:
        raise SystemExit("公开包不得嵌入私有地址")
    actual_ver = str(info.get("CFBundleShortVersionString", ""))
    actual_build = str(info.get("CFBundleVersion", ""))
    if actual_ver != expected_ver or actual_build != expected_build:
        raise SystemExit(f"{label} 版本不一致: 期望 {expected_ver} ({expected_build})，实际 {actual_ver} ({actual_build})")
    print(f"    {label}: v{actual_ver} ({actual_build})")
PY

python3 "$ROOT/scripts/verify-app-bundle.py" ios "$PAYLOAD_DIR/Velune.app"

echo "==> 打包未签名 IPA: $IPA_NAME"
(
  cd "$BUILD_DIR/payload-root"
  zip -qry "$IPA_PATH" Payload
)

(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$IPA_NAME" > "${IPA_NAME}.sha256"
)

echo "==> 完成"
ls -lh "$OUTPUT_DIR"

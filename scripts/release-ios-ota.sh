#!/usr/bin/env bash
set -euo pipefail

# Velune iOS Ad Hoc OTA 打包脚本（方案一）
# 产出：
#   - .build/release-ios-ota/Velune-<version>-iOS-arm64-adhoc.ipa
#   - .build/release-ios-ota/Velune-<version>-iOS-arm64-adhoc.ipa.sha256
#   - .build/release-ios-ota/manifest.plist（符合 Apple itms-services:// 规范）
# 可选环境变量（可通过 ~/.config/velune/release.env 配置）：
#   IOS_OTA_DOWNLOAD_URL_PREFIX  例如 https://ota.example.com/velune-ota/
#   IOS_OTA_UPLOAD_CMD           上传钩子命令（传入环境变量 OTA_DIR / OTA_IPA / OTA_MANIFEST / OTA_VERSION / OTA_BUILD）
#   APPLE_TEAM_ID                Apple Developer Team ID（默认从工程或签名身份自动识别）

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

usage() {
  cat <<'EOF'
用法:
  ./scripts/release-ios-ota.sh [选项]

选项:
  --ipa PATH                   已有未签名 IPA 路径（用于 --sign-mode resign）
  --sign-mode auto|resign      签名模式：auto 使用 xcodebuild 导出 Ad Hoc；resign 重签未签名 IPA（默认 auto）
  --download-url-prefix URL    HTTPS 安装包托管前缀（默认取 IOS_OTA_DOWNLOAD_URL_PREFIX）
  --version V                  覆盖版本号（默认从 IPA 或 latest ios-v* tag 推断）
  --build-number N             覆盖构建号（默认取 HEAD 提交数）
  --output-dir PATH            输出目录（默认 .build/release-ios-ota）
  --release-notes TEXT         可选更新说明，写入 manifest.plist 的 velune-release-notes
  --manifest-only              仅生成并校验 manifest.plist（用于测试或更新托管清单）
  --skip-upload                跳过 IOS_OTA_UPLOAD_CMD 上传钩子
  --dry-run                    仅本地生成校验，不执行上传
  -h, --help                   显示帮助
EOF
}

IPA_INPUT=""
SIGN_MODE="auto"
DOWNLOAD_URL_PREFIX="${IOS_OTA_DOWNLOAD_URL_PREFIX:-}"
VERSION="${RELEASE_VERSION:-}"
BUILD_NUMBER="${RELEASE_BUILD_NUMBER:-}"
OUTPUT_DIR="$ROOT/.build/release-ios-ota"
RELEASE_NOTES=""
MANIFEST_ONLY=0
SKIP_UPLOAD=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ipa) IPA_INPUT="${2:-}"; shift 2 ;;
    --sign-mode) SIGN_MODE="${2:-}"; shift 2 ;;
    --download-url-prefix) DOWNLOAD_URL_PREFIX="${2:-}"; shift 2 ;;
    --version) VERSION="${2:-}"; shift 2 ;;
    --build-number) BUILD_NUMBER="${2:-}"; shift 2 ;;
    --output-dir) OUTPUT_DIR="${2:-}"; shift 2 ;;
    --release-notes) RELEASE_NOTES="${2:-}"; shift 2 ;;
    --manifest-only) MANIFEST_ONLY=1; shift ;;
    --skip-upload) SKIP_UPLOAD=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 2 ;;
  esac
done

case "$SIGN_MODE" in
  auto|resign) ;;
  *) echo "不支持的 --sign-mode: ${SIGN_MODE}（可选 auto、resign）" >&2; exit 2 ;;
esac

# 可选加载本机私有配置（仅填充当前尚未设置的变量）
LOCAL_ENV_FILE="${VELUNE_RELEASE_ENV_FILE:-$HOME/.config/velune/release.env}"
if [[ -f "$LOCAL_ENV_FILE" ]]; then
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line#"${raw_line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == export\ * ]] && line="${line#export }"
    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      if [[ -z "${!key:-}" ]]; then
        export "$key=$val"
      fi
    fi
  done < "$LOCAL_ENV_FILE"
fi

if [[ -z "$DOWNLOAD_URL_PREFIX" ]]; then
  DOWNLOAD_URL_PREFIX="${IOS_OTA_DOWNLOAD_URL_PREFIX:-}"
fi

if [[ -z "$VERSION" ]]; then
  latest_tag="$(git -C "$ROOT" tag -l "ios-v*" --sort=-v:refname | head -n 1 || true)"
  if [[ -n "$latest_tag" ]]; then
    VERSION="${latest_tag#ios-v}"
  else
    VERSION="0.1.0"
  fi
fi

if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
fi

mkdir -p "$OUTPUT_DIR"
IPA_NAME="Velune-${VERSION}-iOS-arm64-adhoc.ipa"
IPA_PATH="$OUTPUT_DIR/$IPA_NAME"
MANIFEST_PATH="$OUTPUT_DIR/manifest.plist"

if [[ "$MANIFEST_ONLY" -eq 0 ]]; then
  WORK_DIR="$(mktemp -d)"
  trap 'rm -rf "$WORK_DIR"' EXIT

  if [[ "$SIGN_MODE" == "auto" ]]; then
    TEAM_ID="${APPLE_TEAM_ID:-B6AA23TY3H}"
    SPM_DIR="${VELUNE_SPM_DIR:-$ROOT/.build/spm-packages}"
    ARCHIVE_PATH="$WORK_DIR/Velune-iOS.xcarchive"
    EXPORT_DIR="$WORK_DIR/export"
    EXPORT_OPTIONS="$WORK_DIR/ExportOptions.plist"

    if [[ ! -f "$ROOT/artifacts/core/ios/libVeluneProbe.a" || "${VELUNE_REBUILD_CORE:-0}" == "1" ]]; then
      echo "==> 构建 iOS Go 内核静态库"
      "$ROOT/scripts/build-core-probe.sh" ios
    fi

    cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>ad-hoc</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${TEAM_ID}</string>
  <key>compileBitcode</key>
  <false/>
  <key>stripSwiftSymbols</key>
  <true/>
</dict>
</plist>
PLIST

    echo "==> 归档 Velune-iOS (version=${VERSION}, build=${BUILD_NUMBER})"
    xcodebuild archive \
      -project "$ROOT/VelunePrototype.xcodeproj" \
      -scheme Velune-iOS \
      -configuration Release \
      -destination 'generic/platform=iOS' \
      -clonedSourcePackagesDirPath "$SPM_DIR" \
      -archivePath "$ARCHIVE_PATH" \
      -allowProvisioningUpdates \
      MARKETING_VERSION="$VERSION" \
      CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

    echo "==> 导出 Ad Hoc IPA (team=${TEAM_ID})"
    xcodebuild -exportArchive \
      -archivePath "$ARCHIVE_PATH" \
      -exportOptionsPlist "$EXPORT_OPTIONS" \
      -exportPath "$EXPORT_DIR" \
      -allowProvisioningUpdates

    exported_ipa="$(find "$EXPORT_DIR" -maxdepth 1 -name '*.ipa' | head -n 1 || true)"
    if [[ -z "$exported_ipa" || ! -s "$exported_ipa" ]]; then
      echo "导出目录中未找到 Ad Hoc IPA: ${EXPORT_DIR}" >&2
      exit 1
    fi
    cp -f "$exported_ipa" "$IPA_PATH"
  else
    if [[ -z "$IPA_INPUT" ]]; then
      IPA_INPUT="$(find "$ROOT/.build/release-ios/output" -maxdepth 1 -name 'Velune-*-unsigned.ipa' 2>/dev/null | sort -V | tail -n 1 || true)"
    fi
    if [[ -z "$IPA_INPUT" || ! -f "$IPA_INPUT" ]]; then
      echo "未找到未签名 IPA，请先运行 make release-ios ARGS=\"--dry-run\" 或传入 --ipa。" >&2
      exit 1
    fi
    echo "==> 使用 Ad Hoc 描述文件重签名: ${IPA_INPUT}"
    "$ROOT/scripts/resign-ios-ipa.sh" \
      --ipa "$IPA_INPUT" \
      --profile-type ad-hoc \
      --identity "${IOS_SIGNING_IDENTITY:-auto}" \
      --output "$IPA_PATH"
  fi

  echo "==> 校验 Ad Hoc IPA 签名与 OTA 属性（get-task-allow 必须为 false）"
  unzip -q "$IPA_PATH" -d "$WORK_DIR/verify"
  VERIFY_APP="$WORK_DIR/verify/Payload/Velune.app"
  codesign --verify --deep --strict --verbose=2 "$VERIFY_APP"
  python3 - "$VERIFY_APP" "$VERSION" "$BUILD_NUMBER" <<'PY'
import plistlib
import subprocess
import sys
from pathlib import Path

app = Path(sys.argv[1])
expected_ver, expected_build = sys.argv[2], sys.argv[3]
info = plistlib.loads((app / "Info.plist").read_bytes())
if str(info.get("CFBundleShortVersionString", "")) != expected_ver:
    raise SystemExit(f"版本号不匹配: 期望 {expected_ver}，实际 {info.get('CFBundleShortVersionString')}")
if str(info.get("CFBundleVersion", "")) != expected_build:
    raise SystemExit(f"构建号不匹配: 期望 {expected_build}，实际 {info.get('CFBundleVersion')}")
profile_path = app / "embedded.mobileprovision"
if not profile_path.is_file():
    raise SystemExit("缺少 embedded.mobileprovision")
xml = subprocess.check_output(["security", "cms", "-D", "-i", str(profile_path)], stderr=subprocess.DEVNULL)
profile = plistlib.loads(xml)
entitlements = profile.get("Entitlements", {})
if entitlements.get("get-task-allow") is True:
    raise SystemExit("当前 IPA 使用了开发证书（get-task-allow=true），无法用于 iOS OTA 分发，请改用 Ad Hoc 分发证书。")
devices = profile.get("ProvisionedDevices") or []
print(f"Ad Hoc 校验通过: v{expected_ver} ({expected_build}), 描述文件={profile.get('Name')}, 授权设备数={len(devices)}")
PY

  (
    cd "$OUTPUT_DIR"
    shasum -a 256 "$IPA_NAME" > "${IPA_NAME}.sha256"
  )
fi

if [[ -z "$DOWNLOAD_URL_PREFIX" ]]; then
  echo "警告: 未设置 IOS_OTA_DOWNLOAD_URL_PREFIX / --download-url-prefix，跳过生成 manifest.plist。" >&2
  echo "      请使用类似 --download-url-prefix https://your-host/velune-ota/ 重新运行。" >&2
  exit 1
fi

if [[ "$DOWNLOAD_URL_PREFIX" != https://* ]]; then
  echo "OTA 安装地址必须使用 HTTPS: ${DOWNLOAD_URL_PREFIX}" >&2
  exit 2
fi

PREFIX_NORM="${DOWNLOAD_URL_PREFIX%/}"
PACKAGE_URL="${PREFIX_NORM}/${IPA_NAME}"
MANIFEST_URL="${PREFIX_NORM}/manifest.plist"

echo "==> 生成 Apple OTA manifest.plist"
python3 - "$MANIFEST_PATH" "$PACKAGE_URL" "$VERSION" "$BUILD_NUMBER" "$RELEASE_NOTES" <<'PY'
import plistlib
import sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
package_url, version, build_number, notes = sys.argv[2:6]
metadata = {
    "bundle-identifier": "dev.velune",
    "bundle-version": version,
    "kind": "software",
    "title": "Velune",
    "velune-build-number": str(build_number),
}
if notes.strip():
    metadata["velune-release-notes"] = notes.strip()

payload = {
    "items": [
        {
            "assets": [
                {
                    "kind": "software-package",
                    "url": package_url,
                }
            ],
            "metadata": metadata,
        }
    ]
}
manifest_path.write_bytes(plistlib.dumps(payload, fmt=plistlib.FMT_XML))
PY

plutil -lint "$MANIFEST_PATH"

ITMS_URL="$(python3 -c 'import urllib.parse, sys; print("itms-services://?action=download-manifest&url=" + urllib.parse.quote(sys.argv[1], safe=""))' "$MANIFEST_URL")"
echo "==> OTA 产物就绪: ${OUTPUT_DIR}"
ls -lh "$OUTPUT_DIR"
echo "==> iPhone OTA 安装链接: ${ITMS_URL}"
echo "==> iPhone 设置 → 软件更新 → 私有 OTA 清单地址填写: ${MANIFEST_URL}"

if [[ "$SKIP_UPLOAD" -eq 0 && "$DRY_RUN" -eq 0 && -n "${IOS_OTA_UPLOAD_CMD:-}" ]]; then
  echo "==> 执行上传钩子 IOS_OTA_UPLOAD_CMD"
  OTA_DIR="$OUTPUT_DIR" \
  OTA_IPA="$IPA_PATH" \
  OTA_MANIFEST="$MANIFEST_PATH" \
  OTA_VERSION="$VERSION" \
  OTA_BUILD="$BUILD_NUMBER" \
    /bin/bash -lc "$IOS_OTA_UPLOAD_CMD"
fi

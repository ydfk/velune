#!/usr/bin/env bash
set -euo pipefail

# Velune iOS Ad Hoc OTA 打包脚本（方案一）
# 产出：
#   - .build/release-ios-ota/Velune-<version>-iOS-arm64-adhoc.ipa
#   - .build/release-ios-ota/Velune-<version>-iOS-arm64-adhoc.ipa.sha256
#   - .build/release-ios-ota/manifest.plist（符合 Apple itms-services:// 规范）
# 可选环境变量（可通过 ~/.config/velune/release.env 配置）：
#   IOS_OTA_DOWNLOAD_URL_PREFIX  例如 https://ota.example.com/velune-ota/
#   VELUNE_OTA_MANIFEST_URL     固定的清单入口，不随版本变化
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
  --skip-upload                兼容旧参数，本脚本仅负责本地构建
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
if [[ -f "$LOCAL_ENV_FILE" && -z "${RELEASE_CHANNEL:-}" ]]; then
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
    TEAM_ID="${APPLE_TEAM_ID:?请在本机配置 APPLE_TEAM_ID}"
    export APPLE_TEAM_ID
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
  <string>release-testing</string>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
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

    EXTRA=()
    if [[ -n "${VELUNE_OTA_MANIFEST_URL:-}" ]]; then
      # 使用独立输入文件，避免随机链接出现在命令行和受版本控制的配置中。
      python3 "$ROOT/scripts/release_checks.py" plist "$WORK_DIR/Input.plist"
      EXTRA+=("VELUNE_IOS_HOST_INFO=$WORK_DIR/Input.plist")
    fi
    echo "==> 归档 Velune-iOS (version=${VERSION}, build=${BUILD_NUMBER})"
    xcodebuild archive \
      -project "$ROOT/VelunePrototype.xcodeproj" \
      -scheme Velune-iOS \
      -configuration Release \
      -destination 'generic/platform=iOS' \
      -clonedSourcePackagesDirPath "$SPM_DIR" \
      -archivePath "$ARCHIVE_PATH" \
      -derivedDataPath "$ROOT/.build/release-cache/ios-private" \
      ${EXTRA[@]+"${EXTRA[@]}"} \
      -allowProvisioningUpdates \
      MARKETING_VERSION="$VERSION" \
      CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

    echo "==> 导出 Ad Hoc IPA"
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
      echo "未找到未签名 IPA，请使用 --ipa 指定本地未签名安装包。" >&2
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
  python3 "$ROOT/scripts/verify-app-bundle.py" ios "$VERIFY_APP"
  python3 "$ROOT/scripts/release_checks.py" signed "$VERIFY_APP" "$VERSION" "$BUILD_NUMBER"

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
  echo "OTA 安装地址必须使用 HTTPS" >&2
  exit 2
fi

PREFIX_NORM="${DOWNLOAD_URL_PREFIX%/}"
PACKAGE_URL="${PREFIX_NORM}/${IPA_NAME}"


echo "==> 生成 Apple OTA manifest.plist"
PACKAGE_URL="$PACKAGE_URL" python3 - "$MANIFEST_PATH" "$VERSION" "$BUILD_NUMBER" "$RELEASE_NOTES" <<'PY'
import plistlib
import sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
import os
package_url = os.environ["PACKAGE_URL"]
version, build_number, notes = sys.argv[2:5]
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

echo "==> OTA 清单生成完成，未执行上传"

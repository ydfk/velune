#!/usr/bin/env bash
set -euo pipefail

# Velune macOS Developer ID 独立分发版打包脚本
# 产出：Velune-<version>-macOS-arm64.dmg 与 Sparkle Ed25519 签名的 appcast.xml

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

SKIP_NOTARIZE=0
SKIP_APPCAST=0
for arg in "$@"; do
  case "$arg" in
    --skip-notarize) SKIP_NOTARIZE=1 ;;
    --skip-appcast) SKIP_APPCAST=1 ;;
    -h|--help)
      echo "用法: $0 [--skip-notarize] [--skip-appcast]"
      echo "环境变量: RELEASE_VERSION, RELEASE_BUILD_NUMBER, APPLE_TEAM_ID, MACOS_SIGNING_IDENTITY,"
      echo "         APPLE_NOTARY_API_KEY_PATH, APPLE_NOTARY_KEY_ID, APPLE_NOTARY_ISSUER_ID,"
      echo "         SPARKLE_PRIVATE_KEY, DOWNLOAD_URL_PREFIX"
      exit 0
      ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

VERSION="${RELEASE_VERSION:-0.1.0}"
BUILD_NUMBER="${RELEASE_BUILD_NUMBER:-1}"
TEAM_ID="${APPLE_TEAM_ID:-}"
SIGN_IDENTITY="${MACOS_SIGNING_IDENTITY:-}"
NOTARY_KEY_PATH="${APPLE_NOTARY_API_KEY_PATH:-}"
NOTARY_KEY_ID="${APPLE_NOTARY_KEY_ID:-}"
NOTARY_ISSUER_ID="${APPLE_NOTARY_ISSUER_ID:-}"
NOTARY_KEYCHAIN_PROFILE="${APPLE_NOTARY_KEYCHAIN_PROFILE:-}"
NOTARY_POLL_INTERVAL="${APPLE_NOTARY_POLL_INTERVAL:-15}"
NOTARY_TIMEOUT_SECONDS="${APPLE_NOTARY_TIMEOUT_SECONDS:-2400}"
SPARKLE_KEYCHAIN_ACCOUNT="${SPARKLE_KEYCHAIN_ACCOUNT:-dev.velune}"
DOWNLOAD_URL_PREFIX="${DOWNLOAD_URL_PREFIX:-https://github.com/ydfk/velune/releases/download/macos-v${VERSION}/}"

if [[ -z "$TEAM_ID" ]]; then
  echo "缺少环境变量 APPLE_TEAM_ID" >&2
  exit 1
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  echo "缺少环境变量 MACOS_SIGNING_IDENTITY" >&2
  exit 1
fi
if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  if [[ -n "$NOTARY_KEYCHAIN_PROFILE" ]]; then
    :
  else
    for name in APPLE_NOTARY_API_KEY_PATH APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID; do
      if [[ -z "${!name:-}" ]]; then
        echo "启用公证时缺少环境变量: ${name}（或设置 APPLE_NOTARY_KEYCHAIN_PROFILE）" >&2
        exit 1
      fi
    done
    if [[ ! -f "$NOTARY_KEY_PATH" ]]; then
      echo "找不到公证 API 密钥文件" >&2
      exit 1
    fi
  fi
fi
if [[ "$SKIP_APPCAST" -eq 0 && -z "${SPARKLE_PRIVATE_KEY:-}" ]]; then
  if [[ "${CI:-}" == "true" ]]; then
    echo "生成 appcast.xml 时缺少环境变量 SPARKLE_PRIVATE_KEY" >&2
    exit 1
  fi
  if ! security find-generic-password -s "https://sparkle-project.org" -a "$SPARKLE_KEYCHAIN_ACCOUNT" >/dev/null 2>&1; then
    if security find-generic-password -s "https://sparkle-project.org" -a "ed25519" >/dev/null 2>&1; then
      SPARKLE_KEYCHAIN_ACCOUNT="ed25519"
    else
      echo "未设置 SPARKLE_PRIVATE_KEY，且本机钥匙串中未找到 Sparkle 私钥（account=${SPARKLE_KEYCHAIN_ACCOUNT}）。" >&2
      exit 1
    fi
  fi
fi

BUILD_DIR="${VELUNE_MAC_OUTPUT:-$ROOT/.build/release-macos}"
ARCHIVE_PATH="$BUILD_DIR/Velune-Mac.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
DMG_STAGING="$BUILD_DIR/dmg-staging"
UPDATE_DIR="$BUILD_DIR/update"
SPM_DIR="${VELUNE_SPM_DIR:-$ROOT/.build/spm-packages}"
APP_NAME="Velune.app"
EXPORT_APP="$EXPORT_DIR/$APP_NAME"
DMG_NAME="Velune-${VERSION}-macOS-arm64.dmg"
DMG_PATH="$UPDATE_DIR/$DMG_NAME"
DEV_ID_ENTITLEMENTS="$ROOT/Config/Velune-macOS-DeveloperID.entitlements"
CORE_WORKER_ENTITLEMENTS="$ROOT/Config/VeluneCoreWorker.entitlements"
TUN_DAEMON_ENTITLEMENTS="$ROOT/Config/VeluneTunDaemon.entitlements"
EXPECTED_FEED_URL="https://github.com/ydfk/velune/releases/download/macos-appcast/appcast.xml"

if [[ "${RELEASE_CHANNEL:-public}" == private ]]; then
  EXPECTED_FEED_URL="${VELUNE_MAC_FEED:?缺少私有更新源}"
fi
[[ "$BUILD_DIR" == "$ROOT/.build/"* && "$BUILD_DIR" != *"/../"* ]] || exit 2
rm -rf "$ARCHIVE_PATH" "$EXPORT_DIR" "$DMG_STAGING" "$UPDATE_DIR"
mkdir -p "$EXPORT_DIR" "$DMG_STAGING" "$UPDATE_DIR" "$SPM_DIR"

# 确保 macOS Go 内核动态库存在
if [[ ! -f "$ROOT/artifacts/core/macos/libVeluneCore.dylib" || "${VELUNE_REBUILD_CORE:-0}" == "1" ]]; then
  echo "==> 构建 macOS Go 内核动态库"
  "$ROOT/scripts/build-core-probe.sh" macos
fi

echo "==> 归档 Velune-Mac (version=$VERSION, build=$BUILD_NUMBER)"
xcodebuild archive \
  -project "$ROOT/VelunePrototype.xcodeproj" \
  -scheme Velune-Mac \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -clonedSourcePackagesDirPath "$SPM_DIR" \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$ROOT/.build/release-cache/macos-${RELEASE_CHANNEL:-public}" \
  CODE_SIGNING_ALLOWED=NO \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  VELUNE_MAC_HOST_ENTITLEMENTS="Config/Velune-macOS-DeveloperID.entitlements"

ARCHIVE_APP="$ARCHIVE_PATH/Products/Applications/$APP_NAME"
if [[ ! -d "$ARCHIVE_APP" ]]; then
  echo "归档产物中未找到 $ARCHIVE_APP" >&2
  exit 1
fi

ditto "$ARCHIVE_APP" "$EXPORT_APP"

# Developer ID 独立分发版不嵌入受限的 Packet Tunnel appex（TN3134）
if [[ -d "$EXPORT_APP/Contents/PlugIns/Velune-Mac-Tunnel.appex" ]]; then
  echo "==> 移除 Developer ID 分发包不适用的 Velune-Mac-Tunnel.appex"
  rm -rf "$EXPORT_APP/Contents/PlugIns/Velune-Mac-Tunnel.appex"
fi
if [[ -d "$EXPORT_APP/Contents/PlugIns" ]] && [[ -z "$(ls -A "$EXPORT_APP/Contents/PlugIns")" ]]; then
  rmdir "$EXPORT_APP/Contents/PlugIns"
fi

echo "==> 校验 Info.plist 版本与 Sparkle 配置"
INFO_PLIST="$EXPORT_APP/Contents/Info.plist"
EXPECTED_FEED_URL="$EXPECTED_FEED_URL" python3 - "$INFO_PLIST" "$VERSION" "$BUILD_NUMBER" <<'PY'
import plistlib
import sys
from pathlib import Path

import os
plist_path, expected_ver, expected_build = sys.argv[1:]
expected_feed = os.environ["EXPECTED_FEED_URL"]
with Path(plist_path).open("rb") as f:
    info = plistlib.load(f)

actual_ver = str(info.get("CFBundleShortVersionString", ""))
actual_build = str(info.get("CFBundleVersion", ""))
if os.environ.get("RELEASE_CHANNEL") == "private":
    info["SUFeedURL"] = expected_feed
    info["VelunePrivateUpdates"] = True
elif info.get("VelunePrivateUpdates"):
    raise SystemExit("公开构建包含私有更新配置")
if os.environ.get("SPARKLE_PUBLIC_ED_KEY"):
    info["SUPublicEDKey"] = os.environ["SPARKLE_PUBLIC_ED_KEY"]
Path(plist_path).write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
actual_feed = str(info.get("SUFeedURL", ""))
public_key = str(info.get("SUPublicEDKey", "")).strip()

if actual_ver != expected_ver:
    raise SystemExit(f"CFBundleShortVersionString 不匹配: 期望 {expected_ver}，实际 {actual_ver}")
if actual_build != expected_build:
    raise SystemExit(f"CFBundleVersion 不匹配: 期望 {expected_build}，实际 {actual_build}")
if actual_feed != expected_feed:
    raise SystemExit("SUFeedURL 不匹配")
if not public_key or public_key.startswith("REPLACE_") or public_key.startswith("$("):
    raise SystemExit("SUPublicEDKey 未正确注入，请设置 SPARKLE_PUBLIC_ED_KEY")
print(f"Info.plist 校验通过: version={actual_ver}, build={actual_build}")
PY

sign_runtime() {
  local target="$1"
  shift
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@" "$target"
}

echo "==> 由内向外进行 Developer ID + Hardened Runtime 签名"
SPARKLE_FW="$EXPORT_APP/Contents/Frameworks/Sparkle.framework"
if [[ -d "$SPARKLE_FW" ]]; then
  SPARKLE_VER_DIR="$SPARKLE_FW/Versions/Current"
  if [[ ! -d "$SPARKLE_VER_DIR" ]]; then
    SPARKLE_VER_DIR="$SPARKLE_FW/Versions/B"
  fi
  for nested in \
    "$SPARKLE_VER_DIR/XPCServices/Downloader.xpc" \
    "$SPARKLE_VER_DIR/XPCServices/Installer.xpc" \
    "$SPARKLE_VER_DIR/Autoupdate" \
    "$SPARKLE_VER_DIR/Updater.app"; do
    if [[ -e "$nested" ]]; then
      sign_runtime "$nested"
    fi
  done
  sign_runtime "$SPARKLE_FW"
else
  echo "未找到 Sparkle.framework: $SPARKLE_FW" >&2
  exit 1
fi

CORE_DYLIB="$EXPORT_APP/Contents/Frameworks/libVeluneCore.dylib"
if [[ -f "$CORE_DYLIB" ]]; then
  sign_runtime "$CORE_DYLIB"
else
  echo "未找到 libVeluneCore.dylib: $CORE_DYLIB" >&2
  exit 1
fi

sign_runtime "$EXPORT_APP/Contents/MacOS/VeluneProxyAgent" --identifier dev.velune.proxy
sign_runtime "$EXPORT_APP/Contents/MacOS/VeluneCoreWorker" --entitlements "$CORE_WORKER_ENTITLEMENTS"
sign_runtime "$EXPORT_APP/Contents/MacOS/VeluneTunDaemon" --identifier dev.velune.tun --entitlements "$TUN_DAEMON_ENTITLEMENTS"
sign_runtime "$EXPORT_APP" --entitlements "$DEV_ID_ENTITLEMENTS"

verify_signature() {
  local target="$1"
  local label="$2"
  echo "    验证签名: $label"
  codesign --verify --strict --verbose=2 "$target"
  local details
  details="$(codesign -dv --verbose=4 "$target" 2>&1)"
  grep -q "Authority=Developer ID Application" <<< "$details" || { echo "$label 缺少 Developer ID Application 签名" >&2; exit 1; }
  grep -q "TeamIdentifier=$TEAM_ID" <<< "$details" || { echo "$label TeamIdentifier 不匹配 ($TEAM_ID)" >&2; exit 1; }
  grep -q "Timestamp=" <<< "$details" || { echo "$label 缺少安全时间戳" >&2; exit 1; }
  grep -Eq "flags=.*runtime" <<< "$details" || { echo "$label 未启用 Hardened Runtime" >&2; exit 1; }
}

echo "==> 严格验签 App 与嵌套组件"
codesign --verify --deep --strict --verbose=2 "$EXPORT_APP"
verify_signature "$EXPORT_APP" "Velune.app"
verify_signature "$EXPORT_APP/Contents/MacOS/VeluneProxyAgent" "VeluneProxyAgent"
verify_signature "$EXPORT_APP/Contents/MacOS/VeluneCoreWorker" "VeluneCoreWorker"
verify_signature "$EXPORT_APP/Contents/MacOS/VeluneTunDaemon" "VeluneTunDaemon"
verify_signature "$CORE_DYLIB" "libVeluneCore.dylib"
verify_signature "$SPARKLE_FW" "Sparkle.framework"
SPARKLE_VER_DIR="$SPARKLE_FW/Versions/Current"
[[ -d "$SPARKLE_VER_DIR" ]] || SPARKLE_VER_DIR="$SPARKLE_FW/Versions/B"
for nested in \
  "$SPARKLE_VER_DIR/XPCServices/Downloader.xpc" \
  "$SPARKLE_VER_DIR/XPCServices/Installer.xpc" \
  "$SPARKLE_VER_DIR/Autoupdate" \
  "$SPARKLE_VER_DIR/Updater.app"; do
  if [[ -e "$nested" ]]; then
    verify_signature "$nested" "$(basename "$nested")"
  fi
done

echo "==> 检查 Developer ID 应用包结构"
python3 "$ROOT/scripts/verify-app-bundle.py" --distribution developer-id macos "$EXPORT_APP"

echo "==> 生成压缩 DMG: $DMG_NAME"
ditto "$EXPORT_APP" "$DMG_STAGING/$APP_NAME"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
  -volname "Velune" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -fs APFS \
  -format ULFO \
  "$DMG_PATH"

codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
codesign --verify --verbose=2 "$DMG_PATH"

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "==> 提交 Apple 公证（轮询间隔 ${NOTARY_POLL_INTERVAL}s，超时上限 ${NOTARY_TIMEOUT_SECONDS}s）"
  SUBMIT_JSON="$UPDATE_DIR/notarytool-submit.json"
  INFO_JSON="$UPDATE_DIR/notarytool-info.json"
  NOTARY_AUTH_ARGS=()
  if [[ -n "$NOTARY_KEYCHAIN_PROFILE" ]]; then
    NOTARY_AUTH_ARGS=(--keychain-profile "$NOTARY_KEYCHAIN_PROFILE")
  else
    NOTARY_AUTH_ARGS=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
  fi

  parse_notary_field() {
    python3 -c 'import json,sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("")
    sys.exit(0)
val = d.get(sys.argv[2], "")
print("" if val is None else val)' "$1" "$2"
  }

  echo "    正在上传 DMG 至 Apple 公证服务（实时显示上传进度）…"
  SUBMIT_LOG="$BUILD_DIR/notarytool-submit.log"
  NOTARY_SUBMIT_START="$(date +%s)"
  # --progress 与 --output-format json 互斥，使用默认文本格式采集实时进度后再解析 Submission ID
  set +e
  xcrun notarytool submit "$DMG_PATH" \
    "${NOTARY_AUTH_ARGS[@]}" \
    --progress 2>&1 | tee "$SUBMIT_LOG"
  submit_rc=${PIPESTATUS[0]}
  set -e
  if [[ "$submit_rc" -ne 0 ]]; then
    echo "提交 Apple 公证失败（退出码 ${submit_rc}），详情见 ${SUBMIT_LOG}" >&2
    exit 1
  fi

  python3 - "$SUBMIT_LOG" "$SUBMIT_JSON" <<'PY'
import json
import re
import sys
from pathlib import Path

log_path, json_path = Path(sys.argv[1]), Path(sys.argv[2])
text = log_path.read_text(encoding="utf-8", errors="replace").replace("\r", "\n")
id_matches = re.findall(r"(?im)^\s*id:\s*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b", text)
status_matches = re.findall(r"(?im)^\s*status:\s*(.+?)\s*$", text)
payload = {
    "id": id_matches[-1] if id_matches else "",
    "status": status_matches[-1] if status_matches else "In Progress",
}
json_path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
PY

  NOTARY_ID="$(parse_notary_field "$SUBMIT_JSON" "id")"
  NOTARY_STATUS="$(parse_notary_field "$SUBMIT_JSON" "status")"
  upload_elapsed=$(( $(date +%s) - NOTARY_SUBMIT_START ))
  if [[ -z "$NOTARY_ID" ]]; then
    echo "未能从公证响应中解析 Submission ID：" >&2
    cat "$SUBMIT_LOG" >&2 || true
    exit 1
  fi
  echo "    已上传完成（耗时 ${upload_elapsed}s），Submission ID: ${NOTARY_ID}，初始状态: ${NOTARY_STATUS:-未知}"

  POLL_START="$(date +%s)"
  while [[ "$NOTARY_STATUS" == "In Progress" || -z "$NOTARY_STATUS" ]]; do
    elapsed=$(( $(date +%s) - POLL_START ))
    if [[ "$elapsed" -ge "$NOTARY_TIMEOUT_SECONDS" ]]; then
      echo "等待 Apple 公证超时（已等待 ${elapsed}s），可稍后手动查询: xcrun notarytool info ${NOTARY_ID}" >&2
      rm -f "$INFO_JSON"
      exit 1
    fi
    sleep "$NOTARY_POLL_INTERVAL"
    elapsed=$(( $(date +%s) - POLL_START ))
    if xcrun notarytool info "$NOTARY_ID" \
      "${NOTARY_AUTH_ARGS[@]}" \
      --output-format json > "$INFO_JSON" 2>/dev/null; then
      next_status="$(parse_notary_field "$INFO_JSON" "status")"
      if [[ -n "$next_status" ]]; then
        NOTARY_STATUS="$next_status"
        cp -f "$INFO_JSON" "$SUBMIT_JSON"
        echo "    [公证轮询] id=${NOTARY_ID} | 状态=${NOTARY_STATUS} | 已等待 ${elapsed}s"
      else
        echo "    [公证轮询] 暂未解析到状态，继续重试 | 已等待 ${elapsed}s"
      fi
    else
      echo "    [公证轮询] 查询网络抖动，继续重试 | 已等待 ${elapsed}s"
    fi
  done
  rm -f "$INFO_JSON"

  if [[ "$NOTARY_STATUS" != "Accepted" ]]; then
    echo "公证未通过 (status=${NOTARY_STATUS}, id=${NOTARY_ID})，正在拉取日志" >&2
    if [[ -n "$NOTARY_ID" ]]; then
      xcrun notarytool log "$NOTARY_ID" \
        "${NOTARY_AUTH_ARGS[@]}" \
        "$UPDATE_DIR/notarization-log.json" || true
    fi
    exit 1
  fi

  echo "==> 装订并验证公证票据"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
fi

if [[ "$SKIP_APPCAST" -eq 0 ]]; then
  echo "==> 生成 Sparkle appcast.xml"
  GENERATE_APPCAST="$SPM_DIR/artifacts/sparkle/Sparkle/bin/generate_appcast"
  if [[ ! -x "$GENERATE_APPCAST" ]]; then
    GENERATE_APPCAST="$(find "$SPM_DIR" -type f -name generate_appcast -perm -111 | head -n 1 || true)"
  fi
  if [[ -z "$GENERATE_APPCAST" || ! -x "$GENERATE_APPCAST" ]]; then
    echo "未找到 Sparkle generate_appcast 工具（查找目录: ${SPM_DIR}）" >&2
    exit 1
  fi

  generate_feed() {
  if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
    # 显式传入场景：仅通过 stdin 传入私钥，绝不写入明文文件或输出到日志
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$GENERATE_APPCAST" \
      --ed-key-file - \
      --maximum-versions 1 \
      --download-url-prefix "$DOWNLOAD_URL_PREFIX" \
      "$UPDATE_DIR"
  else
    # 本地发版场景：直接读取本机登录钥匙串中的 Sparkle Ed25519 私钥，无需明文落盘
    echo "    使用本机钥匙串中的 Sparkle 私钥"
    "$GENERATE_APPCAST" \
      --account "$SPARKLE_KEYCHAIN_ACCOUNT" \
      --maximum-versions 1 \
      --download-url-prefix "$DOWNLOAD_URL_PREFIX" \
      "$UPDATE_DIR"
  fi

  }
  # 私有地址可能包含在工具的诊断信息中。
  if ! generate_feed >/dev/null 2>&1; then
    echo "Sparkle 清单生成失败，请核对公钥与签名权限" >&2
    exit 1
  fi
  APPCAST_PATH="$UPDATE_DIR/appcast.xml"
  if [[ ! -s "$APPCAST_PATH" ]]; then
    echo "appcast.xml 未生成或为空" >&2
    exit 1
  fi
  if ! grep -q 'sparkle:edSignature=' "$APPCAST_PATH"; then
    echo "appcast.xml 缺少 Ed25519 签名" >&2
    exit 1
  fi
  if ! grep -q "$DMG_NAME" "$APPCAST_PATH"; then
    echo "appcast.xml 未引用当前 DMG 文件名: $DMG_NAME" >&2
    exit 1
  fi
  if ! grep -q "<sparkle:version>${BUILD_NUMBER}</sparkle:version>" "$APPCAST_PATH"; then
    echo "appcast.xml 构建号与本次构建不一致（期望 ${BUILD_NUMBER}）" >&2
    exit 1
  fi
fi

echo "==> 打包完成"
ls -lh "$UPDATE_DIR"

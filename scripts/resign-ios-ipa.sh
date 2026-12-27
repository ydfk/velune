#!/usr/bin/env bash
set -euo pipefail

# 使用纯 macOS / Xcode 官方工具链重签名 Velune 未签名 IPA（零第三方依赖）
# 支持从本机 Xcode 描述文件缓存自动匹配宿主、Tunnel 与 Widget 三个 .mobileprovision

usage() {
  cat <<'EOF'
用法:
  ./scripts/resign-ios-ipa.sh --ipa <unsigned.ipa> --identity "<Apple Development/Distribution ...>" [选项]

必选参数:
  --ipa PATH                  未签名 IPA 文件路径
  --identity NAME             钥匙串中的签名身份名称（可用 `security find-identity -v -p codesigning` 查看）

可选参数:
  --output PATH               输出已签名 IPA 路径（默认在输入同目录生成 *-signed.ipa）
  --app-profile PATH          主应用 .mobileprovision 路径（不传则自动从本机 Xcode 缓存匹配）
  --tunnel-profile PATH       Tunnel 扩展 .mobileprovision 路径
  --widget-profile PATH       Widget 扩展 .mobileprovision 路径
  --bundle-id-prefix PREFIX   自定义 Bundle ID 前缀（默认 dev.velune）
  --install UDID              签名后直接通过 xcrun devicectl 安装到指定设备
  -h, --help                  显示帮助
EOF
}

IPA_INPUT=""
SIGN_IDENTITY=""
OUTPUT_IPA=""
APP_PROFILE=""
TUNNEL_PROFILE=""
WIDGET_PROFILE=""
BUNDLE_PREFIX="dev.velune"
INSTALL_UDID=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ipa) IPA_INPUT="${2:-}"; shift 2 ;;
    --identity) SIGN_IDENTITY="${2:-}"; shift 2 ;;
    --output) OUTPUT_IPA="${2:-}"; shift 2 ;;
    --app-profile) APP_PROFILE="${2:-}"; shift 2 ;;
    --tunnel-profile) TUNNEL_PROFILE="${2:-}"; shift 2 ;;
    --widget-profile) WIDGET_PROFILE="${2:-}"; shift 2 ;;
    --bundle-id-prefix) BUNDLE_PREFIX="${2:-}"; shift 2 ;;
    --install) INSTALL_UDID="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ -z "$IPA_INPUT" || ! -f "$IPA_INPUT" ]]; then
  echo "请提供有效的 --ipa 文件路径" >&2
  exit 2
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  echo "请提供 --identity，可通过以下命令查看本机可用签名身份：" >&2
  echo "  security find-identity -v -p codesigning" >&2
  exit 2
fi

if [[ -z "$OUTPUT_IPA" ]]; then
  base="${IPA_INPUT%.ipa}"
  OUTPUT_IPA="${base%-unsigned}-signed.ipa"
fi

APP_BUNDLE_ID="$BUNDLE_PREFIX"
TUNNEL_BUNDLE_ID="${BUNDLE_PREFIX}.tunnel"
WIDGET_BUNDLE_ID="${BUNDLE_PREFIX}.widget"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

find_profile_for_bundle_id() {
  local target_id="$1"
  python3 - "$target_id" <<'PY'
import os
import plistlib
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

target_id = sys.argv[1]
search_dirs = [
    Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    Path.home() / "Library/MobileDevice/Provisioning Profiles",
]
matches = []
now = datetime.now(timezone.utc)
for directory in search_dirs:
    if not directory.is_dir():
        continue
    for profile in directory.glob("*.mobileprovision"):
        try:
            xml = subprocess.check_output(
                ["security", "cms", "-D", "-i", str(profile)],
                stderr=subprocess.DEVNULL,
            )
            data = plistlib.loads(xml)
            app_id = str(data.get("Entitlements", {}).get("application-identifier", ""))
            # application-identifier 形如 <TEAMID>.<bundle_id>
            if not app_id.endswith("." + target_id):
                continue
            exp = data.get("ExpirationDate")
            if isinstance(exp, datetime):
                if exp.tzinfo is None:
                    exp = exp.replace(tzinfo=timezone.utc)
                if exp < now:
                    continue
                exp_ts = exp.timestamp()
            else:
                exp_ts = 0.0
            matches.append((exp_ts, profile.stat().st_mtime, str(profile)))
        except Exception:
            continue

if not matches:
    raise SystemExit(1)
matches.sort(reverse=True)
print(matches[0][2])
PY
}

resolve_profile() {
  local explicit="$1"
  local bundle_id="$2"
  local label="$3"
  if [[ -n "$explicit" ]]; then
    if [[ ! -f "$explicit" ]]; then
      echo "找不到 $label 描述文件: $explicit" >&2
      exit 1
    fi
    echo "$explicit"
    return
  fi
  local auto=""
  if auto="$(find_profile_for_bundle_id "$bundle_id" 2>/dev/null)" && [[ -n "$auto" ]]; then
    echo "$auto"
    return
  fi
  echo "未在本机 Xcode 缓存中找到匹配 $bundle_id 的有效描述文件。" >&2
  echo "请先用 Xcode 打开工程并为该 Target 完成一次签名（会自动下载描述文件），或通过参数显式传入 .mobileprovision。" >&2
  exit 1
}

APP_PROFILE="$(resolve_profile "$APP_PROFILE" "$APP_BUNDLE_ID" "主应用")"
TUNNEL_PROFILE="$(resolve_profile "$TUNNEL_PROFILE" "$TUNNEL_BUNDLE_ID" "Tunnel 扩展")"
WIDGET_PROFILE="$(resolve_profile "$WIDGET_PROFILE" "$WIDGET_BUNDLE_ID" "Widget 扩展")"

echo "==> 匹配到的描述文件"
echo "    主应用 ($APP_BUNDLE_ID): $APP_PROFILE"
echo "    Tunnel ($TUNNEL_BUNDLE_ID): $TUNNEL_PROFILE"
echo "    Widget ($WIDGET_BUNDLE_ID): $WIDGET_PROFILE"

echo "==> 解压未签名 IPA"
unzip -q "$IPA_INPUT" -d "$WORK_DIR/extracted"
APP_DIR="$WORK_DIR/extracted/Payload/Velune.app"
TUNNEL_DIR="$APP_DIR/PlugIns/Velune-iOS-Tunnel.appex"
WIDGET_DIR="$APP_DIR/PlugIns/Velune-iOS-Widget.appex"

if [[ ! -d "$APP_DIR" || ! -d "$TUNNEL_DIR" || ! -d "$WIDGET_DIR" ]]; then
  echo "IPA 结构不完整，缺少主应用或 Tunnel/Widget 扩展。" >&2
  exit 1
fi

extract_entitlements() {
  local profile="$1"
  local out_plist="$2"
  security cms -D -i "$profile" > "$WORK_DIR/tmp-profile.plist"
  plutil -extract Entitlements xml1 -o "$out_plist" "$WORK_DIR/tmp-profile.plist"
}

sign_bundle() {
  local target="$1"
  local profile="$2"
  local bundle_id="$3"
  local plist_file="$target/Info.plist"
  local entitlements="$WORK_DIR/$(basename "$target").entitlements"

  plutil -replace CFBundleIdentifier -string "$bundle_id" "$plist_file"
  cp -f "$profile" "$target/embedded.mobileprovision"
  extract_entitlements "$profile" "$entitlements"
  codesign --force --sign "$SIGN_IDENTITY" --entitlements "$entitlements" --timestamp=none "$target"
}

echo "==> 由内向外重签名"
sign_bundle "$TUNNEL_DIR" "$TUNNEL_PROFILE" "$TUNNEL_BUNDLE_ID"
sign_bundle "$WIDGET_DIR" "$WIDGET_PROFILE" "$WIDGET_BUNDLE_ID"
sign_bundle "$APP_DIR" "$APP_PROFILE" "$APP_BUNDLE_ID"

echo "==> 校验签名完整性"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "==> 重新打包已签名 IPA: $OUTPUT_IPA"
rm -f "$OUTPUT_IPA"
(
  cd "$WORK_DIR/extracted"
  zip -qry "$OUTPUT_IPA" Payload
)

if [[ -n "$INSTALL_UDID" ]]; then
  echo "==> 安装到设备 $INSTALL_UDID"
  xcrun devicectl device install app --device "$INSTALL_UDID" "$APP_DIR"
fi

echo "==> 重签名完成: $OUTPUT_IPA"
echo "    可将此 IPA 或直接拖入 Xcode → Window → Devices and Simulators 安装到你的 iPhone。"

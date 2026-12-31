#!/usr/bin/env bash
set -euo pipefail

# Velune iOS 无线直推真机覆盖安装脚本（方案三）
# 通过 Xcode 官方工具链重签名（Apple Development）并调用 xcrun devicectl 无线覆盖安装到已配对实体 iPhone。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

usage() {
  cat <<'EOF'
用法:
  ./scripts/install-ios-device.sh [选项]

选项:
  --ipa PATH           指定未签名 IPA 路径（默认复用最新 .build/release-ios/output/Velune-*-unsigned.ipa）
  --build              强制先重新编译生成最新未签名 IPA（复用未变更的 Go 内核静态库）
  --device ID_OR_NAME  指定目标实体 iPhone 的 UDID 或设备名（默认读取 IOS_DEVICE_ID 或自动选唯一已配对设备）
  --identity NAME      签名身份名称（默认 auto，自动选取 Apple Development 证书）
  --launch             安装完成后自动启动 dev.velune
  --dry-run            完成设备探测、重签名与严格验签，跳过向真实 iPhone 写入安装
  -h, --help           显示帮助
EOF
}

IPA_INPUT=""
FORCE_BUILD=0
DEVICE_SELECTOR=""
SIGN_IDENTITY="${IOS_SIGNING_IDENTITY:-auto}"
LAUNCH_AFTER=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ipa) IPA_INPUT="${2:-}"; shift 2 ;;
    --build) FORCE_BUILD=1; shift ;;
    --device) DEVICE_SELECTOR="${2:-}"; shift 2 ;;
    --identity) SIGN_IDENTITY="${2:-}"; shift 2 ;;
    --launch) LAUNCH_AFTER=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage; exit 2 ;;
  esac
done

# 可选加载本机私有配置（支持 IOS_DEVICE_ID / IOS_SIGNING_IDENTITY）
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

if [[ -z "$DEVICE_SELECTOR" && -n "${IOS_DEVICE_ID:-}" ]]; then
  DEVICE_SELECTOR="$IOS_DEVICE_ID"
fi

if [[ "$FORCE_BUILD" -eq 1 ]]; then
  latest_tag="$(git -C "$ROOT" tag -l "ios-v*" --sort=-v:refname | head -n 1 || true)"
  build_ver="${RELEASE_VERSION:-${latest_tag#ios-v}}"
  [[ -n "$build_ver" ]] || build_ver="0.1.0"
  build_num="${RELEASE_BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
  echo "==> 编译最新未签名 iOS IPA (v${build_ver} #${build_num})"
  RELEASE_VERSION="$build_ver" RELEASE_BUILD_NUMBER="$build_num" "$ROOT/scripts/release-ios-unsigned.sh"
fi

if [[ -z "$IPA_INPUT" ]]; then
  IPA_INPUT="$(find "$ROOT/.build/release-ios/output" -maxdepth 1 -name 'Velune-*-unsigned.ipa' 2>/dev/null | sort -V | tail -n 1 || true)"
fi

if [[ -z "$IPA_INPUT" || ! -f "$IPA_INPUT" ]]; then
  echo "==> 未发现本地未签名 IPA，先自动执行编译"
  latest_tag="$(git -C "$ROOT" tag -l "ios-v*" --sort=-v:refname | head -n 1 || true)"
  build_ver="${RELEASE_VERSION:-${latest_tag#ios-v}}"
  [[ -n "$build_ver" ]] || build_ver="0.1.0"
  build_num="${RELEASE_BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
  RELEASE_VERSION="$build_ver" RELEASE_BUILD_NUMBER="$build_num" "$ROOT/scripts/release-ios-unsigned.sh"
  IPA_INPUT="$(find "$ROOT/.build/release-ios/output" -maxdepth 1 -name 'Velune-*-unsigned.ipa' 2>/dev/null | sort -V | tail -n 1 || true)"
fi

if [[ -z "$IPA_INPUT" || ! -f "$IPA_INPUT" ]]; then
  echo "找不到可用于安装的未签名 IPA。" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
DEVICES_JSON="$WORK_DIR/devices.json"
SIGNED_IPA="$WORK_DIR/Velune-signed.ipa"
SIGNED_APP="$WORK_DIR/Velune.app"

echo "==> 探测已配对实体 iPhone"
xcrun devicectl list devices --json-output "$DEVICES_JSON" >/dev/null
TARGET_INFO="$(python3 - "$DEVICES_JSON" "$DEVICE_SELECTOR" <<'PY'
import json
import sys

data = json.load(open(sys.argv[1]))
selector = sys.argv[2].strip()
devices = data.get("result", {}).get("devices", [])
candidates = []
for dev in devices:
    hw = dev.get("hardwareProperties", {})
    conn = dev.get("connectionProperties", {})
    props = dev.get("deviceProperties", {})
    if hw.get("reality") != "physical":
        continue
    if hw.get("platform") not in ("iOS", None) and "iPhone" not in str(hw.get("marketingName", "")):
        continue
    if conn.get("pairingState") != "paired":
        continue
    udid = str(hw.get("udid") or dev.get("identifier") or "")
    name = str(props.get("name") or "iPhone")
    if udid:
        candidates.append((udid, name))

if not candidates:
    print("未找到已配对的实体 iPhone，请先用数据线连接一次并信任此 Mac。", file=sys.stderr)
    raise SystemExit(1)

if selector:
    matched = [item for item in candidates if item[0].lower() == selector.lower() or item[1] == selector]
    if len(matched) != 1:
        print(f"未唯一匹配到设备「{selector}」，当前已配对设备：", file=sys.stderr)
        for udid, name in candidates:
            print(f"  - {name}: {udid}", file=sys.stderr)
        raise SystemExit(1)
    chosen = matched[0]
elif len(candidates) == 1:
    chosen = candidates[0]
else:
    print("发现多台已配对实体 iPhone，请使用 --device <UDID或名称> 显式指定：", file=sys.stderr)
    for udid, name in candidates:
        print(f"  - {name}: {udid}", file=sys.stderr)
    raise SystemExit(1)

print(f"{chosen[0]}\t{chosen[1]}")
PY
)"

TARGET_UDID="${TARGET_INFO%%$'\t'*}"
TARGET_NAME="${TARGET_INFO#*$'\t'}"
echo "    目标设备: ${TARGET_NAME} (${TARGET_UDID})"
echo "    输入 IPA: ${IPA_INPUT}"

"$ROOT/scripts/resign-ios-ipa.sh" \
  --ipa "$IPA_INPUT" \
  --profile-type development \
  --identity "$SIGN_IDENTITY" \
  --output "$SIGNED_IPA" \
  --keep-app-dir "$SIGNED_APP"

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "==> [dry-run] 已完成目标设备探测、Development 重签名与严格验签，跳过无线写入安装。"
  exit 0
fi

echo "==> 无线覆盖安装到 ${TARGET_NAME}"
xcrun devicectl device install app --device "$TARGET_UDID" "$SIGNED_APP"

if [[ "$LAUNCH_AFTER" -eq 1 ]]; then
  echo "==> 启动 dev.velune"
  xcrun devicectl device process launch --device "$TARGET_UDID" dev.velune || true
fi

echo "==> 安装完成"

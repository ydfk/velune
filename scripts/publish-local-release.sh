#!/usr/bin/env bash
set -euo pipefail

# Velune 本地一键构建并发布至 GitHub Release 脚本（macOS / iOS 双端）
# 复用既有 scripts/release-ios-unsigned.sh 与 scripts/release-macos.sh，
# 不改动本机 Keychain 搜索列表，不执行 sudo xcode-select。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

usage() {
  cat <<'EOF'
用法:
  ./scripts/publish-local-release.sh ios <ios-vX.Y.Z> [选项]
  ./scripts/publish-local-release.sh macos <macos-vX.Y.Z> [选项]

通用选项:
  --build-number N         显式指定构建号（默认按该标签的提交数自动递增）
  --repo OWNER/REPO        目标 GitHub 仓库（默认 ydfk/velune）
  --skip-core              跳过重新编译 Go 内核静态库（复用已有 artifacts/core）
  --skip-geo               跳过拉取 GeoBaseline 内置数据库
  --allow-head-mismatch    允许当前工作区 HEAD 与目标标签指向不一致
  --dry-run                仅执行本地打包与产物校验，不上传 GitHub Release
  -h, --help               显示此帮助信息

macOS 专用选项:
  --skip-notarize          透传给 scripts/release-macos.sh，跳过 Apple 公证
  --skip-appcast           透传给 scripts/release-macos.sh，跳过生成与更新 appcast.xml

可选本机配置文件:
  ~/.config/velune/release.env  若存在，自动为未设置的环境变量提供默认值（不入库）
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" || "$#" -lt 2 ]]; then
  usage
  [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && exit 0
  exit 2
fi

PLATFORM="$1"
TAG="$2"
shift 2

BUILD_NUMBER=""
REPO="${VELUNE_GITHUB_REPO:-ydfk/velune}"
SKIP_CORE=0
SKIP_GEO=0
ALLOW_HEAD_MISMATCH=0
DRY_RUN=0
SKIP_NOTARIZE=0
SKIP_APPCAST=0

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --build-number)
      [[ "$#" -ge 2 ]] || { echo "--build-number 需要参数" >&2; exit 2; }
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --repo)
      [[ "$#" -ge 2 ]] || { echo "--repo 需要参数" >&2; exit 2; }
      REPO="$2"
      shift 2
      ;;
    --skip-core) SKIP_CORE=1; shift ;;
    --skip-geo) SKIP_GEO=1; shift ;;
    --allow-head-mismatch) ALLOW_HEAD_MISMATCH=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    --skip-appcast) SKIP_APPCAST=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

case "$PLATFORM" in
  ios)
    if [[ ! "$TAG" =~ ^ios-v[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$ ]]; then
      echo "iOS 标签必须符合格式 ios-vX.Y.Z（可带预发布后缀），实际: $TAG" >&2
      exit 1
    fi
    VERSION="${TAG#ios-v}"
    ;;
  macos)
    if [[ ! "$TAG" =~ ^macos-v[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$ ]]; then
      echo "macOS 标签必须符合格式 macos-vX.Y.Z（可带预发布后缀），实际: $TAG" >&2
      exit 1
    fi
    VERSION="${TAG#macos-v}"
    ;;
  *)
    echo "不支持的平台: $PLATFORM（可选 ios 或 macos）" >&2
    exit 2
    ;;
esac

PRERELEASE=0
if [[ "$VERSION" == *-* ]]; then
  PRERELEASE=1
fi

# 可选加载本机私有配置（仅填充当前尚未在环境里设置的变量，不覆盖显式传入值）
LOCAL_ENV_FILE="${VELUNE_RELEASE_ENV_FILE:-$HOME/.config/velune/release.env}"
if [[ -f "$LOCAL_ENV_FILE" ]]; then
  echo "==> 加载本机发版配置: $LOCAL_ENV_FILE"
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line#"${raw_line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == export\ * ]] && line="${line#export }"
    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      # 去除成对首尾引号
      if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      if [[ -z "${!key:-}" ]]; then
        export "$key=$val"
      fi
    fi
  done < "$LOCAL_ENV_FILE"
fi

# 校验本地标签与提交状态
if ! git -C "$ROOT" rev-parse --verify --quiet "refs/tags/$TAG" >/dev/null; then
  echo "本地不存在标签 $TAG，请先创建并推送标签（例如 git tag -a $TAG -m \"Release ...\" && git push origin $TAG）。" >&2
  exit 1
fi

TAG_COMMIT="$(git -C "$ROOT" rev-list -n 1 "$TAG")"
HEAD_COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
if [[ "$TAG_COMMIT" != "$HEAD_COMMIT" && "$ALLOW_HEAD_MISMATCH" -eq 0 ]]; then
  echo "当前 HEAD (${HEAD_COMMIT:0:7}) 与标签 $TAG (${TAG_COMMIT:0:7}) 不一致。" >&2
  echo "请先切换到该标签提交，或确认无误后附加 --allow-head-mismatch。" >&2
  exit 1
fi

if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="$(git -C "$ROOT" rev-list --count "$TAG")"
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+$ || "$BUILD_NUMBER" -lt 1 ]]; then
  echo "构建号必须为正整数，实际: $BUILD_NUMBER" >&2
  exit 1
fi

if [[ "$DRY_RUN" -eq 0 ]]; then
  command -v gh >/dev/null 2>&1 || { echo "未安装 gh CLI，请先安装并执行 gh auth login。" >&2; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "gh 尚未登录，请先执行 gh auth login。" >&2; exit 1; }
  if ! git -C "$ROOT" ls-remote --tags origin "refs/tags/$TAG" | grep -q "$TAG"; then
    echo "远端 origin 尚未包含标签 $TAG，请先执行 git push origin $TAG。" >&2
    exit 1
  fi
fi

echo "==> 开始本地发版: platform=$PLATFORM, tag=$TAG, version=$VERSION, build=$BUILD_NUMBER, repo=$REPO, dry_run=$DRY_RUN"

if [[ "$SKIP_CORE" -eq 0 ]]; then
  echo "==> 重新编译 ${PLATFORM} Go 内核静态库"
  "$ROOT/scripts/build-core-probe.sh" "$PLATFORM"
fi

if [[ "$SKIP_GEO" -eq 0 ]]; then
  echo "==> 拉取默认 GeoBaseline 资源"
  python3 "$ROOT/scripts/fetch-geo-baseline.py" || echo "警告: GeoBaseline 下载失败，将在保留现有资源状态下继续打包。"
fi

LOCAL_XCCONFIG="$ROOT/Config/Local.xcconfig"
XCCONFIG_BACKUP=""
XCCONFIG_CREATED=0

cleanup_local_xcconfig() {
  if [[ -n "$XCCONFIG_BACKUP" && -f "$XCCONFIG_BACKUP" ]]; then
    mv -f "$XCCONFIG_BACKUP" "$LOCAL_XCCONFIG"
  elif [[ "$XCCONFIG_CREATED" -eq 1 ]]; then
    rm -f "$LOCAL_XCCONFIG"
  fi
}
trap cleanup_local_xcconfig EXIT

if [[ "$PLATFORM" == "ios" ]]; then
  RELEASE_VERSION="$VERSION" \
  RELEASE_BUILD_NUMBER="$BUILD_NUMBER" \
    "$ROOT/scripts/release-ios-unsigned.sh"

  IPA_FILE="$ROOT/.build/release-ios/output/Velune-${VERSION}-iOS-arm64-unsigned.ipa"
  SHA_FILE="${IPA_FILE}.sha256"
  if [[ ! -s "$IPA_FILE" || ! -s "$SHA_FILE" ]]; then
    echo "iOS 打包产物缺失: $IPA_FILE / $SHA_FILE" >&2
    exit 1
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "==> --dry-run 模式：跳过上传 GitHub Release"
    ls -lh "$IPA_FILE" "$SHA_FILE"
    exit 0
  fi

  RELEASE_NOTES="$(cat <<EOF
此版本提供**未签名** iOS 安装包（\`Velune-${VERSION}-iOS-arm64-unsigned.ipa\`），内含主应用、\`Velune-iOS-Tunnel.appex\` 与 \`Velune-iOS-Widget.appex\`。

安装前需使用你自己的 Apple Developer 证书与描述文件重签名，详情请参考仓库文档 \`docs/IOS_IPA_SIGNING.md\`（支持纯 Xcode 工具链 \`./scripts/resign-ios-ipa.sh\` 重签，无需第三方工具）。
EOF
)"

  echo "==> 发布 iOS Release: $TAG"
  if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    gh release upload "$TAG" "$IPA_FILE" "$SHA_FILE" --clobber --repo "$REPO"
  else
    release_args=(
      "$TAG" "$IPA_FILE" "$SHA_FILE"
      --repo "$REPO"
      --title "Velune iOS v${VERSION}"
      --notes "$RELEASE_NOTES"
    )
    [[ "$PRERELEASE" -eq 1 ]] && release_args+=(--prerelease)
    gh release create "${release_args[@]}"
  fi
  echo "==> iOS Release 已发布: https://github.com/${REPO}/releases/tag/${TAG}"
  exit 0
fi

# macOS 本地发布流程
if [[ -z "${MACOS_SIGNING_IDENTITY:-}" ]]; then
  detected_identity="$(
    security find-identity -v -p codesigning 2>/dev/null |
      sed -nE 's/.*"(Developer ID Application:[^"]+)".*/\1/p' |
      head -n 1 || true
  )"
  if [[ -n "$detected_identity" ]]; then
    export MACOS_SIGNING_IDENTITY="$detected_identity"
    echo "==> 自动探测本机签名身份: $MACOS_SIGNING_IDENTITY"
  fi
fi

if [[ -z "${APPLE_TEAM_ID:-}" && -n "${MACOS_SIGNING_IDENTITY:-}" ]]; then
  detected_team="$(sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p' <<< "$MACOS_SIGNING_IDENTITY" || true)"
  if [[ -n "$detected_team" ]]; then
    export APPLE_TEAM_ID="$detected_team"
  fi
fi

# 安全注入 SPARKLE_PUBLIC_ED_KEY（不破坏本机已有 Config/Local.xcconfig）
if [[ -n "${SPARKLE_PUBLIC_ED_KEY:-}" ]]; then
  if [[ -f "$LOCAL_XCCONFIG" ]]; then
    XCCONFIG_BACKUP="$(mktemp "${TMPDIR:-/tmp}/velune-local-xcconfig.XXXXXX")"
    cp -p "$LOCAL_XCCONFIG" "$XCCONFIG_BACKUP"
    # 移除旧行并追加本次公钥，退出时自动恢复原文件
    grep -vE '^[[:space:]]*SPARKLE_PUBLIC_ED_KEY[[:space:]]*=' "$XCCONFIG_BACKUP" > "$LOCAL_XCCONFIG" || true
    printf '\nSPARKLE_PUBLIC_ED_KEY = %s\n' "$SPARKLE_PUBLIC_ED_KEY" >> "$LOCAL_XCCONFIG"
  else
    XCCONFIG_CREATED=1
    {
      echo "// 由 publish-local-release.sh 临时生成，退出后自动清理。"
      echo "SPARKLE_PUBLIC_ED_KEY = $SPARKLE_PUBLIC_ED_KEY"
    } > "$LOCAL_XCCONFIG"
  fi
fi

MACOS_ARGS=()
[[ "$SKIP_NOTARIZE" -eq 1 ]] && MACOS_ARGS+=(--skip-notarize)
[[ "$SKIP_APPCAST" -eq 1 ]] && MACOS_ARGS+=(--skip-appcast)

RELEASE_VERSION="$VERSION" \
RELEASE_BUILD_NUMBER="$BUILD_NUMBER" \
DOWNLOAD_URL_PREFIX="https://github.com/${REPO}/releases/download/${TAG}/" \
  "$ROOT/scripts/release-macos.sh" "${MACOS_ARGS[@]}"

DMG_FILE="$ROOT/.build/release-macos/update/Velune-${VERSION}-macOS-arm64.dmg"
APPCAST_FILE="$ROOT/.build/release-macos/update/appcast.xml"

if [[ ! -s "$DMG_FILE" ]]; then
  echo "macOS DMG 产物缺失: $DMG_FILE" >&2
  exit 1
fi
UPLOAD_FILES=("$DMG_FILE")
if [[ "$SKIP_APPCAST" -eq 0 ]]; then
  if [[ ! -s "$APPCAST_FILE" ]]; then
    echo "Sparkle appcast.xml 缺失或为空: $APPCAST_FILE" >&2
    exit 1
  fi
  UPLOAD_FILES+=("$APPCAST_FILE")
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "==> --dry-run 模式：跳过上传 GitHub Release"
  ls -lh "${UPLOAD_FILES[@]}"
  exit 0
fi

echo "==> 发布 macOS Release: $TAG"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
  gh release upload "$TAG" "${UPLOAD_FILES[@]}" --clobber --repo "$REPO"
else
  release_args=(
    "$TAG" "${UPLOAD_FILES[@]}"
    --repo "$REPO"
    --title "Velune macOS v${VERSION}"
    --generate-notes
  )
  [[ "$PRERELEASE" -eq 1 ]] && release_args+=(--prerelease)
  gh release create "${release_args[@]}"
fi

if [[ "$PRERELEASE" -eq 0 && "$SKIP_APPCAST" -eq 0 ]]; then
  echo "==> 更新滚动更新源 Release: macos-appcast"
  if gh release view macos-appcast --repo "$REPO" >/dev/null 2>&1; then
    gh release upload macos-appcast "$APPCAST_FILE" --clobber --repo "$REPO"
  else
    gh release create macos-appcast "$APPCAST_FILE" \
      --repo "$REPO" \
      --target "$TAG_COMMIT" \
      --title "Velune macOS Appcast" \
      --notes "Sparkle 2 自动更新索引滚动发布渠道（请勿手动删除）。" \
      --latest=false
  fi
fi

echo "==> macOS Release 已发布: https://github.com/${REPO}/releases/tag/${TAG}"

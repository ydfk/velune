#!/usr/bin/env bash
set -euo pipefail

# Velune 本地一键构建并发布至 GitHub Release 脚本（支持 macOS / iOS / all 双端）
# 复用既有 scripts/release-ios-unsigned.sh 与 scripts/release-macos.sh，
# 不改动本机 Keychain 搜索列表，不执行 sudo xcode-select。

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

usage() {
  cat <<'EOF'
用法（越短越好）:
  make release                   本地一键打包并发布双端（自动取最新 tag）
  make release-bump              双端自动在最新 tag 上 +1 并提交推送标签后发布
  make release-mac               仅发布 macOS（自动取最新 macos-v* tag）
  make release-mac-bump          macOS 自动在最新 tag 上 +1 并发布
  make release-ios               仅发布 iOS（自动取最新 ios-v* tag）
  make release-ios-bump          iOS 自动在最新 tag 上 +1 并发布
  make release V=0.1.2           指定版本号发布双端
  make release BUMP=minor        按 minor 递增版本号发布双端（支持 patch/minor/major）

直接调用脚本:
  ./scripts/publish-local-release.sh [all|macos|ios] [版本号或完整tag] [选项]

示例:
  ./scripts/publish-local-release.sh                   # 自动取最新双端 tag 发布
  ./scripts/publish-local-release.sh macos --bump      # 自动递增 macOS patch tag 并发布
  ./scripts/publish-local-release.sh ios --bump minor  # 自动递增 iOS minor tag 并发布
  ./scripts/publish-local-release.sh all 0.1.2         # 发布 macos-v0.1.2 与 ios-v0.1.2

常用选项:
  --bump [level]      在最新本地/远端 tag 上自动递增（level: patch|minor|major，默认 patch）
  --allow-dirty       允许在工作区存在未提交变更时使用 --bump 打标签
  --build-number N    显式指定构建号（默认取 HEAD 提交数并与远端 appcast.xml 比较确保单调递增）
  --rebuild-core      强制重新编译 Go 内核库（默认源码未变时自动复用）
  --skip-geo          跳过拉取 GeoBaseline 内置数据库
  --skip-notarize     macOS：跳过 Apple 公证
  --skip-appcast      macOS：跳过生成与更新 appcast.xml
  --ios-ota           iOS：打包发布后顺带生成 Ad Hoc OTA 包与 manifest.plist
  --ios-install       iOS：打包发布后顺带无线覆盖安装到已配对实体 iPhone
  --dry-run           仅本地打包校验（--bump 时仅模拟递增，不创建/推送真实 tag）
  --repo OWNER/REPO   目标 GitHub 仓库（默认 ydfk/velune）
  -h, --help          显示此帮助信息

可选本机配置文件（不入库）:
  ~/.config/velune/release.env
EOF
}

PLATFORM="all"
RAW_TAG=""
BUILD_NUMBER=""
BUMP_LEVEL=""
ALLOW_DIRTY=0
REPO="${VELUNE_GITHUB_REPO:-ydfk/velune}"
REBUILD_CORE=0
SKIP_GEO=0
DRY_RUN=0
SKIP_NOTARIZE=0
SKIP_APPCAST=0
IOS_OTA=0
IOS_INSTALL=0

POSITIONAL=()
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --build-number)
      [[ "$#" -ge 2 ]] || { echo "--build-number 需要参数" >&2; exit 2; }
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --bump)
      if [[ "$#" -ge 2 && "$2" =~ ^(patch|minor|major)$ ]]; then
        BUMP_LEVEL="$2"
        shift 2
      else
        BUMP_LEVEL="patch"
        shift
      fi
      ;;
    --bump=*)
      BUMP_LEVEL="${1#--bump=}"
      if [[ ! "$BUMP_LEVEL" =~ ^(patch|minor|major)$ ]]; then
        echo "不支持的递增级别: ${BUMP_LEVEL}（可选 patch、minor、major）" >&2
        exit 2
      fi
      shift
      ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    --repo)
      [[ "$#" -ge 2 ]] || { echo "--repo 需要参数" >&2; exit 2; }
      REPO="$2"
      shift 2
      ;;
    --rebuild-core) REBUILD_CORE=1; shift ;;
    --skip-core) REBUILD_CORE=0; shift ;;
    --skip-geo) SKIP_GEO=1; shift ;;
    --allow-head-mismatch) shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    --skip-appcast) SKIP_APPCAST=1; shift ;;
    --ios-ota) IOS_OTA=1; shift ;;
    --ios-install) IOS_INSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)
      echo "未知参数: $1" >&2
      exit 2
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [[ "${#POSITIONAL[@]}" -ge 1 ]]; then
  PLATFORM="${POSITIONAL[0]}"
fi
if [[ "${#POSITIONAL[@]}" -ge 2 ]]; then
  RAW_TAG="${POSITIONAL[1]}"
fi
if [[ "${#POSITIONAL[@]}" -gt 2 ]]; then
  echo "参数过多: ${POSITIONAL[*]}" >&2
  usage
  exit 2
fi

case "$PLATFORM" in
  all|both|mac|macos|ios)
    [[ "$PLATFORM" == "mac" ]] && PLATFORM="macos"
    [[ "$PLATFORM" == "both" ]] && PLATFORM="all"
    ;;
  *)
    echo "不支持的平台: ${PLATFORM}（可选 all、macos、ios）" >&2
    exit 2
    ;;
esac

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
      if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      if [[ -z "${!key:-}" ]]; then
        export "$key=$val"
      fi
    fi
  done < "$LOCAL_ENV_FILE"
fi

# 统一在脚本退出时安全还原 Config/Local.xcconfig
LOCAL_XCCONFIG="$ROOT/Config/Local.xcconfig"
XCCONFIG_BACKUP=""
XCCONFIG_CREATED=0

cleanup_local_xcconfig() {
  if [[ -n "$XCCONFIG_BACKUP" && -f "$XCCONFIG_BACKUP" ]]; then
    mv -f "$XCCONFIG_BACKUP" "$LOCAL_XCCONFIG"
    XCCONFIG_BACKUP=""
  elif [[ "$XCCONFIG_CREATED" -eq 1 ]]; then
    rm -f "$LOCAL_XCCONFIG"
    XCCONFIG_CREATED=0
  fi
}
trap cleanup_local_xcconfig EXIT

resolve_latest_semver_for_platform() {
  local plat="$1"
  local prefix="${plat}-v"
  local local_tags remote_tags=""
  local_tags="$(git -C "$ROOT" tag -l "${prefix}*" || true)"
  if [[ "$DRY_RUN" -eq 0 ]] || git -C "$ROOT" remote get-url origin >/dev/null 2>&1; then
    remote_tags="$(git -C "$ROOT" ls-remote --tags origin "refs/tags/${prefix}*" 2>/dev/null | sed -nE 's#.*refs/tags/([^^{}]+).*#\1#p' || true)"
  fi
  python3 - "$prefix" "$local_tags" "$remote_tags" <<'PY'
import re
import sys

prefix = sys.argv[1]
raw_lines = (sys.argv[2] + "\n" + sys.argv[3]).splitlines()
pattern = re.compile(r"^" + re.escape(prefix) + r"([0-9]+)\.([0-9]+)\.([0-9]+)$")
best = None
for line in raw_lines:
    tag = line.strip()
    m = pattern.match(tag)
    if not m:
        continue
    ver = (int(m.group(1)), int(m.group(2)), int(m.group(3)))
    if best is None or ver > best:
        best = ver
if best is None:
    print("")
else:
    print(f"{best[0]}.{best[1]}.{best[2]}")
PY
}

compute_bumped_version() {
  local current="$1"
  local level="$2"
  python3 - "$current" "$level" <<'PY'
import sys

current = sys.argv[1].strip()
level = sys.argv[2].strip()
if not current:
    print("0.1.0")
    sys.exit(0)
major, minor, patch = [int(x) for x in current.split(".")]
if level == "major":
    major += 1
    minor = 0
    patch = 0
elif level == "minor":
    minor += 1
    patch = 0
else:
    patch += 1
print(f"{major}.{minor}.{patch}")
PY
}

resolve_remote_appcast_build_number() {
  if ! command -v gh >/dev/null 2>&1; then
    return 0
  fi
  if ! gh auth status >/dev/null 2>&1; then
    return 0
  fi
  local xml
  xml="$(gh release download macos-appcast -p appcast.xml -O - --repo "$REPO" 2>/dev/null || true)"
  [[ -n "$xml" ]] || return 0
  python3 -c 'import re,sys
vals = [int(m) for m in re.findall(r"<sparkle:version>\s*([0-9]+)\s*</sparkle:version>", sys.stdin.read())]
print(max(vals) if vals else "")' <<< "$xml"
}

resolve_tag_for_platform() {
  local plat="$1"
  local input="$2"
  local prefix="${plat}-v"
  if [[ -n "$input" ]]; then
    if [[ "$input" == "${prefix}"* ]]; then
      echo "$input"
      return 0
    fi
    local stripped="${input#v}"
    echo "${prefix}${stripped}"
    return 0
  fi
  local latest
  latest="$(git -C "$ROOT" tag -l "${prefix}*" --sort=-v:refname | head -n 1 || true)"
  if [[ -z "$latest" ]]; then
    echo "本地未找到任何 ${prefix}* 标签，请先打标签（如 git tag -a ${prefix}0.1.0 -m \"Release\"）或使用 --bump。" >&2
    exit 1
  fi
  echo "$latest"
}

core_lib_needs_rebuild() {
  local plat="$1"
  if [[ "$REBUILD_CORE" -eq 1 ]]; then
    return 0
  fi
  local lib_name="libVeluneProbe.a"
  [[ "$plat" == "macos" ]] && lib_name="libVeluneCore.dylib"
  local lib="$ROOT/artifacts/core/${plat}/${lib_name}"
  local manifest="$ROOT/artifacts/core/${plat}/build-manifest.json"
  if [[ ! -s "$lib" || ! -s "$manifest" ]]; then
    return 0
  fi
  if python3 - "$ROOT" "$manifest" <<'PY'
import hashlib
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
manifest = json.loads(Path(sys.argv[2]).read_text())
recorded = manifest.get("bridgeSources", {})

def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

current = {
    str(p.relative_to(root)): sha256(p)
    for p in sorted((root / "CoreBridge").rglob("*.go"))
    if not p.name.endswith("_test.go")
}
for name in ("go.mod", "go.sum"):
    current["CoreBridge/" + name] = sha256(root / "CoreBridge" / name)

sys.exit(0 if current == recorded else 1)
PY
  then
    # 哈希一致，无需重编
    return 1
  fi
  return 0
}

GEO_FETCHED=0
ensure_geo_baseline() {
  if [[ "$SKIP_GEO" -eq 1 || "$GEO_FETCHED" -eq 1 ]]; then
    return 0
  fi
  echo "==> 拉取默认 GeoBaseline 资源"
  python3 "$ROOT/scripts/fetch-geo-baseline.py" || echo "警告: GeoBaseline 下载失败，将保留现有资源继续打包。"
  GEO_FETCHED=1
}

ensure_gh_ready() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  command -v gh >/dev/null 2>&1 || { echo "未安装 gh CLI，请先安装并执行 gh auth login。" >&2; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "gh 尚未登录，请先执行 gh auth login。" >&2; exit 1; }
}

publish_one_platform() {
  local plat="$1"
  local tag=""
  local bumped_created=0

  if [[ -n "$BUMP_LEVEL" && -z "$RAW_TAG" ]]; then
    local latest_ver next_ver
    latest_ver="$(resolve_latest_semver_for_platform "$plat")"
    next_ver="$(compute_bumped_version "$latest_ver" "$BUMP_LEVEL")"
    tag="${plat}-v${next_ver}"
    if [[ "$DRY_RUN" -eq 1 ]]; then
      if [[ -n "$latest_ver" ]]; then
        echo "==> [dry-run] 模拟自动递增标签（${BUMP_LEVEL}）: ${plat}-v${latest_ver} -> ${tag}（不创建或推送真实 tag）"
      else
        echo "==> [dry-run] 未发现历史标签，模拟创建初始标签: ${tag}（不创建或推送真实 tag）"
      fi
    else
      if [[ "$ALLOW_DIRTY" -eq 0 && -n "$(git -C "$ROOT" status --porcelain)" ]]; then
        echo "工作区存在未提交变更，请先提交后再使用 --bump 发版（或显式传入 --allow-dirty）。" >&2
        exit 1
      fi
      if git -C "$ROOT" rev-parse --verify --quiet "refs/tags/${tag}" >/dev/null; then
        echo "本地已存在标签 ${tag}，无法重复创建。" >&2
        exit 1
      fi
      if git -C "$ROOT" ls-remote --tags origin "refs/tags/${tag}" | grep -q "$tag"; then
        echo "远端 origin 已存在标签 ${tag}，请先拉取标签或指定更高版本。" >&2
        exit 1
      fi
      echo "==> 自动递增标签（${BUMP_LEVEL}）: ${latest_ver:+${plat}-v${latest_ver} -> }${tag}"
      git -C "$ROOT" tag -a "$tag" -m "Release ${tag}" HEAD
      local current_branch
      current_branch="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
      if [[ "$current_branch" != "HEAD" ]]; then
        git -C "$ROOT" push origin "$current_branch"
      fi
      git -C "$ROOT" push origin "$tag"
      bumped_created=1
    fi
  else
    tag="$(resolve_tag_for_platform "$plat" "$RAW_TAG")"
  fi

  if [[ "$plat" == "ios" ]]; then
    if [[ ! "$tag" =~ ^ios-v[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$ ]]; then
      echo "iOS 标签格式无效: ${tag}（应为 ios-vX.Y.Z）" >&2
      exit 1
    fi
  else
    if [[ ! "$tag" =~ ^macos-v[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.-]+)?$ ]]; then
      echo "macOS 标签格式无效: ${tag}（应为 macos-vX.Y.Z）" >&2
      exit 1
    fi
  fi

  local version="${tag#${plat}-v}"
  local prerelease=0
  [[ "$version" == *-* ]] && prerelease=1

  local tag_commit head_commit
  head_commit="$(git -C "$ROOT" rev-parse HEAD)"
  if [[ -n "$BUMP_LEVEL" && -z "$RAW_TAG" && "$DRY_RUN" -eq 1 ]]; then
    tag_commit="$head_commit"
  else
    if ! git -C "$ROOT" rev-parse --verify --quiet "refs/tags/${tag}" >/dev/null; then
      echo "本地不存在标签 ${tag}，请先创建并推送标签（git tag -a ${tag} -m \"Release\" && git push origin ${tag}），或使用 --bump 自动递增。" >&2
      exit 1
    fi
    tag_commit="$(git -C "$ROOT" rev-list -n 1 "$tag")"
    if [[ "$tag_commit" != "$head_commit" ]]; then
      echo "提示: 当前 HEAD (${head_commit:0:7}) 与标签 ${tag} (${tag_commit:0:7}) 不同，将按当前工作区打包并发布到 ${tag}。"
    fi
  fi

  local build_num="$BUILD_NUMBER"
  if [[ -z "$build_num" ]]; then
    # 始终使用当前 HEAD 的提交总数，避免重发旧标签时构建号回退或停滞
    build_num="$(git -C "$ROOT" rev-list --count HEAD)"
    if [[ "$plat" == "macos" && "$SKIP_APPCAST" -eq 0 ]]; then
      local remote_build
      remote_build="$(resolve_remote_appcast_build_number || true)"
      if [[ -n "$remote_build" && "$remote_build" =~ ^[0-9]+$ ]]; then
        if [[ "$build_num" -le "$remote_build" ]]; then
          build_num=$((remote_build + 1))
          echo "==> 远端 macos-appcast 当前构建号为 ${remote_build}，自动将本次构建号递增为 ${build_num} 以触发 Sparkle 自动更新"
        else
          echo "==> 远端 macos-appcast 当前构建号为 ${remote_build}，本次使用 HEAD 提交数构建号 ${build_num}"
        fi
      fi
    fi
  fi
  if [[ ! "$build_num" =~ ^[0-9]+$ || "$build_num" -lt 1 ]]; then
    echo "构建号必须为正整数，实际: ${build_num}" >&2
    exit 1
  fi

  if [[ "$DRY_RUN" -eq 0 && "$bumped_created" -eq 0 ]]; then
    if ! git -C "$ROOT" ls-remote --tags origin "refs/tags/${tag}" | grep -q "$tag"; then
      echo "远端 origin 尚未包含标签 ${tag}，请先执行 git push origin ${tag}。" >&2
      exit 1
    fi
  fi

  echo ""
  echo "============================================================"
  echo "==> 本地发版: platform=$plat | tag=$tag | version=$version ($build_num) | dry_run=$DRY_RUN"
  echo "============================================================"

  local core_kind="静态库"
  [[ "$plat" == "macos" ]] && core_kind="动态库"
  if core_lib_needs_rebuild "$plat"; then
    echo "==> 编译 ${plat} Go 内核${core_kind}"
    "$ROOT/scripts/build-core-probe.sh" "$plat"
  else
    echo "==> 复用最新 ${plat} Go 内核${core_kind}（CoreBridge 源码未变更）"
  fi

  ensure_geo_baseline

  if [[ "$plat" == "ios" ]]; then
    RELEASE_VERSION="$version" \
    RELEASE_BUILD_NUMBER="$build_num" \
      "$ROOT/scripts/release-ios-unsigned.sh"

    local ipa_file="$ROOT/.build/release-ios/output/Velune-${version}-iOS-arm64-unsigned.ipa"
    local sha_file="${ipa_file}.sha256"
    if [[ ! -s "$ipa_file" || ! -s "$sha_file" ]]; then
      echo "iOS 打包产物缺失: $ipa_file / $sha_file" >&2
      exit 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
      echo "==> --dry-run 模式：跳过上传 iOS Release"
      ls -lh "$ipa_file" "$sha_file"
    else
      local notes
      notes="$(cat <<EOF
此版本提供**未签名** iOS 安装包（\`Velune-${version}-iOS-arm64-unsigned.ipa\`），内含主应用、\`Velune-iOS-Tunnel.appex\` 与 \`Velune-iOS-Widget.appex\`。

安装前需使用你自己的 Apple Developer 证书与描述文件重签名，详情请参考仓库文档 \`docs/IOS_IPA_SIGNING.md\`（支持纯 Xcode 工具链 \`./scripts/resign-ios-ipa.sh\` 重签，无需第三方工具）。
EOF
)"

      echo "==> 发布 iOS Release: $tag"
      if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
        gh release upload "$tag" "$ipa_file" "$sha_file" --clobber --repo "$REPO"
      else
        local release_args=(
          "$tag" "$ipa_file" "$sha_file"
          --repo "$REPO"
          --title "Velune iOS v${version}"
          --notes "$notes"
        )
        [[ "$prerelease" -eq 1 ]] && release_args+=(--prerelease)
        gh release create "${release_args[@]}"
      fi
      echo "==> iOS Release 已发布: https://github.com/${REPO}/releases/tag/${tag}"
    fi

    if [[ "$IOS_OTA" -eq 1 ]]; then
      local ota_args=(--version "$version" --build-number "$build_num" --ipa "$ipa_file")
      [[ "$DRY_RUN" -eq 1 ]] && ota_args+=(--dry-run)
      echo "==> 联动执行 iOS Ad Hoc OTA 打包（方案一）"
      "$ROOT/scripts/release-ios-ota.sh" "${ota_args[@]}"
    fi
    if [[ "$IOS_INSTALL" -eq 1 ]]; then
      local install_args=(--ipa "$ipa_file")
      [[ "$DRY_RUN" -eq 1 ]] && install_args+=(--dry-run)
      echo "==> 联动执行 iOS 无线覆盖安装（方案三）"
      "$ROOT/scripts/install-ios-device.sh" "${install_args[@]}"
    fi
    return 0
  fi

  # macOS 本地发布流程
  # 自动从 GitHub Actions Variables 补齐非敏感配置（Team ID / Notary ID / Sparkle 公钥），无需手工抄写
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    local var_name var_val
    for var_name in APPLE_TEAM_ID APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID SPARKLE_PUBLIC_ED_KEY; do
      if [[ -z "${!var_name:-}" ]]; then
        var_val="$(gh variable get "$var_name" --repo "$REPO" 2>/dev/null | tr -d '\r\n' || true)"
        if [[ -n "$var_val" ]]; then
          export "$var_name=$var_val"
        fi
      fi
    done
  fi

  if [[ -z "${MACOS_SIGNING_IDENTITY:-}" ]]; then
    local detected_identity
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
    local detected_team
    detected_team="$(sed -nE 's/.*\(([A-Z0-9]{10})\)$/\1/p' <<< "$MACOS_SIGNING_IDENTITY" || true)"
    if [[ -n "$detected_team" ]]; then
      export APPLE_TEAM_ID="$detected_team"
    fi
  fi

  # 离线兜底：若 SPARKLE_PUBLIC_ED_KEY 仍未设置，尝试直接从本机钥匙串读取公钥
  if [[ -z "${SPARKLE_PUBLIC_ED_KEY:-}" ]]; then
    local gen_keys
    gen_keys="$(find "${VELUNE_SPM_DIR:-$ROOT/.build/spm-packages}" -type f -name generate_keys -perm -111 2>/dev/null | head -n 1 || true)"
    if [[ -n "$gen_keys" ]]; then
      local detected_pub
      detected_pub="$("$gen_keys" --account "${SPARKLE_KEYCHAIN_ACCOUNT:-dev.velune}" -p 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ -n "$detected_pub" ]]; then
        export SPARKLE_PUBLIC_ED_KEY="$detected_pub"
      fi
    fi
  fi

  if [[ -n "${SPARKLE_PUBLIC_ED_KEY:-}" ]]; then
    cleanup_local_xcconfig
    if [[ -f "$LOCAL_XCCONFIG" ]]; then
      XCCONFIG_BACKUP="$(mktemp "${TMPDIR:-/tmp}/velune-local-xcconfig.XXXXXX")"
      cp -p "$LOCAL_XCCONFIG" "$XCCONFIG_BACKUP"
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

  local macos_args=()
  [[ "$SKIP_NOTARIZE" -eq 1 ]] && macos_args+=(--skip-notarize)
  [[ "$SKIP_APPCAST" -eq 1 ]] && macos_args+=(--skip-appcast)

  RELEASE_VERSION="$version" \
  RELEASE_BUILD_NUMBER="$build_num" \
  DOWNLOAD_URL_PREFIX="https://github.com/${REPO}/releases/download/${tag}/" \
    "$ROOT/scripts/release-macos.sh" ${macos_args[@]+"${macos_args[@]}"}

  cleanup_local_xcconfig

  local dmg_file="$ROOT/.build/release-macos/update/Velune-${version}-macOS-arm64.dmg"
  local appcast_file="$ROOT/.build/release-macos/update/appcast.xml"

  if [[ ! -s "$dmg_file" ]]; then
    echo "macOS DMG 产物缺失: $dmg_file" >&2
    exit 1
  fi
  local upload_files=("$dmg_file")
  if [[ "$SKIP_APPCAST" -eq 0 ]]; then
    if [[ ! -s "$appcast_file" ]]; then
      echo "Sparkle appcast.xml 缺失或为空: $appcast_file" >&2
      exit 1
    fi
    upload_files+=("$appcast_file")
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "==> --dry-run 模式：跳过上传 macOS Release"
    ls -lh "${upload_files[@]}"
    return 0
  fi

  echo "==> 发布 macOS Release: $tag"
  if gh release view "$tag" --repo "$REPO" >/dev/null 2>&1; then
    gh release upload "$tag" "${upload_files[@]}" --clobber --repo "$REPO"
  else
    local release_args=(
      "$tag" "${upload_files[@]}"
      --repo "$REPO"
      --title "Velune macOS v${version}"
      --generate-notes
    )
    [[ "$prerelease" -eq 1 ]] && release_args+=(--prerelease)
    gh release create "${release_args[@]}"
  fi

  if [[ "$prerelease" -eq 0 && "$SKIP_APPCAST" -eq 0 ]]; then
    echo "==> 更新滚动更新源 Release: macos-appcast"
    if gh release view macos-appcast --repo "$REPO" >/dev/null 2>&1; then
      gh release upload macos-appcast "$appcast_file" --clobber --repo "$REPO"
    else
      gh release create macos-appcast "$appcast_file" \
        --repo "$REPO" \
        --target "$tag_commit" \
        --title "Velune macOS Appcast" \
        --notes "Sparkle 2 自动更新索引滚动发布渠道（请勿手动删除）。" \
        --latest=false
    fi
  fi

  echo "==> macOS Release 已发布: https://github.com/${REPO}/releases/tag/${tag}"
}

ensure_gh_ready

if [[ "$PLATFORM" == "all" ]]; then
  publish_one_platform macos
  publish_one_platform ios
else
  publish_one_platform "$PLATFORM"
fi

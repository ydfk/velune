#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
TARGET="${1:-macos}"
case "$TARGET" in
  macos) SDK=macosx; GO_TARGET=darwin; MINIMUM=-mmacosx-version-min=26.0; CLANG_TARGET=arm64-apple-macos26.0; GO_TAGS="no_easytier,with_gvisor" ;;
  ios) SDK=iphoneos; GO_TARGET=ios; MINIMUM=-miphoneos-version-min=26.0; CLANG_TARGET=arm64-apple-ios26.0; GO_TAGS="no_easytier,with_low_memory,with_gvisor" ;;
  ios-simulator) SDK=iphonesimulator; GO_TARGET=ios; MINIMUM=-mios-simulator-version-min=26.0; CLANG_TARGET=arm64-apple-ios26.0-simulator; GO_TAGS="no_easytier,with_low_memory,with_gvisor" ;;
  *) echo "Usage: $0 [macos|ios|ios-simulator]" >&2; exit 2 ;;
esac
SDKROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"
export CGO_ENABLED=1 GOOS="$GO_TARGET" GOARCH=arm64
export CC="$(xcrun --sdk "$SDK" --find clang)"
export CGO_CFLAGS="-isysroot $SDKROOT -target $CLANG_TARGET $MINIMUM"
export CGO_LDFLAGS="$CGO_CFLAGS"
mkdir -p "$ROOT/artifacts/core/$TARGET"
cd "$ROOT/CoreBridge"
"$ROOT/scripts/core-go.sh" build -trimpath -tags "$GO_TAGS" -buildmode=c-archive -o "$ROOT/artifacts/core/$TARGET/libVeluneProbe.a" ./cmd/appleprobe
shasum -a 256 "$ROOT/artifacts/core/$TARGET/libVeluneProbe.a"

python3 "$ROOT/scripts/write-build-manifest.py" "$TARGET" "$SDK" "$GO_TAGS"

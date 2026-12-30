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
mkdir -p "$ROOT/artifacts/core/$TARGET"
cd "$ROOT/CoreBridge"
if [ "$TARGET" = "macos" ]; then
  export CGO_LDFLAGS="$CGO_CFLAGS -lresolv -framework Security -framework CoreFoundation -Wl,-install_name,@rpath/libVeluneCore.dylib"
  OUT_LIB="$ROOT/artifacts/core/$TARGET/libVeluneCore.dylib"
  "$ROOT/scripts/core-go.sh" build -trimpath -tags "$GO_TAGS" -buildmode=c-shared -o "$OUT_LIB" ./cmd/appleprobe
  install_name_tool -id @rpath/libVeluneCore.dylib "$OUT_LIB"
  # Apple Silicon 上修改 install name 后需重签 ad-hoc，确保 Debug 与本地探针可直接加载
  codesign --force --sign - "$OUT_LIB"
  rm -f "$ROOT/artifacts/core/macos/libVeluneProbe.a" "$ROOT/artifacts/core/macos/libVeluneProbe.h"
else
  export CGO_LDFLAGS="$CGO_CFLAGS"
  OUT_LIB="$ROOT/artifacts/core/$TARGET/libVeluneProbe.a"
  "$ROOT/scripts/core-go.sh" build -trimpath -tags "$GO_TAGS" -buildmode=c-archive -o "$OUT_LIB" ./cmd/appleprobe
fi
shasum -a 256 "$OUT_LIB"

python3 "$ROOT/scripts/write-build-manifest.py" "$TARGET" "$SDK" "$GO_TAGS"

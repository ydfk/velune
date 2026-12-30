#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ -z "$(printenv DEVELOPER_DIR || true)" ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "$ROOT"
python3 scripts/test-swift.py
python3 scripts/verify-backup-vector.py
scripts/core-go.sh test -race -tags no_easytier,with_gvisor ./...
scripts/core-go.sh vet -tags no_easytier,with_gvisor ./...
scripts/core-go.sh vet -tags no_easytier,with_low_memory,with_gvisor ./...
python3 scripts/generate-prototype-project.py
for TARGET in macos ios-simulator ios; do
  scripts/build-core-probe.sh "$TARGET"
done
for SCHEME in Velune-iOS-Probe Velune-iOS-Tunnel Velune-iOS; do
  xcodebuild -quiet -project VelunePrototype.xcodeproj -scheme "$SCHEME" -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/verification-ios CODE_SIGNING_ALLOWED=NO build
done
for SCHEME in Velune-Mac-Probe Velune-Mac; do
  xcodebuild -quiet -project VelunePrototype.xcodeproj -scheme "$SCHEME" -configuration Debug -derivedDataPath .build/verification-mac CODE_SIGNING_ALLOWED=NO build
done
python3 scripts/verify-app-bundle.py ios .build/verification-ios/Build/Products/Debug-iphonesimulator/Velune.app
python3 scripts/verify-app-bundle.py macos .build/verification-mac/Build/Products/Debug/Velune.app
xcrun swiftc -target arm64-apple-macos26.0 -import-objc-header Prototypes/Apple/Bridge.h Sources/VeluneSync/EncryptedProfile.swift Sources/VeluneSync/RevisionDecision.swift Sources/VeluneConfiguration/RuntimeSnapshot.swift Sources/VeluneConfiguration/SnapshotResources.swift Sources/VeluneConfiguration/RuntimeResourceStager.swift Apple/Shared/PacketRuntime.swift Prototypes/Apple/RuntimeProbe.swift Sources/VeluneTunnel/CoreControls.swift Sources/VeluneTunnel/CoreConnections.swift Sources/VeluneTunnel/CoreLogs.swift Sources/VeluneTunnel/CoreRules.swift Sources/VeluneTunnel/TunnelMessages.swift Sources/VeluneTunnel/DeviceRoutingStore.swift Sources/VeluneTunnel/DeviceRoutingRuntime.swift Sources/VeluneTunnel/RoutingPreselection.swift Sources/VeluneTunnel/RoutingFileLock.swift Sources/VeluneTunnel/RoutingStartupRestorer.swift Prototypes/CLI/main.swift artifacts/core/macos/libVeluneCore.dylib -Xlinker -rpath -Xlinker "$ROOT/artifacts/core/macos" -Xlinker -lresolv -framework Security -framework CoreFoundation -o artifacts/mac-probe
artifacts/mac-probe

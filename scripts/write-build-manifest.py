#!/usr/bin/env python3
"""记录内核构建的上游、补丁、桥接源和工具链，不收集凭据。"""
from pathlib import Path
import hashlib
import json
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    value = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            value.update(block)
    return value.hexdigest()


def main():
    target, sdk = sys.argv[1:3]
    raw_tags = sys.argv[3] if len(sys.argv) > 3 else ("no_easytier,with_gvisor" if target == "macos" else "no_easytier,with_low_memory,with_gvisor")
    tags = [item.strip() for item in raw_tags.split(",") if item.strip()]
    directory = ROOT/"artifacts/core"/target
    library = directory/("libVeluneCore.dylib" if target == "macos" else "libVeluneProbe.a")
    sources = {
        str(path.relative_to(ROOT)): digest(path)
        for path in sorted((ROOT/"CoreBridge").rglob("*.go"))
        if not path.name.endswith("_test.go")
    }
    for filename in ["go.mod", "go.sum"]:
        sources["CoreBridge/"+filename] = digest(ROOT/"CoreBridge"/filename)
    patches = sorted((ROOT/"patches/mihomo").glob("*.patch"))
    manifest = {
        "schemaVersion": 1, "target": target, "architecture": "arm64",
        "minimumOS": "26.0", "tags": tags,
        "upstream": {
            "module": "github.com/metacubex/mihomo", "version": "v1.19.34",
            "commit": "0455d0d28c4526937380505153e65a843d8612e8",
        },
        "patches": {str(patch.relative_to(ROOT)): digest(patch) for patch in patches},
        "bridgeSources": sources,
        "sourceManifestSHA256": digest(ROOT/".build/core-source/source-manifest.json"),
        "go": subprocess.check_output(["go", "version"], text=True).strip(),
        "xcode": subprocess.check_output(["xcodebuild", "-version"], text=True).strip(),
        "sdk": subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-version"], text=True).strip(),
        "artifact": {"filename": library.name, "sha256": digest(library)},
    }
    destination = directory/"build-manifest.json"
    destination.write_text(json.dumps(manifest, ensure_ascii=False, indent=2)+"\n")


if __name__ == "__main__":
    main()

#!/usr/bin/env bash
set -euo pipefail
# 旧命令无法明确区分构建和发布，避免将历史调用意外转换为上传。
echo '请改用 ./scripts/release <ios|macos> <test|private|public> [--plan|--build-only]' >&2
exit 2

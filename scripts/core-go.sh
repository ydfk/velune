#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "$#" -lt 1 ]; then echo "Usage: core-go.sh test|build|vet [arguments]" >&2; exit 2; fi
MODFILE="$(python3 "$ROOT/scripts/prepare-core-source.py")"
COMMAND="$1"
shift
case "$COMMAND" in
  test|build|vet) ;;
  *) echo "Usage: core-go.sh test|build|vet [arguments]" >&2; exit 2 ;;
esac
cd "$ROOT/CoreBridge"
exec go "$COMMAND" -modfile="$MODFILE" "$@"

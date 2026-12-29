#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Bootstrap only: all installation behavior lives in the Swift CLI.
make -C "$ROOT" build
exec "$ROOT/bin/herd" install "$@"

#!/usr/bin/env bash
set -euo pipefail
# Compatibility entry point for existing links; run make build first.
ROOT="$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)"
exec "$ROOT/bin/herd" run healthcheck "$@"

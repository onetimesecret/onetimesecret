#!/usr/bin/env bash
# Compatibility entry point; new callers use `bin/lint shell` (ADR-042).
# Contributor notes written before tools/lint/ existed name this path.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/lint" shell "$@"

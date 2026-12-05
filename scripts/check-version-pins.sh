#!/usr/bin/env bash
# Compatibility entry point; new callers use `bin/lint version-pins` (ADR-042).
# build-and-publish-oci-images.yml on main checks out the branch named in its
# source_branch input and runs this path in that checkout, so a branch that
# has tools/lint/ still needs it until main calls bin/lint.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/lint" version-pins "$@"

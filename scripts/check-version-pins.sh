#!/usr/bin/env bash
# Compatibility entry point; new callers use `bin/lint version-pins` (ADR-042).
# build-and-publish-oci-images.yml checks out the branch named in its
# source_branch input and runs this path in that checkout. Release branches cut
# before tools/lint/ have only the script, so the workflow keeps calling this
# path for as long as such a branch can still be built.
set -euo pipefail
exec "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/lint" version-pins "$@"

#!/usr/bin/env bash
#
# tools/ci/bash32-gate.sh — bin/ci bash32-gate: parse the install scripts
# under bash 3.2, the bash-32-gate job of .github/workflows/installer.yml.
#
# macOS ships bash 3.2. bin/setup is the entry point a contributor runs
# there, and the install harness scripts are written for the same floor, so
# each of them must at least parse under it: `bash -n` in the official
# bash:3.2 image, with the checkout mounted. A script that uses syntax newer
# than 3.2 fails the command. The image and the list of scripts are the
# workflow's; tools/ci/tests/bash32-gate-test.sh fails when either differs.
#
# It needs a Docker daemon and changes nothing, so it runs outside a GitLab
# job too.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

IMAGE=bash:3.2
SCRIPTS=(
  bin/setup
  bin/install
  bin/doctor
  tools/setup/setup.sh
  tools/setup/lib.sh
  tools/setup/new-worktree.sh
  bin/testsuite-installer
  tools/testsuite-installer/testsuite-installer.sh
  tools/testsuite-installer/run.sh
  tools/testsuite-installer/proof-of-life.sh
  tools/testsuite-installer/secret-rotation.sh
  tools/testsuite-installer/baremetal-boot.sh
  tools/testsuite-installer/check-docs-commands.sh
)

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci bash32-gate"
cd "$CI_REPO_ROOT"

# shellcheck disable=SC2016 # expanded by the sh inside the container
docker run --rm -i -v "${PWD}:/src" -w /src "$IMAGE" sh -c '
  set -e
  for f in "$@"; do
    echo "bash -n $f"
    bash -n "$f"
  done
  echo "all scripts parse under bash 3.2"
' sh "${SCRIPTS[@]}"

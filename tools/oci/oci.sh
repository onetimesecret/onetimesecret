#!/usr/bin/env bash
#
# tools/oci/oci.sh — command dispatch for bin/oci (ADR-042).
#
# Usage:
#   bin/oci stage                  build the image and push it to the project registry for this pipeline (GitLab CI)
#   bin/oci pull                   pull the image the build job pushed ($OCI_IMAGE_REF, name@sha256:...)
#   bin/oci smoke [<image>]        container validation: boot the image next to Valkey and request /
#   bin/oci e2e <lane> [<image>]   container e2e: boot the image for a lane (simple, full, i18n) and run its Playwright suite
#   bin/oci lite [<lite image> [<lane>...]]
#                                  test the lite image in every auth mode, with jobs off and on, on both datastores
#
# <image> defaults to $OCI_IMAGE_REF. bin/oci lite builds the lite image from
# $OCI_IMAGE_REF when it is given none. See tools/oci/README.md.
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The header's Usage block: from its first line to the first empty comment
# line, so a command added there is in the output without a line count here.
usage() { awk '/^# Usage:$/ { on = 1 } on && /^#$/ { exit } on { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; }

command="${1:-}"
[[ $# -gt 0 ]] && shift

case "$command" in
  stage) exec "${BASH:-bash}" "${HERE}/stage.sh" "$@" ;;
  pull) exec "${BASH:-bash}" "${HERE}/pull.sh" "$@" ;;
  smoke) exec "${BASH:-bash}" "${HERE}/smoke.sh" "$@" ;;
  e2e) exec "${BASH:-bash}" "${HERE}/e2e.sh" "$@" ;;
  lite) exec "${BASH:-bash}" "${HERE}/lite.sh" "$@" ;;
  -h | --help | help) usage ;;
  "")
    usage >&2
    exit 64
    ;;
  *)
    echo "bin/oci: unknown command: ${command}" >&2
    usage >&2
    exit 64
    ;;
esac

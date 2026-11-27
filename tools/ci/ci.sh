#!/usr/bin/env bash
#
# tools/ci/ci.sh — command dispatch for bin/ci (ADR-042).
#
# Usage:
#   bin/ci toolchain                install the tools a lane job needs (GitLab CI only)
#   bin/ci docker up                start a Docker daemon in the job unless one answers
#   bin/ci services up <name>...    start test services from compose.test.yml
#   bin/ci prepare [<step>...]      checkout modes, etc/, bundle and pnpm installs (GitLab CI only)
#   bin/ci lane <lane> [<overlay>]  run tests/lanes/run <lane> with the CI log profile
#   bin/ci rubocop                  RuboCop over the tree, results in tmp/rubocop_results.json
#   bin/ci compose-smoke <stack>    a Docker quick start: simple, full, pinned or docker-run (GitLab CI only)
#   bin/ci fresh-clone              the documented contributor path, from bin/setup to a clean tree (GitLab CI only)
#   bin/ci bash32-gate              parse the install scripts under bash 3.2
#   bin/ci devcontainer             build the devcontainer and run its test lane (GitLab CI only)
#
# See tools/ci/README.md.
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The header's Usage block: its first line and the comment lines that follow
# it, up to the first one with no text. A command added there is in the
# output without a line count here.
usage() {
  awk '
    /^# Usage:$/ { on = 1; print "Usage:"; next }
    on && /^# +[^ ]/ { sub(/^# /, ""); print; next }
    on { exit }
  ' "${BASH_SOURCE[0]}"
}

command="${1:-}"
[[ $# -gt 0 ]] && shift

case "$command" in
  toolchain) exec "${BASH:-bash}" "${HERE}/toolchain.sh" "$@" ;;
  docker) exec "${BASH:-bash}" "${HERE}/docker.sh" "$@" ;;
  services) exec "${BASH:-bash}" "${HERE}/services.sh" "$@" ;;
  prepare) exec "${BASH:-bash}" "${HERE}/prepare.sh" "$@" ;;
  lane) exec "${BASH:-bash}" "${HERE}/lane.sh" "$@" ;;
  rubocop) exec "${BASH:-bash}" "${HERE}/rubocop.sh" "$@" ;;
  compose-smoke) exec "${BASH:-bash}" "${HERE}/compose-smoke.sh" "$@" ;;
  fresh-clone) exec "${BASH:-bash}" "${HERE}/fresh-clone.sh" "$@" ;;
  bash32-gate) exec "${BASH:-bash}" "${HERE}/bash32-gate.sh" "$@" ;;
  devcontainer) exec "${BASH:-bash}" "${HERE}/devcontainer.sh" "$@" ;;
  -h | --help | help) usage ;;
  "")
    usage >&2
    exit 64
    ;;
  *)
    echo "bin/ci: unknown command: ${command}" >&2
    usage >&2
    exit 64
    ;;
esac

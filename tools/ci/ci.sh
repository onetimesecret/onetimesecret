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
#   bin/ci secrets <env file>       random test secrets, appended to the file as NAME=value
#   bin/ci wait-http <url> [...]    request a URL until it answers (options: tools/ci/wait-http.sh)
#   bin/ci flaky-gate [<report>]    fail when a Playwright test passed only on a retry
#   bin/ci e2e <profile>            boot the application and run a browser suite against it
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
  secrets) exec "${BASH:-bash}" "${HERE}/secrets.sh" "$@" ;;
  wait-http) exec "${BASH:-bash}" "${HERE}/wait-http.sh" "$@" ;;
  flaky-gate) exec "${BASH:-bash}" "${HERE}/flaky-gate.sh" "$@" ;;
  e2e) exec "${BASH:-bash}" "${HERE}/e2e.sh" "$@" ;;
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

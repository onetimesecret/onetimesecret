#!/usr/bin/env bash
#
# tools/ci/ci.sh — command dispatch for bin/ci (ADR-042).
#
# Usage:
#   bin/ci toolchain                install the tools a lane job needs (GitLab CI only)
#   bin/ci docker up                start a Docker daemon in the job unless one answers
#   bin/ci services up <name>...    start test services from compose.test.yml
#   bin/ci valkey-image <line>      print the image of a line of docker/valkey-versions.conf
#   bin/ci prepare [<step>...]      checkout modes, etc/, bundle and pnpm installs (GitLab CI only)
#   bin/ci lane <lane> [<overlay>]  run tests/lanes/run <lane> with the CI log profile
#   bin/ci rubocop                  RuboCop over the tree, results in tmp/rubocop_results.json
#   bin/ci hygiene                  pre-commit hygiene hooks over a merge request's change
#   bin/ci i18n-audit               the locale variable audit; reports, never fails
#   bin/ci config-validate          bin/ots config validate, with the checkout's bundle
#   bin/ci register-gate derive <json|md,json> [--lint]
#                                   resolve the locale registers from translation-rules
#   bin/ci register-gate scan       lint locale content against the resolved registers
#   bin/ci api-docs-diff            OpenAPI documents of a merge request against its base
#   bin/ci concurrent-boot          five boots at once against one auth database (GitLab CI only)
#   bin/ci ruby-preview <version> rubocop | lane <lane> [<overlay>]
#                                   RuboCop or a lane under another Ruby; exit 90 is advisory (GitLab CI only)
#   bin/ci secrets <env file>       random test secrets, appended to the file as NAME=value
#   bin/ci wait-http <url> [...]    request a URL until it answers (options: tools/ci/wait-http.sh)
#   bin/ci flaky-gate [<report>]    fail when a Playwright test passed only on a retry
#   bin/ci e2e <profile>            boot the application and run a browser suite against it
#   bin/ci compose-smoke <stack>    a Docker quick start: simple, full, pinned or docker-run (GitLab CI only)
#   bin/ci fresh-clone              the documented contributor path, from bin/setup to a clean tree (GitLab CI only)
#   bin/ci bash32-gate              parse the install scripts under bash 3.2
#   bin/ci devcontainer             build the devcontainer and run its test lane (GitLab CI only)
#   bin/ci gitlab-release [--tag <tag>] [--notes <file>] [--run]
#                                   print the GitLab release of a v* tag from its message and changelog
#                                   section; --run creates it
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
  valkey-image) exec "${BASH:-bash}" "${HERE}/valkey-image.sh" "$@" ;;
  prepare) exec "${BASH:-bash}" "${HERE}/prepare.sh" "$@" ;;
  lane) exec "${BASH:-bash}" "${HERE}/lane.sh" "$@" ;;
  rubocop) exec "${BASH:-bash}" "${HERE}/rubocop.sh" "$@" ;;
  hygiene) exec "${BASH:-bash}" "${HERE}/hygiene.sh" "$@" ;;
  i18n-audit) exec "${BASH:-bash}" "${HERE}/i18n-audit.sh" "$@" ;;
  config-validate) exec "${BASH:-bash}" "${HERE}/config-validate.sh" "$@" ;;
  register-gate) exec "${BASH:-bash}" "${HERE}/register-gate.sh" "$@" ;;
  api-docs-diff) exec "${BASH:-bash}" "${HERE}/api-docs-diff.sh" "$@" ;;
  concurrent-boot) exec "${BASH:-bash}" "${HERE}/concurrent-boot.sh" "$@" ;;
  ruby-preview) exec "${BASH:-bash}" "${HERE}/ruby-preview.sh" "$@" ;;
  secrets) exec "${BASH:-bash}" "${HERE}/secrets.sh" "$@" ;;
  wait-http) exec "${BASH:-bash}" "${HERE}/wait-http.sh" "$@" ;;
  flaky-gate) exec "${BASH:-bash}" "${HERE}/flaky-gate.sh" "$@" ;;
  e2e) exec "${BASH:-bash}" "${HERE}/e2e.sh" "$@" ;;
  compose-smoke) exec "${BASH:-bash}" "${HERE}/compose-smoke.sh" "$@" ;;
  fresh-clone) exec "${BASH:-bash}" "${HERE}/fresh-clone.sh" "$@" ;;
  bash32-gate) exec "${BASH:-bash}" "${HERE}/bash32-gate.sh" "$@" ;;
  devcontainer) exec "${BASH:-bash}" "${HERE}/devcontainer.sh" "$@" ;;
  gitlab-release) exec python3 "${HERE}/gitlab-release.py" "$@" ;;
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

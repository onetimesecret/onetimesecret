#!/usr/bin/env bash
#
# tools/lint/lint.sh — command dispatch for bin/lint (ADR-042).
#
# Usage:
#   bin/lint shell [--update | --list]    shellcheck and actionlint, failing only on findings above .github/lint-baseline/
#   bin/lint install-shell-tools <dir>    install the pinned shellcheck and actionlint into <dir> (Linux x86_64)
#   bin/lint version-pins                 image tags and toolchain pins match .ruby-version and .node-version
#   bin/lint ci-secrets                   every secret a GitHub workflow reads is named in that workflow's header
#   bin/lint adr [<path>...]              every ADR-NNN#slug reference resolves (needs Ruby)
#
# The .env.reference check is `bin/envref coverage`: tools/envref owns that
# file (ADR-042). See tools/lint/README.md.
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
  shell) exec "${BASH:-bash}" "${HERE}/shell.sh" "$@" ;;
  install-shell-tools) exec "${BASH:-bash}" "${HERE}/install-shell-tools.sh" "$@" ;;
  version-pins) exec "${BASH:-bash}" "${HERE}/version-pins.sh" "$@" ;;
  ci-secrets) exec "${BASH:-bash}" "${HERE}/ci-secrets.sh" "$@" ;;
  adr)
    # The check uses only Ruby's standard library, so there is no bundle to
    # lock: any Ruby the repository supports runs it the same way.
    if ! command -v ruby > /dev/null 2>&1; then
      echo "bin/lint adr needs Ruby, which is not on PATH. Install the Ruby in .ruby-version, or any Ruby 3." >&2
      exit 69
    fi
    exec ruby "${HERE}/adr.rb" "$@"
    ;;
  -h | --help | help) usage ;;
  "")
    usage >&2
    exit 64
    ;;
  *)
    echo "bin/lint: unknown command: ${command}" >&2
    usage >&2
    exit 64
    ;;
esac

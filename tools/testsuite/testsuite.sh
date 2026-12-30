#!/usr/bin/env bash
# Public command dispatch for bin/testsuite.
set -euo pipefail

TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$TOOL_DIR/../.." && pwd)"

usage() {
  cat <<'USAGE'
Usage: bin/testsuite <command> [arguments]

Commands:
  run [filter]                 Offline shell suites (default); filter by filename
  logship [pytest arguments]   Log shipper tests in its locked package environment
  logtide [pytest arguments]   Compatibility alias for logship
  caddy [unittest arguments]  Real-Caddy checks: client address, log redaction (requires Caddy)
  datacheck [minitest arguments]
                              Datacheck tests, scrubbed environment (requires redis-server)
  verify-sentry-build [--quick]
                              Build/source-map checks; --quick uses existing output
  --help                      Show this help

The run command needs Bash 4+, Python 3 and jq, but no services or uv.
Python commands need uv and Python 3.11+; uv installs locked dependencies.
The Caddy checks need the example's plugins (docker/variants/caddy.dockerfile).
The datacheck tests need Ruby, Bundler and redis-server (or valkey-server).
The Sentry build check needs jq and the repository's Node/pnpm dependencies.
USAGE
}

command="${1:-run}"
if [ "$#" -gt 0 ]; then shift; fi
case "$command" in
  run)
    exec "${BASH:-bash}" "$TOOL_DIR/run.sh" "$@"
    ;;
  logship | logtide | caddy)
    command -v uv > /dev/null 2>&1 || {
      printf 'bin/testsuite %s needs uv: https://docs.astral.sh/uv/getting-started/installation/\n' "$command" >&2
      exit 69
    }
    if [ "$command" != caddy ]; then
      exec uv run --locked --project "$TOOL_DIR/../logship" --extra test python -m pytest "$TOOL_DIR/../logship/tests" "$@"
    fi
    exec uv run --locked --directory "$TOOL_DIR" python -m unittest discover --pattern 'test_caddy_*.py' "$@"
    ;;
  datacheck)
    exec "${BASH:-bash}" "$ROOT/tools/datacheck/test/run.sh" "$@"
    ;;
  verify-sentry-build)
    cd "$ROOT"
    exec "${BASH:-bash}" "$TOOL_DIR/verify-sentry-build.sh" "$@"
    ;;
  -h | --help | help)
    usage
    ;;
  *)
    printf 'Unknown testsuite command: %s\n' "$command" >&2
    usage >&2
    exit 64
    ;;
esac

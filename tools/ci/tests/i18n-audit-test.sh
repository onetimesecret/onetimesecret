#!/usr/bin/env bash
#
# tools/ci/tests/i18n-audit-test.sh
#
# bin/ci i18n-audit against a stand-in `uv` on PATH: the real bin/locale
# starts it, so the command is checked through the shim CI runs.
#
# WHAT THIS PROTECTS
#
# The variable audit is the one step of the i18n-validate job that reports
# and does not fail: `validate variables` exits with its discrepancy count,
# which is above zero whenever a locale lags its English source. If the
# command passed that status on, a merge request that changes a TypeScript
# path would fail on findings it did not introduce. The audit must still
# run, with the arguments of the GitHub step, and its count must reach the
# log.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORKFLOW="${REPO_ROOT}/.github/workflows/ci.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# bin/locale ends in `exec uv run ... ots-locale "$@"`. The stand-in records
# the arguments that reach the CLI, under the name the caller used.
cat > "${STUBS}/uv" << 'STUB'
#!/usr/bin/env bash
while [ "$#" -gt 0 ] && [ "$1" != ots-locale ]; do shift; done
[ "$#" -gt 0 ] && shift
printf 'bin/locale %s\n' "$*" >> "$STUB_CALLS"
printf 'audit output\n'
exit "${STUB_CLI_STATUS:-0}"
STUB
chmod +x "${STUBS}"/*

# run <env assignments...> -- <bin/ci arguments...>. Sets OUT, RC and CALLED.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

protects "i18n-audit runs the audit of GitHub's i18n-validate job"
audit="bin/locale validate variables --summary"
run -- i18n-audit
assert_eq "the audit command, and nothing else" "$audit" "$CALLED"
assert_contains "the audit's output is in the log" "audit output" "$OUT"
assert_contains "ci.yml's i18n-validate job runs the same audit" "          ${audit} | tee" "$(cat "$WORKFLOW")"
run -- i18n-audit --strict
assert_eq "an argument exits 64" 64 "$RC"
assert_eq "the audit does not run with an argument" "" "$CALLED"

protects "i18n-audit reports the discrepancy count and never fails the job"
run -- i18n-audit
assert_eq "no discrepancy: exit 0" 0 "$RC"
assert_not_contains "no discrepancy: no count line" "variable discrepancies" "$OUT"
run STUB_CLI_STATUS=7 -- i18n-audit
assert_eq "7 discrepancies: exit 0" 0 "$RC"
assert_contains "7 discrepancies: the count is reported" "7 variable discrepancies across locales" "$OUT"
run STUB_CLI_STATUS=100 -- i18n-audit
assert_eq "the handler's cap of 100: exit 0" 0 "$RC"
assert_contains "the cap is reported as the count" "100 variable discrepancies across locales" "$OUT"

finish

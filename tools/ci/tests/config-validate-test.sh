#!/usr/bin/env bash
#
# tools/ci/tests/config-validate-test.sh
#
# bin/ci config-validate against a stand-in for bin/ots (BIN_CI_OTS).
#
# WHAT THIS PROTECTS
#
# The config-validate job fails when etc/defaults/config.defaults.yaml does
# not match the schema generated from the Zod sources. bin/ots decides that
# and the command must pass its status on. bin/ots loads the bundle, and in
# the official Ruby image GEM_HOME and BUNDLE_APP_CONFIG point Bundler away
# from vendor/bundle, where `bin/ci prepare bundle` installs: with either
# variable left set, bin/ots stops on a missing gem before it validates
# anything.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
COMMAND="${REPO_ROOT}/tools/ci/config-validate.sh"
WORKFLOW="${REPO_ROOT}/.github/workflows/validate-config.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

cat > "${STUBS}/ots" << 'STUB'
#!/usr/bin/env bash
printf 'ots %s\n' "$*" >> "$STUB_CALLS"
printf 'GEM_HOME=%s BUNDLE_APP_CONFIG=%s\n' "${GEM_HOME-unset}" "${BUNDLE_APP_CONFIG-unset}" >> "$STUB_CALLS"
exit "${STUB_OTS_STATUS:-0}"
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
  OUT="$(env -u GITLAB_CI BIN_CI_OTS="${STUBS}/ots" STUB_CALLS="$CALLS" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

protects "config-validate is the workflow's bin/ots config validate, with the checkout's bundle"
run GEM_HOME=/usr/local/bundle BUNDLE_APP_CONFIG=/usr/local/bundle -- config-validate
assert_eq "a valid config exits 0" 0 "$RC"
assert_contains "bin/ots gets the workflow's arguments" "ots config validate" "$CALLED"
assert_contains "bin/ots sees neither of the Ruby image's Bundler variables" \
  "GEM_HOME=unset BUNDLE_APP_CONFIG=unset" "$CALLED"
assert_contains "validate-config.yml runs the same command" \
  "        run: bin/ots config validate" "$(cat "$WORKFLOW")"
# shellcheck disable=SC2016 # the script's own text
assert_contains "without the suite's stand-in the command runs bin/ots" \
  'exec "${BIN_CI_OTS:-bin/ots}" config validate' "$(cat "$COMMAND")"

protects "config-validate's exit status is bin/ots's"
run STUB_OTS_STATUS=1 -- config-validate
assert_eq "schema errors fail the command" 1 "$RC"
run -- config-validate etc/config.yaml
assert_eq "an argument exits 64" 64 "$RC"
assert_contains "the usage is printed" "usage: bin/ci config-validate" "$OUT"
assert_eq "bin/ots does not run with an argument" "" "$CALLED"

finish

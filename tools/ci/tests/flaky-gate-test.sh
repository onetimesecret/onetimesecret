#!/usr/bin/env bash
#
# tools/ci/tests/flaky-gate-test.sh
#
# `bin/ci flaky-gate` against Playwright JSON reports written here, read with
# the real jq.
#
# WHAT THIS PROTECTS
#
# The browser suites run with two retries. A test that fails and then passes
# leaves Playwright's exit status at 0, so without this gate a flaky test is
# a green job. The gate is the only step that reads the report, and each way
# it can read nothing has to fail: no report (the reporters did not finish),
# a report that is not JSON (a run killed while writing it), a count that is
# not a number. A gate that passed in those cases would pass exactly the
# runs that broke hardest.
#
# The two jq expressions are copies of the ones in the e2e workflows' "Fail
# on flaky tests" step. While those workflows exist, the last case here fails
# when a copy and its source differ.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
GATE="${REPO_ROOT}/tools/ci/flaky-gate.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

printf '%s\n' "$ASSERT_SUITE"

# run <bin/ci flaky-gate arguments...>, from $WORK: sets OUT and RC.
run() {
  OUT="$(cd "$WORK" && env -u GITLAB_CI bash "$BIN_CI" flaky-gate "$@" 2>&1)"
  RC=$?
}

# A report in Playwright's shape: suites nest, a spec has `tests`, a test
# has the status the gate reads.
report() { # <file> <stats.flaky as JSON> <status of the second spec>
  cat > "$1" << JSON
{
  "config": { "rootDir": "/builds/onetimesecret/e2e" },
  "suites": [
    {
      "title": "auth/session-consistency.spec.ts",
      "file": "auth/session-consistency.spec.ts",
      "specs": [],
      "suites": [
        {
          "title": "session ended elsewhere",
          "file": "auth/session-consistency.spec.ts",
          "specs": [
            {
              "title": "shows the signed-out notice",
              "file": "auth/session-consistency.spec.ts",
              "line": 41,
              "tests": [ { "projectName": "chromium", "status": "expected" } ]
            },
            {
              "title": "keeps the redirect target",
              "file": "auth/session-consistency.spec.ts",
              "line": 87,
              "tests": [ { "projectName": "chromium", "status": "$3" } ]
            }
          ]
        }
      ]
    }
  ],
  "stats": { "expected": 1, "unexpected": 0, "flaky": $2, "skipped": 0 }
}
JSON
}

protects "usage errors exit 64"
run one.json two.json
assert_eq "two reports exit 64" 64 "$RC"
run --strict
assert_eq "a flag exits 64" 64 "$RC"

protects "a run with no flaky test passes"
report "${WORK}/clean.json" 0 expected
run clean.json
assert_eq "stats.flaky 0 exits 0" 0 "$RC"
assert_contains "the pass names the report" "no test passed only on a retry (clean.json)" "$OUT"
printf '{ "suites": [], "stats": { "expected": 3 } }\n' > "${WORK}/no-count.json"
run no-count.json
assert_eq "a report without the count passes, as in the workflow step" 0 "$RC"

protects "a test that passed only on a retry fails the gate, and is listed"
report "${WORK}/flaky.json" 1 flaky
run flaky.json
assert_eq "stats.flaky 1 exits 1" 1 "$RC"
assert_contains "the count is reported" "1 test(s) passed only on a retry" "$OUT"
assert_contains "the flaky test is listed by file, line and title" \
  "  - auth/session-consistency.spec.ts:87 › keeps the redirect target" "$OUT"
assert_not_contains "a test that passed first time is not listed" "shows the signed-out notice" "$OUT"

protects "a failed Playwright run with a flaky test still fails here on the flaky test"
# The gate does not look at the other counts: it runs after a red run too.
report "${WORK}/red.json" 2 flaky
run red.json
assert_eq "stats.flaky 2 exits 1" 1 "$RC"

protects "a report that cannot answer the question fails the gate"
run missing.json
assert_eq "a missing report exits 1" 1 "$RC"
assert_contains "the missing report is named" "no Playwright JSON report at missing.json" "$OUT"
printf '{ "suites": [' > "${WORK}/cut.json"
run cut.json
assert_eq "a report cut short exits 1" 1 "$RC"
assert_contains "the unreadable report is named" "cannot read cut.json" "$OUT"
report "${WORK}/text.json" '"two"' expected
run text.json
assert_eq "a count that is not a number exits 1" 1 "$RC"
assert_contains "the bad count is shown" "is not a count: two" "$OUT"
: > "${WORK}/empty.json"
run empty.json
assert_eq "an empty report exits 1" 1 "$RC"

protects "with no argument the gate reads the report the json reporter writes"
mkdir -p "${WORK}/e2e/test-results"
report "${WORK}/e2e/test-results/results.json" 1 flaky
run
assert_eq "the default report is read" 1 "$RC"
assert_eq "the json reporter writes that file" 1 \
  "$(grep -cF "['json', { outputFile: 'test-results/results.json' }]" "${REPO_ROOT}/e2e/playwright.config.ts")"

protects "the jq expressions are the ones the e2e workflows run"
# Compared with runs of spaces and newlines squeezed to one space, so a
# re-indented copy still matches. The answer is yes or no: a failure prints
# the file's name, not the file.
squeeze() { tr -s ' \n' ' '; }
runs() { # <file> <text>
  case "$(squeeze < "$1")" in *"$(printf '%s' "$2" | squeeze)"*) echo yes ;; *) echo no ;; esac
}
count_command="jq -r '.stats.flaky // 0'"
list_filter='.. | objects | select(has("tests")) | select(any(.tests[]?; .status == "flaky")) | "  - \(.file):\(.line) › \(.title)"'
for file in "$GATE" "${REPO_ROOT}/.github/workflows/e2e-full-auth.yml" \
  "${REPO_ROOT}/.github/workflows/e2e-tenant-connect.yml"; do
  assert_eq "${file#"$REPO_ROOT"/} reads the count with ${count_command}" yes "$(runs "$file" "$count_command")"
  assert_eq "${file#"$REPO_ROOT"/} lists the flaky tests with the same filter" yes "$(runs "$file" "$list_filter")"
done

finish

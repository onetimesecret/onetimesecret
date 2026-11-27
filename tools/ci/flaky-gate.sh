#!/usr/bin/env bash
#
# tools/ci/flaky-gate.sh — bin/ci flaky-gate [<report>]: fail when a
# Playwright run had a test that passed only on a retry. The "Fail on flaky
# tests" step of the e2e workflows, with the same two jq expressions.
#
# <report> is Playwright's JSON report, e2e/test-results/results.json when
# not given. The json reporter in e2e/playwright.config.ts writes it when CI
# is set.
#
# With retries on, a test that fails and then passes leaves the run green.
# The report counts it under stats.flaky, and this gate turns that count into
# a failure: fix the test or quarantine it (e2e/QUARANTINE.md).
#
# It runs after every Playwright run, a failed one included, and fails when:
#
#   - the report is missing: the reporters did not run to the end, so nothing
#     can say whether a test was flaky;
#   - the report cannot be read, or its flaky count is not a number;
#   - the flaky count is above zero. The tests are listed.
#
# The workflow step treats a count that is not a number as zero; this command
# fails on it.
#
# It needs jq. It changes nothing, so it runs outside a GitLab job too.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -le 1 ] || ci_usage_error "usage: bin/ci flaky-gate [<report>]"
report="${1:-e2e/test-results/results.json}"
case "$report" in '' | -*) ci_usage_error "usage: bin/ci flaky-gate [<report>]" ;; esac

command -v jq > /dev/null 2>&1 || ci_die "flaky-gate reads the report with jq, which is not installed"

if [ ! -f "$report" ]; then
  printf 'bin/ci flaky-gate: no Playwright JSON report at %s\n' "$report" >&2
  printf 'The json reporter did not write it (see the reporter list in e2e/playwright.config.ts).\n' >&2
  exit 1
fi

flaky="$(jq -r '.stats.flaky // 0' "$report")" || ci_die "flaky-gate cannot read ${report}"
[[ "$flaky" =~ ^[0-9]+$ ]] || ci_die "flaky-gate: stats.flaky in ${report} is not a count: ${flaky}"

if [ "$flaky" -gt 0 ]; then
  {
    printf 'bin/ci flaky-gate: %s test(s) passed only on a retry.\n' "$flaky"
    printf 'A flaky test fails the job. Fix it, or quarantine it as e2e/QUARANTINE.md describes.\n'
    printf '\nFlaky tests:\n'
    jq -r '.. | objects | select(has("tests")) | select(any(.tests[]?; .status == "flaky"))
           | "  - \(.file):\(.line) › \(.title)"' "$report"
  } >&2
  exit 1
fi

printf 'bin/ci flaky-gate: no test passed only on a retry (%s)\n' "$report"

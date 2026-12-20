#!/usr/bin/env bash
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

# Leave more than a pipe buffer of input after an early match.
printf -v padding '%*s' 1048576 ''
input=$'timeout: 15m\n'"${padding}"
status=0
(
  assert_matches 'matches the timeout on the first line' '^timeout: [0-9]+m$' "$input"
  finish
) > /dev/null || status=$?

protects 'a successful match passes under pipefail even when more input follows'
assert_eq 'accepts an early match in a long input' 0 "$status"
finish

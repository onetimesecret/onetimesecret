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

protects 'a match found by a suite is never read as no match: no suite pipes into a grep that stops at its first match'
# Under pipefail, grep -q exits at its first match, and a writer that has
# not finished by then gets SIGPIPE on its next write: the pipeline is then
# non-zero, and the `|| continue` or `&&` after it takes the match for a
# miss. No long text is needed. Bash's printf writes a line at a time, so a
# match before the last line of any text can lose that race. A grep that
# reads to the end (> /dev/null) or reads a here-string has no writer to
# stop. Comments are not code, so they are left out, and so is this file,
# which has the sample lines below. A line that hands in_file a command to
# look for in a workflow has that command as text and runs no pipe.
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
quiet_grep_after_pipe='(^|[^|])\|[[:space:]]*grep([[:space:]]+-[A-Za-z-]+)*[[:space:]]+(-[A-Za-z]*q[A-Za-z]*|--quiet|--silent)([[:space:]]|$)'
piped=0
for suite in "${TEST_DIR}"/*-test.sh "${TEST_DIR}"/lib/*.sh "${REPO_ROOT}"/tools/*/tests/*-test.sh; do
  [ -f "$suite" ] || continue
  [ "$suite" != "${TEST_DIR}/$(basename "${BASH_SOURCE[0]}")" ] || continue
  piped=$((piped + 1))
  assert_eq "${suite#"${REPO_ROOT}/"} has no pipe into a grep that stops at its first match" "" \
    "$(grep -nE -- "$quiet_grep_after_pipe" "$suite" | grep -vE '^[0-9]+:[[:space:]]*(#|"\$\(in_file )' || true)"
done
assert_at_least "suites and libraries read" 45 "$piped" "files"

protects 'a match found by a script outside the suites is never read as no match either'
# The same race outside the suites. These directories each had such a line
# in a script that sets pipefail: a Caddy build that has the module was
# refused as one without it (tools/acme-pebble), an installer failure with
# the expected message and a refused reveal with the expected code failed
# their lanes (tools/testsuite-installer), a locale with changes was skipped
# as one with none (tools/locale), and a server that had started was waited
# for until the deadline (bin/visual).
scripts=0
for script in "${REPO_ROOT}"/bin/* "${REPO_ROOT}"/tools/acme-pebble/*.sh \
  "${REPO_ROOT}"/tools/testsuite-installer/*.sh "${REPO_ROOT}"/tools/locale/src/ots_locale/sh/*.sh; do
  [ -f "$script" ] || continue
  scripts=$((scripts + 1))
  assert_eq "${script#"${REPO_ROOT}/"} has no pipe into a grep that stops at its first match" "" \
    "$(grep -nE -- "$quiet_grep_after_pipe" "$script" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
done
assert_at_least "scripts read outside the suites" 40 "$scripts" "files"

protects 'a match found by a GitHub workflow or action step is never read as no match either'
# The same race in the `run:` steps of .github. Bash there has pipefail when
# the step has `shell: bash`, which GitHub starts with `-eo pipefail`, when a
# `defaults:` block gives that shell, or when the script sets it. A step with
# no `shell:` runs under `bash -e`, without pipefail: the pipeline's status is
# grep's alone and the race cannot change it, so those steps are left out.
#
# pipefail_steps prints the script lines of the steps that have pipefail,
# with their line numbers. The first pass over the file looks for a
# `defaults:` shell, which is then taken to cover every step of the file.
pipefail_steps() { # <workflow or action file>
  awk '
    function indent(text) { match(text, /[^ ]/); return RSTART - 1 }
    function end_step() { if (strict || all_strict) printf "%s", held; held = ""; strict = 0; step = -1 }
    function strict_shell(text) { return text ~ /^ *shell: *["'\'']?bash["'\'']? *(#.*)?$/ || text ~ /^ *shell:.*pipefail/ }
    function hold(text) {
      held = held FNR ":" text "\n"
      if (text !~ /^ *#/ && text ~ /set .*pipefail/) strict = 1
    }
    NR == FNR {
      if (in_defaults && /[^ ]/ && indent($0) <= defaults) in_defaults = 0
      if (/^ *defaults: *$/) { in_defaults = 1; defaults = indent($0) }
      if (in_defaults && strict_shell($0)) all_strict = 1
      next
    }
    FNR == 1 { step = -1 }
    in_script && (!/[^ ]/ || indent($0) > script) { hold($0); next }
    { in_script = 0 }
    !/[^ ]/ { next }
    step >= 0 && indent($0) <= step { end_step() }
    step < 0 && /^ *- / { step = indent($0); sub(/- /, "  ") }
    step < 0 || indent($0) != step + 2 { next }
    strict_shell($0) { strict = 1 }
    /^ *run: *[|>]/ { in_script = 1; script = indent($0); next }
    /^ *run:/ { hold($0) }
    END { end_step() }
  ' "$1" "$1"
}
steps_sample="$(mktemp)"
trap 'rm -f "$steps_sample"' EXIT
cat > "$steps_sample" << 'YAML'
on:
  push:
    tags:
      - 'v*'
jobs:
  sample:
    steps:
      - name: The shell after the script
        run: |
          one

          two
        shell: bash
      - run: three
      - shell: bash
        run: four
      - name: The script sets it
        run: |
          set -euo pipefail
          five
      - name: No pipefail
        env:
          LIST: |
            - shell: bash
        run: |
          # set -o pipefail
          six
YAML
assert_eq "the steps with pipefail are read, whatever sets it, and no other step" "\
10:          one
11:
12:          two
16:        run: four
19:          set -euo pipefail
20:          five" "$(pipefail_steps "$steps_sample")"
printf '%s\n' 'defaults:' '  run:' '    shell: bash' 'jobs:' '  sample:' '    steps:' '      - run: one' > "$steps_sample"
assert_eq "a defaults shell covers a step that names none" "7:        run: one" "$(pipefail_steps "$steps_sample")"

step_lines=0
for file in "${REPO_ROOT}"/.github/workflows/*.yml "${REPO_ROOT}"/.github/actions/*/action.yml; do
  [ -f "$file" ] || continue
  script="$(pipefail_steps "$file")"
  [ -n "$script" ] || continue
  step_lines=$((step_lines + $(wc -l <<< "$script")))
  assert_eq "${file#"${REPO_ROOT}/"} has no step with pipefail that pipes into a grep that stops at its first match" "" \
    "$(grep -E -- "$quiet_grep_after_pipe" <<< "$script" | grep -vE '^[0-9]+:[[:space:]]*#' || true)"
done
assert_at_least "script lines read from steps with pipefail" 500 "$step_lines" "lines"

# The pattern finds the three ways the option is written, and passes the
# two forms that replace it.
while IFS= read -r line; do
  assert_matches "the pattern finds: ${line}" "$quiet_grep_after_pipe" "$line"
done << 'LINES'
printf '%s\n' "$text" | grep -q match || continue
gitlab_job "$file" "$job" | grep -Fxq -- "$line" && found=yes
printf '%s\n' "$text" | grep -F --quiet -- "$line"
LINES
while IFS= read -r line; do
  assert_eq "the pattern passes: ${line}" "" "$(grep -E -- "$quiet_grep_after_pipe" <<< "$line" || true)"
done << 'LINES'
gitlab_job "$file" "$job" | grep -Fx -- "$line" > /dev/null || continue
grep -Fxq -- "$line" <<< "$text" || continue
if grep -q one "$file" || grep -q two "$file"; then
LINES
finish

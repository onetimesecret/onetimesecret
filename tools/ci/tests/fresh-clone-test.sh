#!/usr/bin/env bash
#
# tools/ci/tests/fresh-clone-test.sh
#
# bin/ci fresh-clone against stand-ins: a scratch directory
# (BIN_CI_FRESH_CLONE_ROOT) with stub bin/setup and tests/lanes/run, and
# `pnpm` and `git` stubs on PATH.
#
# WHAT THIS PROTECTS
#
# The fresh-clone job is the documented contributor path and nothing else, on
# a checkout nothing has prepared. Its value is the list of commands and
# their order: the unit lane before any frontend build, the browser lane with
# the browsers the test setup installed, a second setup run, and a clean tree
# at the end. A command dropped from the list leaves a job that passes
# without that proof, and a command added to it (a dependency install, a
# service start) hides a step the documentation does not state. So the
# commands the stubs record must be the single-line `run:` commands of the
# fresh-clone job in .github/workflows/fresh-clone.yml, in its order.
#
# tests/lanes/run clears GEM_HOME, so on the official Ruby image the gems
# bin/setup installed under it would be missing in the lane. The command
# unsets it before the first step; the stubs record what they see.
#
# Every call here sets BIN_CI_FRESH_CLONE_ROOT. Without it the command would
# run the real bin/setup in this checkout.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORKFLOW="${REPO_ROOT}/.github/workflows/fresh-clone.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
ROOT="${WORK}/root"
CALLS="${WORK}/calls.log"
ENVLOG="${WORK}/env.log"
mkdir -p "$STUBS" "${ROOT}/bin" "${ROOT}/tests/lanes"

printf '%s\n' "$ASSERT_SUITE"

# One stub for all four commands. It records its name and arguments, and in
# the second log the two variables of the Ruby image. The call whose line is
# STUB_FAIL exits with STUB_FAIL_STATUS, after STUB_FAIL_SKIP earlier calls
# of the same line have passed. `git status --porcelain` prints
# STUB_GIT_STATUS.
cat > "${STUBS}/recorder" << 'STUB'
#!/usr/bin/env bash
line="${STUB_NAME} $*"
line="${line% }"
seen="$(grep -cFx -- "$line" "$STUB_CALLS" 2> /dev/null)"
printf '%s\n' "$line" >> "$STUB_CALLS"
printf '%s :: GEM_HOME=%s BUNDLE_APP_CONFIG=%s\n' "$line" "${GEM_HOME-unset}" "${BUNDLE_APP_CONFIG-unset}" >> "$STUB_ENV"
if [ "$line" = 'git status --porcelain' ] && [ -n "${STUB_GIT_STATUS:-}" ]; then
  printf '%s\n' "$STUB_GIT_STATUS"
fi
if [ "$line" = "${STUB_FAIL:-}" ] && [ "${seen:-0}" -ge "${STUB_FAIL_SKIP:-0}" ]; then
  exit "${STUB_FAIL_STATUS:-1}"
fi
exit 0
STUB
stub() { # <path> <name the stub records>
  printf '#!/usr/bin/env bash\nSTUB_NAME=%q exec bash %q "$@"\n' "$2" "${STUBS}/recorder" > "$1"
  chmod +x "$1"
}
stub "${ROOT}/bin/setup" bin/setup
stub "${ROOT}/tests/lanes/run" tests/lanes/run
stub "${STUBS}/pnpm" pnpm
stub "${STUBS}/git" git

# run <env assignments...> -- <bin/ci fresh-clone arguments...>, as a GitLab
# job on the Ruby image (GITLAB_CI=true, GEM_HOME and BUNDLE_APP_CONFIG set)
# unless an assignment says otherwise. Sets OUT, RC, CALLED and ENVS.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  : > "$ENVLOG"
  OUT="$(env PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_ENV="$ENVLOG" \
    BIN_CI_FRESH_CLONE_ROOT="$ROOT" GITLAB_CI=true \
    GEM_HOME=/usr/local/bundle BUNDLE_APP_CONFIG=/usr/local/bundle \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" fresh-clone "$@" 2>&1 < /dev/null)"
  RC=$?
  CALLED="$(cat "$CALLS")"
  ENVS="$(cat "$ENVLOG")"
}

# The single-line `run:` commands of the workflow's fresh-clone job, in order.
github_run_commands() {
  awk '
    /^  [a-z0-9-]+:$/ { on = ($0 == "  fresh-clone:") }
    on && /^        run: [^|]/ { sub(/^        run: /, ""); print }
  ' "$WORKFLOW"
}

PATH_COMMANDS="\
bin/setup
bin/setup --doctor
bin/setup --test
tests/lanes/run unit
pnpm exec playwright install-deps chromium firefox webkit
tests/lanes/run browser
pnpm test
bin/setup --test"

protects "bin/ci fresh-clone: usage errors exit 64, and it runs no bin/setup outside a GitLab CI job"
run -- now
assert_eq "an argument exits 64" 64 "$RC"
assert_eq "a usage error runs nothing" "" "$CALLED"
run GITLAB_CI= --
assert_eq "outside GitLab CI exits 1" 1 "$RC"
assert_contains "the refusal says why" "runs only in a GitLab CI job" "$OUT"
assert_eq "the refusal runs nothing" "" "$CALLED"

protects "the documented contributor path, in the workflow's order, ending at a clean tree"
run --
assert_eq "a green path exits 0" 0 "$RC"
assert_eq "the path's commands, then the litter check" "${PATH_COMMANDS}
git status --porcelain" "$CALLED"
assert_contains "a clean tree is reported" "Working tree clean after setup, suites and the second setup run." "$OUT"
assert_matches "the time the path took is in the log" 'bin/ci fresh-clone: the contributor path took [0-9]+m [0-9]+s' "$OUT"
# The workflow has two more single-line commands: the start time, which
# this command keeps itself, and the chart of past GitHub runs, which has
# no GitLab port.
workflow_commands="$(github_run_commands)"
# shellcheck disable=SC2016 # the workflow's own text
START_TIME='echo "epoch=$(date +%s)" >> "$GITHUB_OUTPUT"'
CHART='bin/testsuite-installer ttfhw-chart'
assert_at_least "run commands read from the workflow" 10 "$(printf '%s' "$workflow_commands" | grep -c '')" "commands"
assert_eq "the path is the workflow's run commands, without its start time and its chart" \
  "$PATH_COMMANDS" "$(printf '%s\n' "$workflow_commands" | grep -vFx -e "$START_TIME" -e "$CHART")"
for extra in "$START_TIME" "$CHART"; do
  assert_line_count "the workflow has the command left out here: ${extra}" 1 "$extra" "$workflow_commands"
done

protects "bin/setup installs gems where the lane runner finds them: neither of the Ruby image's Bundler variables reaches a step"
assert_line_count "every step runs without GEM_HOME and BUNDLE_APP_CONFIG" 9 \
  ":: GEM_HOME=unset BUNDLE_APP_CONFIG=unset" "$ENVS"

protects "the first step that fails ends the path with its status, and the time is still reported"
while IFS= read -r command; do
  run STUB_FAIL="$command" STUB_FAIL_STATUS=3 --
  assert_eq "a failed '${command}' exits with its status" 3 "$RC"
  assert_eq "nothing runs after a failed '${command}'" "$command" "$(printf '%s\n' "$CALLED" | tail -n 1)"
  assert_matches "the time is reported after a failed '${command}'" 'the contributor path took [0-9]+m [0-9]+s' "$OUT"
  assert_not_contains "a failed '${command}' reports no clean tree" "Working tree clean" "$OUT"
done <<< "$(printf '%s\n' "$PATH_COMMANDS" | sort -u)"
run STUB_FAIL='bin/setup --test' STUB_FAIL_SKIP=1 STUB_FAIL_STATUS=4 --
assert_eq "a second bin/setup --test that fails exits with its status" 4 "$RC"
assert_eq "the first bin/setup --test passed and the suites ran before it" "$PATH_COMMANDS" "$CALLED"

protects "a file the setup or the suites changed or left behind fails the job"
run STUB_GIT_STATUS=' M pnpm-lock.yaml' --
assert_eq "a dirty tree exits 1" 1 "$RC"
assert_contains "the litter is listed" " M pnpm-lock.yaml" "$OUT"
assert_eq "the diff is printed after the status" "git --no-pager diff" "$(printf '%s\n' "$CALLED" | tail -n 1)"
assert_not_contains "a dirty tree is not reported clean" "Working tree clean" "$OUT"
assert_matches "the time is reported for a dirty tree" 'the contributor path took [0-9]+m [0-9]+s' "$OUT"
run STUB_FAIL='git status --porcelain' STUB_FAIL_STATUS=128 --
assert_eq "a git status that cannot run fails the job" 128 "$RC"

finish

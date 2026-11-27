#!/usr/bin/env bash
#
# tools/ci/tests/hygiene-test.sh
#
# bin/ci hygiene against a stand-in `pre-commit` on PATH.
#
# WHAT THIS PROTECTS
#
# The hygiene job checks the files a merge request changes. The two commits
# it hands to pre-commit decide which files those are: with the wrong pair
# the hooks see no file, or files the merge request never touched, and the
# first of those passes. SKIP decides which hooks run: a hook left out of it
# (eslint-staged, rubocop) fails in a job that has no node modules and no
# gems, and a hook added to it stops being checked anywhere. The list is the
# one in the hygiene job of .github/workflows/ci.yml, so this suite reads it
# from there. Outside a merge request pipeline the command must refuse, not
# run pre-commit without a range.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORKFLOW="${REPO_ROOT}/.github/workflows/ci.yml"
HOOKS="${REPO_ROOT}/.pre-commit-config.yaml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

cat > "${STUBS}/pre-commit" << 'STUB'
#!/usr/bin/env bash
printf 'pre-commit %s\n' "$*" >> "$STUB_CALLS"
printf 'SKIP=%s\n' "${SKIP-unset}" >> "$STUB_CALLS"
exit "${STUB_PRE_COMMIT_STATUS:-0}"
STUB
chmod +x "${STUBS}"/*

# run <env assignments...> -- <bin/ci arguments...>: bin/ci with the stub
# first on PATH and none of GitLab's merge request variables, unless the case
# sets them. Sets OUT (stdout and stderr), RC and CALLED.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u SKIP -u CI_COMMIT_SHA -u CI_MERGE_REQUEST_DIFF_BASE_SHA \
    -u CI_MERGE_REQUEST_SOURCE_BRANCH_SHA PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

BASE=1111111111111111111111111111111111111111
HEAD=2222222222222222222222222222222222222222
MERGED=3333333333333333333333333333333333333333

protects "hygiene refuses to run without a merge request's two commits"
run -- hygiene
assert_eq "no merge request variables: exit 1" 1 "$RC"
assert_contains "it says why" "not a merge request pipeline" "$OUT"
assert_eq "pre-commit was not called" "" "$CALLED"
run CI_COMMIT_SHA="$HEAD" -- hygiene
assert_eq "a branch pipeline (no base commit): exit 1" 1 "$RC"
assert_eq "pre-commit was not called without a base" "" "$CALLED"
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" -- hygiene
assert_eq "no head commit: exit 1" 1 "$RC"
assert_eq "pre-commit was not called without a head" "" "$CALLED"
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" CI_COMMIT_SHA="$HEAD" -- hygiene --all-files
assert_eq "an argument exits 64" 64 "$RC"
assert_eq "pre-commit was not called with an argument" "" "$CALLED"

protects "hygiene runs the hooks over the merge request's change, from its base to its source commit"
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" CI_COMMIT_SHA="$HEAD" -- hygiene
assert_eq "a merge request pipeline: exit 0" 0 "$RC"
assert_contains "pre-commit gets the base and the pipeline's commit" \
  "pre-commit run --from-ref ${BASE} --to-ref ${HEAD} --show-diff-on-failure" "$CALLED"
assert_not_contains "the run is scoped, not --all-files" "--all-files" "$CALLED"
# In a merged results pipeline CI_COMMIT_SHA is the merge commit, whose diff
# against the base includes the target branch's own new commits.
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" CI_COMMIT_SHA="$MERGED" \
  CI_MERGE_REQUEST_SOURCE_BRANCH_SHA="$HEAD" -- hygiene
assert_contains "a merged results pipeline: the head is the source branch's commit" \
  "pre-commit run --from-ref ${BASE} --to-ref ${HEAD} --show-diff-on-failure" "$CALLED"

protects "hygiene skips the hooks GitHub's hygiene job skips, and no other"
# `          SKIP: a,b,c` in the hygiene job's env block.
github_skip="$(sed -nE 's/^ +SKIP: ([a-z0-9,-]+)$/\1/p' "$WORKFLOW")"
assert_matches "ci.yml's hygiene job names one SKIP list" '^[a-z0-9-]+(,[a-z0-9-]+)+$' "$github_skip"
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" CI_COMMIT_SHA="$HEAD" SKIP=everything -- hygiene
assert_contains "pre-commit runs with ci.yml's SKIP, whatever the job's environment has" \
  "SKIP=${github_skip}" "$CALLED"
# A hook that is renamed in the config and not here is no longer skipped.
hooks="$(cat "$HOOKS")"
for hook in ${github_skip//,/ }; do
  assert_contains "skipped hook ${hook} is a hook in .pre-commit-config.yaml" "- id: ${hook}" "$hooks"
done

protects "hygiene's exit status is pre-commit's"
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" CI_COMMIT_SHA="$HEAD" STUB_PRE_COMMIT_STATUS=1 -- hygiene
assert_eq "a failed hook fails the command" 1 "$RC"
run CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" CI_COMMIT_SHA="$HEAD" STUB_PRE_COMMIT_STATUS=3 -- hygiene
assert_eq "pre-commit's own error status is passed on" 3 "$RC"

finish

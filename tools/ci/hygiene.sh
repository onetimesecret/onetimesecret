#!/usr/bin/env bash
#
# tools/ci/hygiene.sh — bin/ci hygiene: the pre-commit hooks that no other
# job runs (whitespace, end of file, merge-conflict markers, private keys,
# large files, ADR references), over the files a merge request changes. The
# command of the hygiene job in .github/workflows/ci.yml, with the two
# commits taken from GitLab's variables.
#
#   - The hooks see the merge request's change (--from-ref, --to-ref) and not
#     --all-files, so a file the merge request leaves alone never fails the
#     job.
#   - SKIP names the hooks with jobs of their own (eslint-staged, rubocop)
#     and the one that guards local commits (no-commit-to-branch). It is the
#     SKIP of the GitHub job; tools/ci/tests/hygiene-test.sh fails when the
#     two differ.
#   - The base is CI_MERGE_REQUEST_DIFF_BASE_SHA. The head is the source
#     branch's commit: CI_MERGE_REQUEST_SOURCE_BRANCH_SHA in a merged results
#     pipeline, where CI_COMMIT_SHA is the merge commit, and CI_COMMIT_SHA in
#     every other merge request pipeline. Both commits must be in the clone,
#     so the job sets GIT_DEPTH to 0.
#
# The hooks read the checked-out files. GitHub checks out the pull request
# merged into its base; a merge request pipeline checks out the source
# branch.
#
# pre-commit comes from the job, which installs a pinned release. The command
# exits with pre-commit's status. Without both commits it refuses to run:
# outside a merge request pipeline there is no change to scope the hooks to.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci hygiene"

base="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}"
head="${CI_MERGE_REQUEST_SOURCE_BRANCH_SHA:-${CI_COMMIT_SHA:-}}"
if [ -z "$base" ] || [ -z "$head" ]; then
  ci_die "hygiene checks the files a merge request changes, and this is not a merge request pipeline (it needs CI_MERGE_REQUEST_DIFF_BASE_SHA and CI_COMMIT_SHA)"
fi

cd "$CI_REPO_ROOT" || exit 1
export SKIP=eslint-staged,rubocop,no-commit-to-branch
printf 'bin/ci hygiene: hooks over %s...%s, skipping %s\n' "$base" "$head" "$SKIP"
exec pre-commit run --from-ref "$base" --to-ref "$head" --show-diff-on-failure

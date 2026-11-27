#!/usr/bin/env bash
#
# tools/ci/tests/api-docs-diff-test.sh
#
# bin/ci api-docs-diff against a scratch git repository standing in for this
# checkout, and stand-ins for `pnpm`, `node` and `bump` on PATH. No network.
#
# WHAT THIS PROTECTS
#
# The job tells a reviewer whether a merge request breaks an API. GitHub's
# job reports every failure of `bump diff` as breaking changes, so an
# authentication error or an outage reads as an API change and the job
# passes. Here a breaking change is `bump diff` exiting 1 after it printed a
# diff, and every other failure fails the command: the two must not be
# confused in either direction, and breaking changes alone must not fail it.
#
# The comparison is the merge request against its base commit, both
# generated in the job. If the base documents came from the merge request's
# own tree, every diff would be empty and the job would say no breaking
# change. The generated documents are checked as in the workflow: none at
# all, or one that is not JSON, is a failure of the generator, not a diff.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORKFLOW="${REPO_ROOT}/.github/workflows/bump-api-docs.yml"
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
BUMP="${WORK}/bump"
APP="${WORK}/app"
mkdir -p "$STUBS" "$BUMP"

printf '%s\n' "$ASSERT_SUITE"

# A git that reads no configuration but its repository's own.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git_as() { # <repository> <git arguments...>
  local repo="$1"
  shift
  git -C "$repo" -c user.name=suite -c user.email=suite@example.com "$@"
}

# pnpm: `run openapi:generate` writes the documents committed under specs/
# in the tree it runs in, so the base worktree and the checkout generate
# different ones. STUB_PNPM_FAIL names the tree (head or base) and the
# command (install or generate) that fails.
cat > "${STUBS}/pnpm" << 'STUB'
#!/usr/bin/env bash
tree=head
case "$PWD" in */tmp/api-docs-base) tree=base ;; esac
printf 'pnpm [%s] %s\n' "$tree" "$*" >> "$STUB_CALLS"
case "$1" in
  install) [ "${STUB_PNPM_FAIL:-}" != "${tree}-install" ] ;;
  run)
    [ "${STUB_PNPM_FAIL:-}" != "${tree}-generate" ] || exit 1
    mkdir -p generated/openapi
    for file in specs/*.json; do
      [ -f "$file" ] && cp "$file" generated/openapi/
    done
    exit 0
    ;;
esac
STUB
# node: the JSON check. A document that holds NOT-JSON is not JSON.
cat > "${STUBS}/node" << 'STUB'
#!/usr/bin/env bash
! grep -q NOT-JSON "${@: -1}"
STUB
# bump: prints <document>.out and exits <document>.status from STUB_BUMP_DIR;
# with neither, an unchanged document.
cat > "${STUBS}/bump" << 'STUB'
#!/usr/bin/env bash
printf 'bump %s\n' "$*" >> "$STUB_CALLS"
printf 'token=%s id=%s hub=%s branch=%s\n' "${BUMP_TOKEN-unset}" "${BUMP_ID-unset}" \
  "${BUMP_HUB_ID-unset}" "${BUMP_BRANCH_NAME-unset}" >> "${STUB_CALLS}.env"
name="$(basename "$3")"
if [ -f "${STUB_BUMP_DIR}/${name}.out" ]; then
  cat "${STUB_BUMP_DIR}/${name}.out"
fi
if [ -f "${STUB_BUMP_DIR}/${name}.status" ]; then
  exit "$(cat "${STUB_BUMP_DIR}/${name}.status")"
fi
exit 0
STUB
chmod +x "${STUBS}"/*

# The stand-in checkout. At the base commit the generator writes v1, v2 and
# internal; the merge request changes v1 and v2, adds v3 and drops internal.
git init -q -b main "$APP"
mkdir -p "${APP}/specs"
printf 'tmp/\ngenerated/\n' > "${APP}/.gitignore"
for name in v1 v2 internal; do
  printf '{"doc": "%s", "at": "base"}\n' "$name" > "${APP}/specs/openapi.${name}.json"
done
git_as "$APP" add -A
git_as "$APP" commit -q -m base
BASE="$(git -C "$APP" rev-parse HEAD)"
for name in v1 v2 v3; do
  printf '{"doc": "%s", "at": "head"}\n' "$name" > "${APP}/specs/openapi.${name}.json"
done
git_as "$APP" rm -q specs/openapi.internal.json
git_as "$APP" add -A
git_as "$APP" commit -q -m 'merge request'

# bump_says <document> <status> [<output>]: what the stand-in answers.
bump_says() {
  printf '%s\n' "$2" > "${BUMP}/openapi.$1.json.status"
  rm -f "${BUMP}/openapi.$1.json.out"
  [ "$#" -lt 3 ] || printf '%s\n' "$3" > "${BUMP}/openapi.$1.json.out"
}
bump_reset() {
  rm -f "${BUMP}"/*
  bump_says v1 0 'Added: GET /v1/status'
  bump_says v2 1 'Removed: GET /v2/secret'
}

# run <env assignments...> -- <bin/ci arguments...>: bin/ci against the
# stand-ins, with no merge request variable unless the case sets it. Sets OUT
# (stdout and stderr), RC and CALLED.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u CI_MERGE_REQUEST_DIFF_BASE_SHA \
    PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_BUMP_DIR="$BUMP" BIN_CI_API_DOCS_ROOT="$APP" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}
mr=("CI_MERGE_REQUEST_DIFF_BASE_SHA=${BASE}")
worktrees() { git -C "$APP" worktree list | grep -c ''; }

protects "api-docs-diff needs a merge request's base commit"
run -- api-docs-diff
assert_eq "no base commit: exit 1" 1 "$RC"
assert_contains "it says why" "CI_MERGE_REQUEST_DIFF_BASE_SHA is empty" "$OUT"
assert_eq "nothing was generated or compared" "" "$CALLED"
run "${mr[@]}" -- api-docs-diff v1
assert_eq "an argument exits 64" 64 "$RC"

protects "api-docs-diff compares each document of the base commit with the merge request's, without a token"
bump_reset
run "${mr[@]}" -- api-docs-diff
assert_eq "a diff with breaking changes and no failure: exit 0" 0 "$RC"
assert_eq "the generator runs in both trees, with the base tree's own install, then one diff per shared document" "\
pnpm [head] run openapi:generate -- --force
pnpm [base] install --frozen-lockfile
pnpm [base] run openapi:generate -- --force
bump diff tmp/api-docs-diff/base/openapi.v1.json generated/openapi/openapi.v1.json --fail-on-breaking
bump diff tmp/api-docs-diff/base/openapi.v2.json generated/openapi/openapi.v2.json --fail-on-breaking" "$CALLED"
assert_not_contains "no token and no documentation id reach bump" "--token" "$CALLED"
# With a token and an id in its environment the CLI signs in and creates a
# version in that hub, whatever its arguments say.
: > "${CALLS}.env"
run "${mr[@]}" BUMP_TOKEN=t BUMP_ID=doc BUMP_HUB_ID=hub BUMP_BRANCH_NAME=b -- api-docs-diff
assert_eq "bump's environment has no token, id, hub or branch, even when the job's has" \
  "token=unset id=unset hub=unset branch=unset" "$(sort -u "${CALLS}.env")"
bump_reset
run "${mr[@]}" -- api-docs-diff
assert_not_contains "no documentation id reaches bump" "--doc" "$CALLED"
assert_eq "the base document is the base commit's" '{"doc": "v1", "at": "base"}' \
  "$(cat "${APP}/tmp/api-docs-diff/base/openapi.v1.json")"
assert_eq "the other document is the merge request's" '{"doc": "v1", "at": "head"}' \
  "$(cat "${APP}/generated/openapi/openapi.v1.json")"
assert_contains "the generator's command is the workflow's" \
  "        run: pnpm run openapi:generate -- --force" "$(cat "$WORKFLOW")"

protects "breaking changes are reported and do not fail the command"
assert_contains "the unbroken document is reported as such" "openapi.v1.json: no breaking change" "$OUT"
assert_contains "the breaking document is named" "breaking changes in: openapi.v2.json" "$OUT"
assert_contains "its diff is in the log" "Removed: GET /v2/secret" "$OUT"
assert_eq "its diff is kept for the artifacts" "Removed: GET /v2/secret" \
  "$(cat "${APP}/tmp/api-docs-diff/openapi.v2.txt")"
assert_contains "a document only the merge request generates is not compared" \
  "openapi.v3.json is new in this merge request" "$OUT"
assert_contains "a document only the base generates is not compared" \
  "openapi.internal.json is generated at the base commit and not by this merge request" "$OUT"
assert_eq "the base worktree is removed afterwards" 1 "$(worktrees)"
leftover=no
[ -e "${APP}/tmp/api-docs-base" ] && leftover=yes
assert_eq "its directory is removed too" no "$leftover"
assert_eq "the checkout has no change git reports" "" "$(git -C "$APP" status --porcelain)"

protects "a comparison that could not be made fails the command and is not called a breaking change"
bump_reset
bump_says v1 100 # an API or network error
run "${mr[@]}" -- api-docs-diff
assert_eq "bump diff exit 100 for v1: exit 1" 1 "$RC"
assert_contains "the failed document is named" "could not compare: openapi.v1.json" "$OUT"
assert_contains "the status is in the log" "openapi.v1.json: bump diff failed with status 100" "$OUT"
assert_contains "the other document's breaking changes are still reported" \
  "breaking changes in: openapi.v2.json" "$OUT"
assert_not_contains "the failure is not listed as breaking" "breaking changes in: openapi.v1.json" "$OUT"
bump_reset
bump_says v2 1 # status 1 with no diff printed: an error bump did not expect
run "${mr[@]}" -- api-docs-diff
assert_eq "bump diff exit 1 with no diff: exit 1" 1 "$RC"
assert_contains "it is a failed comparison" "could not compare: openapi.v2.json" "$OUT"
assert_not_contains "it is not a breaking change" "breaking changes in" "$OUT"
bump_reset
bump_says v2 2 'usage' # a usage error or a timeout
run "${mr[@]}" -- api-docs-diff
assert_eq "bump diff exit 2: exit 1" 1 "$RC"
assert_not_contains "exit 2 is not a breaking change either" "breaking changes in" "$OUT"
bump_reset
bump_says v2 0 'Added: GET /v2/status'
run "${mr[@]}" -- api-docs-diff
assert_eq "no breaking change anywhere: exit 0" 0 "$RC"
assert_not_contains "nothing is listed as breaking" "breaking changes in" "$OUT"

protects "a generator that fails, or writes no usable document, is a failure and not a diff"
bump_reset
run "${mr[@]}" STUB_PNPM_FAIL=head-generate -- api-docs-diff
assert_eq "the generator fails on the merge request: exit 1" 1 "$RC"
assert_not_contains "the base is not generated after that" "[base]" "$CALLED"
assert_not_contains "nothing is compared after that" "bump diff" "$CALLED"
run "${mr[@]}" STUB_PNPM_FAIL=base-generate -- api-docs-diff
assert_eq "the generator fails on the base commit: exit 1" 1 "$RC"
assert_contains "the base commit is named" "the OpenAPI generator failed on the base commit ${BASE}" "$OUT"
assert_not_contains "nothing is compared after a base failure" "bump diff" "$CALLED"
assert_eq "the base worktree is removed after a failure" 1 "$(worktrees)"
run "${mr[@]}" STUB_PNPM_FAIL=base-install -- api-docs-diff
assert_eq "the base tree's install fails: exit 1" 1 "$RC"
assert_not_contains "the generator does not run on a tree without its modules" \
  "pnpm [base] run" "$CALLED"
run CI_MERGE_REQUEST_DIFF_BASE_SHA=0123456789abcdef0123456789abcdef01234567 -- api-docs-diff
assert_eq "a base commit the clone does not have: exit 1" 1 "$RC"
assert_contains "the log says what the job needs" "the job needs the full history" "$OUT"
printf 'NOT-JSON\n' > "${APP}/specs/openapi.v2.json"
run "${mr[@]}" -- api-docs-diff
assert_eq "a generated document that is not JSON: exit 1" 1 "$RC"
assert_contains "the document is named" "not JSON: ./generated/openapi/openapi.v2.json" "$OUT"
assert_not_contains "nothing is compared with a broken document" "bump diff" "$CALLED"
rm "${APP}"/specs/*.json
run "${mr[@]}" -- api-docs-diff
assert_eq "no document generated: exit 1" 1 "$RC"
assert_contains "the log says none was generated" "no OpenAPI document was generated" "$OUT"

finish

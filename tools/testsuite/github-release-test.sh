#!/usr/bin/env bash
#
# tools/testsuite/github-release-test.sh
#
# Covers .github/scripts/github-release.sh and its wiring in
# .github/workflows/github-release.yml.
#
# WHAT THIS PROTECTS
#
# The product's footers link every version to its GitHub release page, and
# that page sends readers to the GitLab release of the same tag. v0.26.21
# had a GitHub page whose "Release notes" link answered 404, because nothing
# checked that the GitLab release existed. The script must copy the GitLab
# release's description, and must create no page when GitLab has no release.
# A page a person wrote must stay as written. A page this workflow created
# must take the GitLab release's current text, so an edit on GitLab can be
# brought over. A pre-release tag must not become GitHub's "latest".
# The page also tells readers which image tags to pull, and the GitLab
# release exists before the images do. The workflow can be started by hand
# for any tag, so the script must find the successful image run for that tag
# and commit itself before it creates a page.
#
# gh, curl and sleep are stubs on PATH. curl answers the request for the
# GitLab release from a queue of `<status> <body file>` lines; the queue's
# last line repeats.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

SCRIPT="${REPO_ROOT}/.github/scripts/github-release.sh"
WORKFLOW="${REPO_ROOT}/.github/workflows/github-release.yml"
OCI_WORKFLOW="${REPO_ROOT}/.github/workflows/build-and-publish-oci-images.yml"

printf '%s\n' "$ASSERT_SUITE"

for file in "$SCRIPT" "$WORKFLOW" "$OCI_WORKFLOW"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/stubs"

# gh: `api .../commits/<tag>` prints STUB_TAG_SHA, and `api .../runs` prints
# image-runs.json or exits with STUB_RUNS_STATUS. `release view` prints
# STUB_RELEASE_AUTHOR, or fails when it is empty. `release create` and
# `release edit` are logged, and the notes file they name is kept.
cat > "$WORK/stubs/gh" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RELEASE_TEST_DIR/gh.log"
case "$1 ${2:-}" in
  api\ *)
    case "$*" in
      */commits/*) printf '%s\n' "$STUB_TAG_SHA" ;;
      */actions/workflows/*/runs*)
        [ "${STUB_RUNS_STATUS:-0}" -eq 0 ] || exit "$STUB_RUNS_STATUS"
        cat "$RELEASE_TEST_DIR/image-runs.json"
        ;;
      *) echo "gh stub: unexpected api call: $*" >&2; exit 99 ;;
    esac
    ;;
  release\ view)
    [ -n "${STUB_RELEASE_AUTHOR:-}" ] || exit 1
    printf '%s\n' "$STUB_RELEASE_AUTHOR"
    ;;
  release\ create | release\ edit)
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --notes-file ]; then cp "$2" "$RELEASE_TEST_DIR/notes.md"; fi
      shift
    done
    exit "${STUB_WRITE_STATUS:-0}"
    ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
cat > "$WORK/stubs/curl" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RELEASE_TEST_DIR/curl.log"
out=''
while [ "$#" -gt 1 ]; do
  if [ "$1" = --output ]; then out="$2"; fi
  shift
done
n=$(($(cat "$RELEASE_TEST_DIR/curl.count" 2> /dev/null || echo 0) + 1))
echo "$n" > "$RELEASE_TEST_DIR/curl.count"
line="$(sed -n "${n}p" "$RELEASE_TEST_DIR/queue")"
[ -n "$line" ] || line="$(tail -n 1 "$RELEASE_TEST_DIR/queue")"
read -r status body <<< "$line"
if [ "$status" = exit ]; then exit "$body"; fi
[ -z "$body" ] || cp "$RELEASE_TEST_DIR/$body" "$out"
printf '%s' "$status"
STUB
cat > "$WORK/stubs/sleep" << 'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$RELEASE_TEST_DIR/sleeps.log"
STUB
chmod +x "$WORK/stubs/gh" "$WORK/stubs/curl" "$WORK/stubs/sleep"

SHA=0123456789abcdef0123456789abcdef01234567
OTHER_SHA=89abcdef0123456789abcdef0123456789abcdef
PROJECT=4242

# One run of the image workflow as GitHub's API returns it: the successful
# run for the push of <tag> at $SHA. Arguments are jq assignments that
# replace a field, for example `.conclusion = "failure"`.
image_run() { # <tag> [<jq assignment>...]
  local tag="$1" filter='.'
  shift
  local edit
  for edit in "$@"; do filter="${filter} | ${edit}"; done
  jq -cn --arg tag "$tag" --arg sha "$SHA" \
    '{event: "push", head_branch: $tag, head_sha: $sha, status: "completed", conclusion: "success"}' \
    | jq -c "$filter"
}
# Sets the image runs GitHub lists: each argument is one run.
image_runs() {
  printf '%s\n' "$@" | jq -cs '{total_count: length, workflow_runs: .}' > "$WORK/run/image-runs.json"
}

# Starts a scenario: empty logs, one successful image run for <tag>, and the
# GitLab release of <tag> with a two-line description as the only queued
# response.
scenario() { # <tag>
  rm -rf "$WORK/run"
  mkdir -p "$WORK/run"
  : > "$WORK/run/gh.log"
  : > "$WORK/run/curl.log"
  : > "$WORK/run/sleeps.log"
  : > "$WORK/run/output"
  jq -n --arg tag "$1" '{tag_name: $tag, description: "## Changes\n\n- One `change`. (#1)"}' > "$WORK/run/release.json"
  echo '{"message":"404 Not Found"}' > "$WORK/run/missing.json"
  echo "200 release.json" > "$WORK/run/queue"
  image_runs "$(image_run "$1")"
}
# run <tag> [<env assignments>...]: sets OUT, RC, GH (the gh calls), NOTES
# (the notes file a create or edit was given) and OUTPUT (GITHUB_OUTPUT).
run() {
  local tag="$1"
  shift
  OUT="$(env -u GITLAB_API -u GITLAB_URL PATH="$WORK/stubs:$PATH" RELEASE_TEST_DIR="$WORK/run" \
    GITHUB_OUTPUT="$WORK/run/output" GH_TOKEN=stub GH_REPO=owner/repo GITLAB_PROJECT_ID="$PROJECT" \
    STUB_TAG_SHA="$SHA" RUN_SHA="$SHA" STUB_RELEASE_AUTHOR='' TAG="$tag" "$@" bash "$SCRIPT" 2>&1)"
  RC=$?
  GH="$(cat "$WORK/run/gh.log")"
  NOTES="$(cat "$WORK/run/notes.md" 2> /dev/null || true)"
  OUTPUT="$(cat "$WORK/run/output")"
}

# --- a new page --------------------------------------------------------------------

protects "the page is a copy of the GitLab release"
scenario v1.2.3
run v1.2.3
assert_eq "a tag with a GitLab release exits 0" 0 "$RC"
assert_contains "it asks GitLab for the tag's release" \
  "https://gitlab.com/api/v4/projects/${PROJECT}/releases/v1.2.3" "$(cat "$WORK/run/curl.log")"
assert_contains "it asks GitHub for the tag's successful image runs at its commit" \
  "api --method GET repos/owner/repo/actions/workflows/build-and-publish-oci-images.yml/runs -f event=push -f branch=v1.2.3 -f head_sha=${SHA} -f status=success" "$GH"
assert_contains "it creates the release for the tag" "release create v1.2.3 --verify-tag --title v1.2.3 --notes-file" "$GH"
expected="$(
  cat << 'MD'
## Changes

- One `change`. (#1)

---

This page is a copy of the [GitLab release](https://gitlab.com/onetimesecret/onetimesecret/-/releases/v1.2.3). Development, issues and merge requests are on [GitLab](https://gitlab.com/onetimesecret/onetimesecret); this repository is a read-only mirror.
MD
)"
assert_eq "the notes are the GitLab description and a pointer to it" "$expected" "$NOTES"
assert_not_contains "a release is not marked a pre-release" "--prerelease" "$GH"
assert_eq "the visual archive is dispatched" "dispatch_archive=true" "$OUTPUT"

protects "a pre-release tag does not become the latest release"
scenario v1.2.3-rc0
run v1.2.3-rc0
assert_eq "a pre-release exits 0" 0 "$RC"
assert_contains "it is created as a pre-release" "--prerelease --latest=false" "$GH"

# --- no published images ---------------------------------------------------------------

protects "no page is created for a tag whose images were not published"
# The case a run started by hand can meet: the tag is on GitHub and GitLab
# has its release, but the image workflow never succeeded for it. Such a run
# has no RUN_SHA.
scenario v1.2.3
jq -cn '{total_count: 0, workflow_runs: []}' > "$WORK/run/image-runs.json"
run v1.2.3 RUN_SHA=
assert_eq "tag and notes without images fails" 1 "$RC"
assert_not_contains "nothing was created" "release create" "$GH"
assert_eq "GitLab is not asked" "" "$(cat "$WORK/run/curl.log")"
assert_contains "the error says the images are missing" "the images are not published" "$OUT"
assert_eq "nothing is dispatched" "" "$OUTPUT"

scenario v1.2.3
run v1.2.3 RUN_SHA=
assert_eq "a run started by hand creates the page once the images exist" 0 "$RC"
assert_contains "the page is created" "release create v1.2.3" "$GH"

# GitHub is asked for successful push runs of this tag at this commit. A run
# that is none of those must not count if the answer has one anyway.
for edit in '.conclusion = "failure"' '.conclusion = "cancelled"' '.status = "in_progress" | .conclusion = null' \
  ".head_sha = \"${OTHER_SHA}\"" '.head_branch = "v1.2.4"' '.event = "workflow_dispatch"' '.event = "schedule"'; do
  scenario v1.2.3
  image_runs "$(image_run v1.2.3 "$edit")"
  run v1.2.3 RUN_SHA=
  assert_eq "an image run with ${edit} creates nothing" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"
done

scenario v1.2.3
image_runs "$(image_run v1.2.3 '.conclusion = "failure"')" "$(image_run v1.2.3)"
run v1.2.3 RUN_SHA=
assert_eq "one successful run among failed ones is enough" 0 "$RC"

scenario v1.2.3
run v1.2.3 RUN_SHA= STUB_RUNS_STATUS=1
assert_eq "a failed request for the runs creates nothing" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"
scenario v1.2.3
echo '[]' > "$WORK/run/image-runs.json"
run v1.2.3 RUN_SHA=
assert_eq "an answer that is not a list of runs creates nothing" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"

protects "the image run is the one for the commit the tag points to now"
scenario v1.2.3
run v1.2.3 RUN_SHA= STUB_TAG_SHA="$OTHER_SHA"
assert_eq "a tag that moved since its images were built gets no page" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"

# --- no GitLab release ---------------------------------------------------------------

protects "no page is created for a tag GitLab has no release for"
scenario v1.2.3
echo "404 missing.json" > "$WORK/run/queue"
run v1.2.3 RELEASE_WAIT_ATTEMPTS=3
assert_eq "a missing GitLab release fails" 1 "$RC"
assert_eq "it asked as often as allowed" 3 "$(wc -l < "$WORK/run/curl.log" | tr -d ' ')"
assert_eq "it paused between the requests" 2 "$(wc -l < "$WORK/run/sleeps.log" | tr -d ' ')"
assert_not_contains "nothing was created" "release create" "$GH"
assert_contains "the error says how to recover" "bin/ci gitlab-release --tag v1.2.3" "$OUT"
assert_eq "nothing is dispatched" "" "$OUTPUT"

scenario v1.2.3
printf '%s\n' "404 missing.json" "exit 7" "200 release.json" > "$WORK/run/queue"
run v1.2.3
assert_eq "a release that appears during the wait is copied" 0 "$RC"
assert_contains "after the wait, the page is created" "release create v1.2.3" "$GH"

scenario v1.2.3
jq -n '{tag_name: "v1.2.3", description: ""}' > "$WORK/run/release.json"
run v1.2.3
assert_eq "a GitLab release with no description fails" 1 "$RC"
assert_not_contains "and creates nothing" "release create" "$GH"

scenario v1.2.3
jq -n '{tag_name: "v9.9.9", description: "another release"}' > "$WORK/run/release.json"
run v1.2.3
assert_eq "another tag's release fails" 1 "$RC"
assert_not_contains "and creates nothing" "release create" "$GH"

# --- an existing page ------------------------------------------------------------------

protects "a page a person wrote is left as written"
scenario v1.2.3
run v1.2.3 STUB_RELEASE_AUTHOR=delano
assert_eq "an existing page exits 0" 0 "$RC"
assert_not_contains "it is not edited" "release edit" "$GH"
assert_not_contains "it is not created again" "release create" "$GH"
assert_eq "GitLab is not asked" "" "$(cat "$WORK/run/curl.log")"
assert_eq "its own release event started the archive" "dispatch_archive=false" "$OUTPUT"

protects "a page this workflow created takes the GitLab release's current text"
scenario v1.2.3
run v1.2.3 'STUB_RELEASE_AUTHOR=github-actions[bot]' RUN_SHA=
assert_eq "the workflow's own page exits 0" 0 "$RC"
assert_contains "its notes are replaced" "release edit v1.2.3 --notes-file" "$GH"
assert_not_contains "it is not created again" "release create" "$GH"
assert_eq "the notes are the GitLab release's" "$expected" "$NOTES"
assert_eq "the archive is dispatched again" "dispatch_archive=true" "$OUTPUT"
assert_not_contains "the image runs are not asked for again" "actions/workflows" "$GH"

# --- refusals ----------------------------------------------------------------------------

protects "only a release tag at the commit the images were built from gets a page"
scenario v1.2.3
run nightly
assert_eq "a name that is not a release tag is refused" 64 "$RC"
assert_eq "before any call" "" "$GH"
scenario v1.2.3
run v1.2.3 STUB_TAG_SHA="$OTHER_SHA"
assert_eq "a tag that moved fails" 1 "$RC"
assert_not_contains "and creates nothing" "release create" "$GH"
scenario v1.2.3
run v1.2.3 GITLAB_PROJECT_ID=
assert_eq "no project id is refused" 64 "$RC"
scenario v1.2.3
run v1.2.3 STUB_WRITE_STATUS=1
assert_eq "a create that fails fails the step" 1 "$RC"
assert_eq "and dispatches nothing" "" "$OUTPUT"

# --- the workflow ----------------------------------------------------------------------------

protects "the workflow runs the script for the same GitLab project as the release gate"
workflow="$(cat "$WORKFLOW")"
assert_contains "the step runs the script" "        run: ./.github/scripts/github-release.sh" "$workflow"
assert_contains "the script is checked out" "          sparse-checkout: .github/scripts" "$workflow"
project="$(sed -nE "s/^ +GITLAB_PROJECT_ID: '([0-9]+)'$/\\1/p" "$WORKFLOW")"
assert_matches "the workflow names one GitLab project" '^[0-9]+$' "$project"
assert_eq "it is the project the image workflow's gate asks" \
  "$(sed -nE "s/^ +GITLAB_PROJECT_ID: '([0-9]+)'$/\\1/p" "$OCI_WORKFLOW")" "$project"
# shellcheck disable=SC2016 # GitHub expressions, matched as the workflow writes them
assert_contains "the tag is the image run's, or the one typed" \
  '          TAG: ${{ github.event.workflow_run.head_branch || inputs.tag }}' "$workflow"
image_workflow="$(sed -nE 's/^IMAGE_WORKFLOW="\$\{IMAGE_WORKFLOW:-([^}]+)\}"$/\1/p' "$SCRIPT")"
assert_eq "the script asks for the runs of the workflow that starts this one" \
  "$(sed -nE "s/^name: (.+)$/\\1/p" "${REPO_ROOT}/.github/workflows/${image_workflow}")" \
  "$(sed -nE "s/^    workflows: \['(.+)'\]$/\\1/p" "$WORKFLOW")"
assert_contains "the job may read workflow runs" "  actions: write " "$workflow"
)  actions: write' "$workflow"
assert_contains "the archive step reads the script's output" \
  "        if: steps.create.outputs.dispatch_archive == 'true'" "$workflow"

finish

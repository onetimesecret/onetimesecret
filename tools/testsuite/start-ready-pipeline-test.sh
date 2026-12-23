#!/usr/bin/env bash
#
# tools/testsuite/start-ready-pipeline-test.sh
#
# Covers .agents/skills/merge/start-ready-pipeline.sh, which starts the full
# pipeline of a merge request that was marked ready and cancels the one its
# draft left behind.
#
# WHAT THIS PROTECTS
#
# GitLab does not auto-cancel a pipeline when the newer one tests the same
# commit, so the draft's lint and build jobs keep their place in the runner
# queue and run a second time beside the full pipeline. The script cancels
# them. A wrong cancellation costs more than a missed one: the pipeline that
# auto-merge waits for must never be cancelled. Only the draft-gate job tells
# the two apart, so most cases below are pipelines that must be left alone.
#
# glab is a stub on PATH. It logs each call and answers from the files
# mr.json, created.json, pipelines.json and jobs-<id>.json of the case; a
# missing file makes the call fail.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

SKILL_DIR=".agents/skills/merge"
SCRIPT="${REPO_ROOT}/${SKILL_DIR}/start-ready-pipeline.sh"

printf '%s\n' "$ASSERT_SUITE"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
CASE="${WORK}/case"
mkdir -p "${WORK}/stubs"
cat > "${WORK}/stubs/glab" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
method=GET
[ "$1" = api ]
shift
if [ "$1" = --method ]; then
  method="$2"
  shift 2
fi
path="${1#projects/onetimesecret%2Fonetimesecret/}"
printf '%s %s\n' "$method" "$path" >> "$GLAB_CASE/calls.log"
case "$method $path" in
  'GET merge_requests/7') cat "$GLAB_CASE/mr.json" ;;
  'POST merge_requests/7/pipelines') cat "$GLAB_CASE/created.json" ;;
  'GET merge_requests/7/pipelines'*) cat "$GLAB_CASE/pipelines.json" ;;
  'GET pipelines/'*'/jobs'*)
    id="${path#pipelines/}"
    cat "$GLAB_CASE/jobs-${id%%/*}.json"
    ;;
  'POST pipelines/'*'/cancel') [ ! -e "$GLAB_CASE/cancel-fails" ] ;;
  *) echo "glab stub: unexpected call: $method $path" >&2; exit 99 ;;
esac
STUB
chmod +x "${WORK}/stubs/glab"

LINT_AND_BUILD='{"name":"rubocop","status":"success"},{"name":"image-build","status":"pending"}'
FULL='[{"name":"rubocop","status":"success"},{"name":"smoke-lane","status":"pending"}]'

# A ready merge request whose new pipeline is 200 and whose draft left
# pipeline 100 pending. Each case changes what differs.
new_case() {
  rm -rf "$CASE"
  mkdir -p "$CASE"
  echo '{"iid":7,"state":"opened","draft":false}' > "${CASE}/mr.json"
  echo '{"id":200,"status":"created","web_url":"https://gitlab.example/pipelines/200"}' > "${CASE}/created.json"
  pipelines '200 created' '100 pending'
  echo "$FULL" > "${CASE}/jobs-200.json"
  echo "[${LINT_AND_BUILD},{\"name\":\"draft-gate\",\"status\":\"manual\"}]" > "${CASE}/jobs-100.json"
}
pipelines() { # <"id status">...
  printf '%s\n' "$@" | jq -Rn '[inputs | split(" ") | {id: (.[0] | tonumber), status: .[1]}]' > "${CASE}/pipelines.json"
}
run() { # [argument...]: sets OUT, RC, CANCELLED and STARTED
  OUT="$(PATH="${WORK}/stubs:${PATH}" GLAB_CASE="$CASE" bash "$SCRIPT" "$@" 2>&1)"
  RC=$?
  touch "${CASE}/calls.log"
  CANCELLED="$(sed -n 's|^POST pipelines/\(.*\)/cancel$|\1|p' "${CASE}/calls.log")"
  STARTED="$(grep -c '^POST merge_requests/7/pipelines$' "${CASE}/calls.log")"
}

protects "marking a merge request ready leaves one pipeline in the runner queue, the full one"
new_case
run 7
assert_eq "it succeeds" 0 "$RC"
assert_eq "it starts one pipeline" 1 "$STARTED"
assert_eq "it cancels the draft's pipeline" 100 "$CANCELLED"
assert_contains "it prints the new pipeline's address" "https://gitlab.example/pipelines/200" "$OUT"
assert_eq "it starts the new pipeline before it cancels the old one" \
  "POST merge_requests/7/pipelines POST pipelines/100/cancel" \
  "$(grep '^POST' "${CASE}/calls.log" | paste -s -d ' ' -)"
for status in created waiting_for_resource preparing running; do
  new_case
  pipelines '200 created' "100 ${status}"
  run 7
  assert_eq "a draft's ${status} pipeline is cancelled" 100 "$CANCELLED"
done

protects "a pipeline that a merge can rely on is never cancelled"
new_case
echo "$FULL" > "${CASE}/jobs-100.json"
run 7
assert_eq "an older full pipeline, of a ci:full draft or an earlier ready run, is left alone" "" "$CANCELLED"
assert_eq "and the script still succeeds" 0 "$RC"
new_case
echo "[${LINT_AND_BUILD},{\"name\":\"draft-gate\",\"status\":\"manual\"}]" > "${CASE}/jobs-200.json"
run 7
assert_eq "the pipeline it just started is never cancelled" 100 "$CANCELLED"
new_case
rm "${CASE}/jobs-100.json"
run 7
assert_eq "a pipeline whose jobs cannot be read is left alone" "" "$CANCELLED"
new_case
pipelines '200 created' '100 manual' '99 success' '98 canceled' '97 failed'
run 7
assert_eq "a pipeline with nothing queued or running is left alone" "" "$CANCELLED"

protects "nothing is cancelled unless the full pipeline exists"
new_case
rm "${CASE}/created.json"
run 7
assert_eq "it fails when GitLab does not create the pipeline" 1 "$RC"
assert_eq "and cancels nothing" "" "$CANCELLED"
new_case
echo '{"iid":7,"state":"opened","draft":true}' > "${CASE}/mr.json"
run 7
assert_eq "a draft is refused" 1 "$RC"
assert_eq "a draft gets no new pipeline" 0 "$STARTED"
assert_eq "a draft's pipeline is not cancelled" "" "$CANCELLED"
new_case
echo '{"iid":7,"state":"merged","draft":false}' > "${CASE}/mr.json"
run 7
assert_eq "a merged merge request is refused" "1 0" "$RC $STARTED"

protects "a failed cancellation costs runner time, not the merge"
new_case
touch "${CASE}/cancel-fails"
run 7
assert_eq "the script still succeeds: the full pipeline runs" 0 "$RC"
assert_contains "it names the pipeline left to cancel by hand" "could not cancel pipeline 100" "$OUT"

protects "usage errors reach no GitLab call"
for argument in '' '!7' '7/merge'; do
  new_case
  run "$argument"
  assert_eq "'${argument}' exits 64" 64 "$RC"
  assert_eq "'${argument}' calls nothing" "" "$(cat "${CASE}/calls.log")"
done

# The script only helps where the documents send their reader to it. A
# procedure that starts the pipeline directly leaves the draft's one behind.
protects "each document that says how to start the ready pipeline names the script"
for doc in CONTRIBUTING.md "${SKILL_DIR}/SKILL.md" .agents/skills/mr-review-round/SKILL.md; do
  assert_contains "${doc} names the script" "start-ready-pipeline.sh" "$(cat "${REPO_ROOT}/${doc}")"
  assert_not_contains "${doc} does not start the pipeline directly" \
    "glab api --method POST projects/onetimesecret%2Fonetimesecret/merge_requests/<iid>/pipelines" "$(cat "${REPO_ROOT}/${doc}")"
done
# The script finds a draft's pipeline by this job name.
assert_contains ".gitlab-ci.yml has the job the script looks for" "
draft-gate:
" "$(cat "${REPO_ROOT}/.gitlab-ci.yml")"

finish

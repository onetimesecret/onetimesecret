#!/usr/bin/env bash
#
# tools/testsuite/start-ready-pipeline-test.sh
#
# Covers .agents/skills/merge/start-ready-pipeline.sh, which starts the full
# pipeline of a merge request that was marked ready, unless it has one, and
# cancels the one its draft left behind.
#
# WHAT THIS PROTECTS
#
# GitLab does not auto-cancel a pipeline when the newer one tests the same
# commit, so the draft's lint and build jobs keep their place in the runner
# queue and run a second time beside the full pipeline. The script cancels
# them. A wrong cancellation costs more than a missed one: the pipeline that
# auto-merge waits for must never be cancelled. Only the draft-gate job tells
# the two apart, so most cases below are pipelines that must be left alone.
# A second full pipeline costs more runner time than the draft's one, so a
# full pipeline that someone already started is used, not repeated.
#
# glab is a stub on PATH. It logs each call and answers from the files
# mr.json, created.json, pipelines.json, jobs-<id>.json and commit-<sha>.json
# of the case; a missing file makes the call fail. glab 1.36 prints GitLab's
# error body and exits 0 for an HTTP error, so the failure cases run with
# exit status 0 and with 1.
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
answer() { # <file>
  if [ -e "$GLAB_CASE/$1" ]; then
    cat "$GLAB_CASE/$1"
  else
    echo '{"message":"404 Not found"}'
    echo 'glab: 404 Not found (HTTP 404)' >&2
    exit "${GLAB_ERROR_STATUS:-0}"
  fi
}
printf '%s %s\n' "$method" "$path" >> "$GLAB_CASE/calls.log"
case "$method $path" in
  'GET merge_requests/7') answer mr.json ;;
  'POST merge_requests/7/pipelines') answer created.json ;;
  'GET merge_requests/7/pipelines'*) answer pipelines.json ;;
  'GET pipelines/'*'/jobs'*)
    id="${path#pipelines/}"
    answer "jobs-${id%%/*}.json"
    ;;
  'GET repository/commits/'*) answer "commit-${path##*/}.json" ;;
  'POST pipelines/'*'/cancel')
    id="${path#pipelines/}"
    answer "cancelled-${id%%/*}.json"
    ;;
  *) echo "glab stub: unexpected call: $method $path" >&2; exit 99 ;;
esac
STUB
chmod +x "${WORK}/stubs/glab"

LINT_AND_BUILD='{"name":"rubocop","status":"success"},{"name":"image-build","status":"pending"}'
FULL='[{"name":"rubocop","status":"success"},{"name":"smoke-lane","status":"pending"}]'

# A ready merge request at commit `head`, whose draft left pipeline 100
# pending. A new pipeline is 200. Pipelines test the merge commit `merged`,
# except where a case says otherwise. Each case changes what differs.
new_case() {
  rm -rf "$CASE"
  mkdir -p "$CASE"
  echo '{"iid":7,"sha":"head","state":"opened","draft":false}' > "${CASE}/mr.json"
  echo '{"id":200,"status":"created","web_url":"https://gitlab.example/pipelines/200"}' > "${CASE}/created.json"
  pipelines '100 pending'
  echo '{"id":"merged","parent_ids":["base","head"]}' > "${CASE}/commit-merged.json"
  echo '{"id":"stale","parent_ids":["base","older"]}' > "${CASE}/commit-stale.json"
  echo '{"id":"head","parent_ids":["older"]}' > "${CASE}/commit-head.json"
  echo "$FULL" > "${CASE}/jobs-200.json"
  echo "[${LINT_AND_BUILD},{\"name\":\"draft-gate\",\"status\":\"manual\"}]" > "${CASE}/jobs-100.json"
  echo '{"id":100,"status":"canceled"}' > "${CASE}/cancelled-100.json"
}
pipelines() { # <"id status [commit] [source]">...
  printf '%s\n' "$@" | jq -Rn '[inputs | split(" ") | {id: (.[0] | tonumber), status: .[1],
    sha: (.[2] // "merged"), source: (.[3] // "merge_request_event")}]' > "${CASE}/pipelines.json"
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
  pipelines "100 ${status}"
  run 7
  assert_eq "a draft's ${status} pipeline is cancelled" 100 "$CANCELLED"
done

protects "a full pipeline that someone already started is used, and the draft's one is still cancelled"
for status in created waiting_for_resource preparing pending running success; do
  new_case
  pipelines "200 ${status}" '100 pending'
  run 7
  assert_eq "beside a ${status} full pipeline: none started, the draft's cancelled" "0 0 100" "$RC $STARTED $CANCELLED"
done
assert_contains "it says which pipeline it uses" "already has a full pipeline: 200" "$OUT"
new_case
pipelines '200 running head' '100 pending'
run 7
assert_eq "a full pipeline on the source commit itself counts" "0 100" "$STARTED $CANCELLED"
new_case
pipelines '200 running' '100 manual'
run 7
assert_eq "with nothing left to do, it starts and cancels nothing" "0 0 " "$RC $STARTED $CANCELLED"

protects "a pipeline that does not cover the merge request's commit is no reason to skip the full one"
for status in failed canceled skipped manual; do
  new_case
  pipelines "200 ${status}" '100 pending'
  run 7
  assert_eq "a ${status} pipeline: a new one is started" "1 100" "$STARTED $CANCELLED"
done
new_case
pipelines '200 success stale' '100 pending'
run 7
assert_eq "a full pipeline of an older commit: a new one is started" "1 100" "$STARTED $CANCELLED"
new_case
pipelines '200 success head external' '100 pending'
run 7
assert_eq "an outside service's pipeline: a new one is started" "1 100" "$STARTED $CANCELLED"
new_case
pipelines '200 running' '100 pending'
echo '[]' > "${CASE}/jobs-200.json"
run 7
assert_eq "a pipeline with no jobs yet: a new one is started" "1 100" "$STARTED $CANCELLED"

protects "a pipeline that a merge can rely on is never cancelled"
new_case
pipelines '101 running stale' '100 pending'
echo "$FULL" > "${CASE}/jobs-101.json"
run 7
assert_eq "an older commit's full pipeline is left alone" 100 "$CANCELLED"
new_case
echo "$FULL" > "${CASE}/jobs-100.json"
run 7
assert_eq "a ci:full draft's pipeline is used and left alone" "0 0 " "$RC $STARTED $CANCELLED"
for GLAB_ERROR_STATUS in 0 1; do
  export GLAB_ERROR_STATUS
  new_case
  rm "${CASE}/jobs-100.json"
  run 7
  assert_eq "a pipeline whose jobs cannot be read is left alone and does not count as full (glab exits ${GLAB_ERROR_STATUS})" \
    "0 1 " "$RC $STARTED $CANCELLED"
done
new_case
pipelines '100 manual' '99 success' '98 canceled' '97 failed'
echo "[${LINT_AND_BUILD},{\"name\":\"draft-gate\",\"status\":\"manual\"}]" > "${CASE}/jobs-99.json"
run 7
assert_eq "a draft's pipeline with nothing queued or running is left alone" "" "$CANCELLED"

protects "nothing is cancelled unless the full pipeline exists"
for GLAB_ERROR_STATUS in 0 1; do
  for missing in mr.json pipelines.json created.json; do
    new_case
    rm "${CASE}/${missing}"
    run 7
    assert_eq "no ${missing} from GitLab: it fails (glab exits ${GLAB_ERROR_STATUS})" no "$([ "$RC" -eq 0 ] || echo no)"
    assert_eq "no ${missing} from GitLab: it cancels nothing" "" "$CANCELLED"
    assert_not_contains "no ${missing} from GitLab: it reports no start" "started " "$OUT"
  done
done
new_case
echo '{"iid":7,"sha":"head","state":"opened","draft":true}' > "${CASE}/mr.json"
run 7
assert_eq "a draft is refused: nothing started or cancelled" "1 0 " "$RC $STARTED $CANCELLED"
new_case
echo '{"iid":7,"sha":"head","state":"merged","draft":false}' > "${CASE}/mr.json"
run 7
assert_eq "a merged merge request is refused" "1 0 " "$RC $STARTED $CANCELLED"

protects "a failed cancellation costs runner time, not the merge, and is not reported as done"
for GLAB_ERROR_STATUS in 0 1; do
  new_case
  rm "${CASE}/cancelled-100.json"
  run 7
  assert_eq "the script still succeeds: the full pipeline runs (glab exits ${GLAB_ERROR_STATUS})" 0 "$RC"
  assert_contains "it names the pipeline left to cancel by hand" "could not cancel pipeline 100" "$OUT"
  assert_not_contains "it does not say that it cancelled it" "cancelled the draft" "$OUT"
done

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

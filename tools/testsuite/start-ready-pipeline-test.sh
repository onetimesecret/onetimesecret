#!/usr/bin/env bash
#
# tools/testsuite/start-ready-pipeline-test.sh
#
# Covers .agents/skills/merge/start-ready-pipeline.sh, which starts the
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
#
# A second full pipeline costs more runner time than the draft's one, so one
# that someone already started is used, not repeated. It counts only if it
# was created since the merge request became ready, got its target branch and
# got each label that the CI rules read: GitLab reads all three when it
# creates a pipeline, and the jobs of an earlier one do not show what is
# missing from it.
#
# glab is a stub on PATH. It logs each call and answers from the files of the
# case: mr.json (mr-again.json from the second read on), notes.json,
# label-events.json, pipelines.json, jobs-<id>.json, commit-<sha>.json,
# created.json and cancelled-<id>.json. A missing file makes the call fail.
# <name>-page2.json is a second page, which only a call with --paginate gets.
# glab 1.36 prints GitLab's error body and exits 0 for an HTTP error, so the
# failure cases run with exit status 0 and with 1.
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
paginate=no
[ "$1" = api ]
shift
if [ "$1" = --method ]; then
  method="$2"
  shift 2
elif [ "$1" = --paginate ]; then
  paginate=yes
  shift
fi
path="${1#projects/onetimesecret%2Fonetimesecret/}"
answer() { # <file>
  if [ -e "$GLAB_CASE/$1" ]; then
    cat "$GLAB_CASE/$1"
    if [ "$paginate" = yes ] && [ -e "$GLAB_CASE/${1%.json}-page2.json" ]; then
      cat "$GLAB_CASE/${1%.json}-page2.json"
    fi
  else
    echo '{"message":"404 Not found"}'
    echo 'glab: 404 Not found (HTTP 404)' >&2
    exit "${GLAB_ERROR_STATUS:-0}"
  fi
}
printf '%s %s\n' "$method" "$path" >> "$GLAB_CASE/calls.log"
case "$method $path" in
  'GET merge_requests/7')
    if [ "$(grep -c '^GET merge_requests/7$' "$GLAB_CASE/calls.log")" -eq 1 ]; then
      answer mr.json
    else
      answer mr-again.json
    fi
    ;;
  'GET merge_requests/7/notes'*) answer notes.json ;;
  'GET merge_requests/7/resource_label_events'*) answer label-events.json ;;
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
READY='marked this merge request as **ready**'

# A merge request at commit `head`, opened as a draft at 10:00 and marked
# ready at 12:00. Its draft left pipeline 100 pending, created at 11:00. A
# pipeline started since is 200, created at 13:00. Pipelines test the merge
# commit `merged`, except where a case says otherwise. Each case changes what
# differs. The person's comment that quotes GitLab's note is no such note.
new_case() {
  rm -rf "$CASE"
  mkdir -p "$CASE"
  mr head opened false > "${CASE}/mr.json"
  mr head opened false > "${CASE}/mr-again.json"
  notes "person 15:00 ${READY}" 'system 14:30 changed the description' "system 12:00 ${READY}" > "${CASE}/notes.json"
  echo '{"id":200,"status":"created","web_url":"https://gitlab.example/pipelines/200"}' > "${CASE}/created.json"
  pipelines '100 pending'
  echo '{"id":"merged","parent_ids":["base","head"]}' > "${CASE}/commit-merged.json"
  echo '{"id":"stale","parent_ids":["base","older"]}' > "${CASE}/commit-stale.json"
  echo '{"id":"head","parent_ids":["older"]}' > "${CASE}/commit-head.json"
  echo "$FULL" > "${CASE}/jobs-200.json"
  echo "[${LINT_AND_BUILD},{\"name\":\"draft-gate\",\"status\":\"manual\"}]" > "${CASE}/jobs-100.json"
  echo '{"id":100,"status":"canceled"}' > "${CASE}/cancelled-100.json"
}
mr() { # <commit> <state> <draft> [label]...
  jq -cn --arg sha "$1" --arg state "$2" --argjson draft "$3" '{iid: 7, $sha, $state, $draft,
    labels: $ARGS.positional, created_at: "2026-12-01T10:00:00.000Z"}' --args "${@:4}"
}
notes() { # <"system|person HH:MM text">...
  printf '%s\n' "$@" | jq -Rn '[inputs | split(" ") | {system: (.[0] == "system"),
    created_at: "2026-12-01T\(.[1]):00.000Z", body: (.[2:] | join(" "))}]'
}
label_events() { # <"add|remove label HH:MM">...
  printf '%s\n' "$@" | jq -Rn '[inputs | split(" ") | {action: .[0], label: {name: .[1]},
    created_at: "2026-12-01T\(.[2]):00.000Z"}]'
}
pipelines() { # <"id status [commit] [source]">...
  printf '%s\n' "$@" | jq -Rn '[inputs | split(" ") | {id: (.[0] | tonumber), status: .[1],
    sha: (.[2] // "merged"), source: (.[3] // "merge_request_event")}
    | .created_at = "2026-12-01T\(if .id < 200 then "11" else "13" end):00:00.000Z"]' > "${CASE}/pipelines.json"
}
run() { # [argument...]: sets OUT, RC, CANCELLED and STARTED
  OUT="$(PATH="${WORK}/stubs:${PATH}" GLAB_CASE="$CASE" bash "$SCRIPT" "$@" 2>&1)"
  RC=$?
  touch "${CASE}/calls.log"
  CANCELLED="$(sed -n 's|^POST pipelines/\(.*\)/cancel$|\1|p' "${CASE}/calls.log")"
  STARTED="$(grep -c '^POST merge_requests/7/pipelines$' "${CASE}/calls.log")"
}
stopped() { # "stopped", if the last run failed and says that it changed nothing
  case "$RC $OUT" in
    0\ *) echo "exit 0" ;;
    *"Nothing was started or cancelled."*) echo stopped ;;
    *) echo "exit ${RC}, without the message" ;;
  esac
}

protects "marking a merge request ready leaves one pipeline in the runner queue, the full one"
new_case
run 7
assert_eq "it succeeds" 0 "$RC"
assert_eq "it starts one pipeline" 1 "$STARTED"
assert_eq "it cancels the draft's pipeline" 100 "$CANCELLED"
assert_contains "it prints the new pipeline's address" "https://gitlab.example/pipelines/200" "$OUT"
# GitLab answers a cancel call with 200 whatever became of the pipeline.
assert_contains "it says what it asked for" "asked GitLab to cancel the draft's pipeline 100" "$OUT"
assert_not_contains "it does not say that the pipeline is cancelled" "cancelled" "$OUT"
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
assert_contains "it says which pipeline it uses" "already has its ready pipeline: 200" "$OUT"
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

# None of these has a draft-gate job, so its jobs do not tell it from the
# ready pipeline: a ci:full draft's run (no smoke-lane), a draft's run while
# merge trains are on, and a draft's run for a target branch whose CI has no
# draft-gate.
protects "a pipeline from before the merge request became ready is not its ready pipeline"
for status in running success; do
  new_case
  pipelines "100 ${status}"
  echo "$FULL" > "${CASE}/jobs-100.json"
  run 7
  assert_eq "a draft's ${status} pipeline with no draft-gate: a new one is started, it is left alone" "0 1 " "$RC $STARTED $CANCELLED"
done
new_case
pipelines '100 running'
echo "$FULL" > "${CASE}/jobs-100.json"
run 7
assert_contains "it names the pipeline that still takes runners" "left pipeline 100 alone" "$OUT"
new_case
pipelines '200 running'
notes "system 14:00 ${READY}" 'system 13:30 marked this merge request as **draft**' "system 12:00 ${READY}" > "${CASE}/notes.json"
run 7
assert_eq "marked ready twice: a pipeline from before the last time does not count" "0 1 " "$RC $STARTED $CANCELLED"
new_case
pipelines '100 success'
echo "$FULL" > "${CASE}/jobs-100.json"
notes 'system 14:30 changed the description' > "${CASE}/notes.json"
notes "system 12:00 ${READY}" > "${CASE}/notes-page2.json"
run 7
assert_eq "the note is on the second page of notes: it still counts" "0 1 " "$RC $STARTED $CANCELLED"
new_case
pipelines '200 running'
notes 'system 14:30 changed the description' > "${CASE}/notes.json"
run 7
assert_eq "opened ready, so without a note: its pipeline is used" "0 0 " "$RC $STARTED $CANCELLED"

# GitLab's two notes about it: someone changed the branch, or the branch was
# merged and deleted. GitLab starts a pipeline after the first only.
protects "a pipeline into another target branch ran that branch's CI rules and other changed paths"
# shellcheck disable=SC2016 # GitLab writes the branch names in backquotes
for note in 'changed target branch from `other` to `develop`' \
  'deleted the `other` branch. This merge request now targets the `develop` branch'; do
  new_case
  pipelines '200 running'
  notes "system 14:00 ${note}" "system 12:00 ${READY}" > "${CASE}/notes.json"
  run 7
  assert_eq "a pipeline from before '${note%% *} ...': a new one is started" "0 1 " "$RC $STARTED $CANCELLED"
done

# ci:full adds the test and e2e jobs while merge trains are on, and ci:auth
# the auth ones that the changed paths do not select.
protects "a label takes effect from the next pipeline, so an earlier one does not have its jobs"
new_case
pipelines '200 success'
mr head opened false ci:full > "${CASE}/mr.json"
label_events 'add ci:full 12:30' 'remove ci:full 13:20' > "${CASE}/label-events.json"
label_events 'add ci:full 14:00' > "${CASE}/label-events-page2.json"
run 7
assert_eq "label last added after the pipeline: a new one is started" "0 1 " "$RC $STARTED $CANCELLED"
new_case
pipelines '200 success'
mr head opened false ci:full > "${CASE}/mr.json"
label_events 'add ci:full 12:30' 'add greptile-review 14:00' > "${CASE}/label-events.json"
run 7
assert_eq "label added before the pipeline: it is used" "0 0 " "$RC $STARTED $CANCELLED"
new_case
pipelines '200 success'
mr head opened false ci:full ci:auth > "${CASE}/mr.json"
label_events 'add ci:full 12:30' 'add ci:auth 14:00' > "${CASE}/label-events.json"
run 7
assert_eq "one label added before the pipeline and one after: a new one is started" "0 1 " "$RC $STARTED $CANCELLED"
# A condition on a label in a form this does not read ends up in the
# comparison as it is written, and fails it too.
assert_eq "the script knows each label that the CI rules read" \
  "$(grep -ohE 'CI_MERGE_REQUEST_LABELS *[!=][=~] *(/[^/]*/|"[^"]*")' "${REPO_ROOT}/.gitlab-ci.yml" "${REPO_ROOT}"/.gitlab/ci/*.yml |
    sed -E 's/^[^"/]*.//; s/.$//; s/\(\^\|,\)//; s/\(,\|\$\)//' | sort -u)" \
  "$(sed -n "s/^ci_labels='\(.*\)'\$/\1/p" "$SCRIPT" | jq -r '.[]' | sort)"

# Each file below is read in this case: the older commit's pipeline makes the
# script look for its commit, find no ready pipeline and go on to start one.
protects "a read that failed does not show that there is no ready pipeline, so it starts no second one"
unread_case() {
  new_case
  pipelines '200 running stale' '100 pending'
  mr head opened false ci:full > "${CASE}/mr.json"
  label_events 'add ci:full 11:30' > "${CASE}/label-events.json"
}
unread_case
run 7
assert_eq "with every read answered, it starts one" "0 1 100" "$RC $STARTED $CANCELLED"
for GLAB_ERROR_STATUS in 0 1; do
  export GLAB_ERROR_STATUS
  for missing in mr.json notes.json label-events.json pipelines.json jobs-200.json commit-stale.json jobs-100.json mr-again.json; do
    unread_case
    rm "${CASE}/${missing}"
    run 7
    assert_eq "no ${missing} from GitLab: it stops (glab exits ${GLAB_ERROR_STATUS})" "stopped 0 " "$(stopped) $STARTED $CANCELLED"
  done
done
unread_case
echo '{"message":"500 Internal Server Error"}' > "${CASE}/notes-page2.json"
run 7
assert_eq "an error in place of the second page of notes: it stops" "stopped 0 " "$(stopped) $STARTED $CANCELLED"
unread_case
mr head opened false ci:full ci:auth > "${CASE}/mr.json"
run 7
assert_eq "a label is there but not when it was added: it stops" "stopped 0 " "$(stopped) $STARTED $CANCELLED"
unread_case
notes 'system 11:30 marked this merge request as **draft**' > "${CASE}/notes.json"
run 7
assert_eq "it was a draft, but no note says when that ended: it stops" "stopped 0 " "$(stopped) $STARTED $CANCELLED"
new_case
pipelines '200 created' '100 pending'
echo '[]' > "${CASE}/jobs-200.json"
run 7
assert_eq "a pipeline that shows no jobs yet: it stops" "stopped 0 " "$(stopped) $STARTED $CANCELLED"

protects "a push starts its own pipeline, so one that arrives while the script reads gets no second one"
for change in 'newer opened false' 'head opened true' 'head merged false'; do
  new_case
  # shellcheck disable=SC2086 # three arguments
  mr $change > "${CASE}/mr-again.json"
  run 7
  assert_eq "just before the start the merge request is '${change}': it stops" "stopped 0 " "$(stopped) $STARTED $CANCELLED"
done
assert_contains "it says what to do" "Run the script again" "$OUT"

protects "a pipeline that a merge can rely on is never cancelled"
new_case
pipelines '101 running stale' '100 pending'
echo "$FULL" > "${CASE}/jobs-101.json"
run 7
assert_eq "an older commit's full pipeline is left alone" 100 "$CANCELLED"
new_case
pipelines '100 manual' '99 success' '98 canceled' '97 failed'
echo "[${LINT_AND_BUILD},{\"name\":\"draft-gate\",\"status\":\"manual\"}]" > "${CASE}/jobs-99.json"
run 7
assert_eq "a draft's pipeline with nothing queued or running is left alone" "" "$CANCELLED"

protects "nothing is cancelled unless the full pipeline exists"
for GLAB_ERROR_STATUS in 0 1; do
  new_case
  rm "${CASE}/created.json"
  run 7
  assert_eq "GitLab creates no pipeline: it fails (glab exits ${GLAB_ERROR_STATUS})" no "$([ "$RC" -eq 0 ] || echo no)"
  assert_eq "GitLab creates no pipeline: it cancels nothing" "" "$CANCELLED"
  assert_not_contains "GitLab creates no pipeline: it reports no start" "started " "$OUT"
done
new_case
mr head opened true > "${CASE}/mr.json"
run 7
assert_eq "a draft is refused: nothing started or cancelled" "1 0 " "$RC $STARTED $CANCELLED"
new_case
mr head merged false > "${CASE}/mr.json"
run 7
assert_eq "a merged merge request is refused" "1 0 " "$RC $STARTED $CANCELLED"

protects "a failed cancellation costs runner time, not the merge, and is not reported as done"
for GLAB_ERROR_STATUS in 0 1; do
  new_case
  rm "${CASE}/cancelled-100.json"
  run 7
  assert_eq "the script still succeeds: the full pipeline runs (glab exits ${GLAB_ERROR_STATUS})" 0 "$RC"
  assert_contains "it names the pipeline left to cancel by hand" "could not cancel pipeline 100" "$OUT"
  assert_not_contains "it does not say that it asked for that" "asked GitLab" "$OUT"
done

protects "usage errors reach no GitLab call"
for argument in '' '!7' '7/merge'; do
  new_case
  run "$argument"
  assert_eq "'${argument}' exits 64" 64 "$RC"
  assert_eq "'${argument}' calls nothing" "" "$(cat "${CASE}/calls.log")"
done

protects "without jq it cannot read any answer, and says so"
new_case
OUT="$(PATH="${WORK}/stubs" GLAB_CASE="$CASE" "$BASH" "$SCRIPT" 7 2>&1)"
RC=$?
assert_eq "it stops" stopped "$(stopped)"
assert_contains "it names jq" "jq is not installed" "$OUT"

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

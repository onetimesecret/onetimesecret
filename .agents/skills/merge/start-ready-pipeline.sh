#!/usr/bin/env bash
#
# .agents/skills/merge/start-ready-pipeline.sh <merge request number>
#
# Leaves a merge request that was marked ready with its ready pipeline:
# starts it unless it is already there, then cancels the one the draft left
# behind. It can be run again, and after a pipeline was started by hand.
# Needs glab, signed in, and jq.
#
# GitLab's auto-cancel leaves the draft's pipeline running: it skips a
# pipeline on the same commit as the new one, and marking a merge request
# ready changes no commit. The draft's lint and build jobs then take runners
# for a second run of what the ready pipeline also runs. No CI setting
# changes that, and a job cannot do it: CI_JOB_TOKEN may not cancel a
# pipeline.
#
# The ready pipeline is one on the merge request's head that was created
# since the last of these: it became ready, its target branch changed, it got
# a label that the CI rules read. GitLab reads all three when it creates a
# pipeline, and the jobs of an earlier one do not show that some are missing.
#
# The CI rules (.gitlab/ci/rules.yml) on the commit it tests select its jobs.
# In a merge request into develop that is the full set while merge trains are
# off. While trains are on, and by main's rules, the test and e2e jobs are in
# it only with the ci:full label.
#
# Only a pipeline that has the draft-gate job (.gitlab-ci.yml) is cancelled.
# The job is in the pipelines a merge can never rely on and in no other. A
# draft's pipeline has none if the draft had the ci:full label, if merge
# trains were on, or if the target branch's CI has no such job. The script
# leaves that one alone and names it.
#
# If a read fails, the script stops before it starts or cancels anything.
#
# tools/testsuite/start-ready-pipeline-test.sh covers it.

set -euo pipefail

iid="${1:-}"
if ! [[ "$iid" =~ ^[0-9]+$ ]]; then
  echo "usage: start-ready-pipeline.sh <merge request number>" >&2
  exit 64
fi

stop() { # <reason>
  echo "$1 Nothing was started or cancelled." >&2
  exit 1
}

command -v jq > /dev/null || stop "jq is not installed, and this script needs it."

# glab may exit 0 when GitLab refuses a call (1.36 does) and print GitLab's
# error body in place of the answer. Each answer is therefore checked for
# what it should contain.
project='projects/onetimesecret%2Fonetimesecret'

# read_one <path> <jq condition>: prints an answer that meets the condition.
read_one() {
  local answer
  if ! answer="$(glab api "${project}/$1" < /dev/null)" ||
    ! jq -e "$2" <<< "$answer" > /dev/null 2>&1; then
    stop "Could not read $1 from GitLab. Run the script again."
  fi
  printf '%s\n' "$answer"
}

# read_all <path>: prints a list. glab prints one array for each page. A
# page can be short without being the last one, so glab finds the end.
read_all() {
  local pages
  if ! pages="$(glab api --paginate "${project}/$1?per_page=100" < /dev/null)" ||
    ! jq -ces 'select(length > 0 and all(.[]; type == "array")) | add' <<< "$pages" 2> /dev/null; then
    stop "Could not read $1 from GitLab. Run the script again."
  fi
}

# The labels that a condition in .gitlab-ci.yml or .gitlab/ci/ reads, as JSON.
# The test compares the list with those files.
ci_labels='["ci:full", "ci:auth"]'

# GitLab gives each time in UTC with three decimals, so times compare as
# text. A time in another format is an error.
# shellcheck disable=SC2016 # $ is jq's
utc='def utc: if type == "string" and test("^[0-9-]{10}T[0-9:]{8}[.][0-9]{3}Z$") then . else error("not a UTC time: \(.)") end;'

merge_request_answer='(.sha | type) == "string" and (.state | type) == "string"
  and (.draft | type) == "boolean" and (.labels | type) == "array"'
merge_request="$(read_one "merge_requests/${iid}" "$merge_request_answer")"
open_and_ready='.state == "opened" and .draft == false'
jq -e "$open_and_ready" <<< "$merge_request" > /dev/null ||
  stop "!${iid} is not open and ready: mark it ready first."
head="$(jq -r '.sha' <<< "$merge_request")"

# When it became ready and got its target branch, from GitLab's last note about
# each. Without a note, that was when it was opened. GitLab writes no note for
# one opened as a draft, only for one marked as a draft later. The target
# branch changes when someone selects another, or when it is merged and
# deleted.
notes="$(read_all "merge_requests/${iid}/notes")"
since="$(jq -r --argjson opened "$(jq '.created_at' <<< "$merge_request")" "$utc"'
  def last_note(like): [.[] | select(.system == true and (.body | test(like))) | .created_at | utc] | max;
  last_note("^marked this merge request as [*]{2}ready[*]{2}$") as $ready
  | last_note("^marked this merge request as [*]{2}draft[*]{2}") as $draft
  | last_note("^(changed target branch from |deleted the .* branch[.] This merge request now targets )") as $target
  | if $draft > $ready then error("marked as a draft, and no note since that it is ready") else . end
  | [$ready // ($opened | utc), $target] | max' <<< "$notes")" ||
  stop "Could not tell when !${iid} became ready."
labels="$(jq -c --argjson read "$ci_labels" '.labels - (.labels - $read)' <<< "$merge_request")"
if [ "$labels" != '[]' ]; then
  events="$(read_all "merge_requests/${iid}/resource_label_events")"
  since="$(jq -r --arg since "$since" --argjson labels "$labels" "$utc"'
    [$labels[] as $name
      | [.[] | select(.action == "add" and .label.name == $name) | .created_at | utc]
      | max // error("no event for \($name)")]
    | . + [$since] | max' <<< "$events")" ||
    stop "Could not tell when !${iid} got its labels: ${labels}."
fi

# tests_head <pipeline commit>: whether that commit is the merge request's
# head, or the merge of it into the target that GitLab tests.
tests_head() {
  [ "$1" = "$head" ] && return 0
  local commit
  # Called in a condition, where a failed command does not end the script.
  commit="$(read_one "repository/commits/$1" '(.parent_ids | type) == "array"')" || exit 1
  jq -e --arg head "$head" 'any(.parent_ids[]; . == $head)' <<< "$commit" > /dev/null
}

# Only pipelines that are queued, running or passed matter, and of those that
# passed, only one that can be the ready pipeline. A `manual` one has no job
# queued or running. Pipelines of outside services have another source.
pipelines="$(read_all "merge_requests/${iid}/pipelines")"
candidates="$(jq -r --arg since "$since" "$utc"'
  .[] | select(.source == "merge_request_event")
      | select(.status | IN("created", "waiting_for_resource", "preparing", "pending", "running", "success"))
      | (if (.created_at | utc) >= $since then "since" else "before" end) as $created
      | select(.status != "success" or $created == "since")
      | "\(.id) \(.status) \(.sha) \($created)"' <<< "$pipelines")" ||
  stop "Could not read the pipelines of !${iid}."
ready=''
drafts=''
others=''
while read -r id status sha created; do
  [ -n "$id" ] || continue
  jobs="$(read_all "pipelines/${id}/jobs")"
  [ "$jobs" != '[]' ] || stop "Pipeline ${id} shows no jobs yet. Run the script again."
  if jq -e 'any(.[]; .name == "draft-gate")' <<< "$jobs" > /dev/null; then
    [ "$status" = success ] || drafts="${drafts} ${id}"
  elif [ "$created" = since ] && [ -z "$ready" ] && tests_head "$sha"; then
    ready="$id"
  elif [ "$status" != success ]; then
    others="${others} ${id}"
  fi
done <<< "$candidates"

# The ready pipeline first: if GitLab does not create it, nothing is cancelled.
if [ -n "$ready" ]; then
  echo "!${iid} already has its ready pipeline: ${ready}"
else
  # A push since the first read has started its own pipeline.
  latest="$(read_one "merge_requests/${iid}" "$merge_request_answer")"
  jq -e --arg head "$head" '.sha == $head and '"$open_and_ready" <<< "$latest" > /dev/null ||
    stop "!${iid} changed while its pipelines were read. Run the script again."
  answer="$(glab api --method POST "${project}/merge_requests/${iid}/pipelines")"
  jq -er '"started \(.web_url // error("no pipeline in the answer"))"' <<< "$answer"
fi

# GitLab answers a cancel call with the pipeline, also when it did not cancel
# it, so the status it had then is printed.
for id in $drafts; do
  answer="$(glab api --method POST "${project}/pipelines/${id}/cancel")" || answer='{}'
  jq -er --argjson id "$id" 'select(.id == $id)
    | "asked GitLab to cancel the draft'\''s pipeline \(.id) (its status then: \(.status))"' <<< "$answer" ||
    echo "could not cancel pipeline ${id}: cancel it on the merge request's Pipelines tab" >&2
done
for id in $others; do
  echo "left pipeline ${id} alone: it was queued or running too, but has no draft-gate job, so it can be a full run"
done

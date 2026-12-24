#!/usr/bin/env bash
#
# .agents/skills/merge/start-ready-pipeline.sh <merge request number>
#
# Leaves a merge request that was marked ready with one pipeline, the full
# one: starts it unless it is already there, then cancels the one the draft
# left behind. It can be run again, and after a pipeline was started by
# hand. Needs glab, signed in, and jq.
#
# GitLab's auto-cancel leaves the draft's pipeline running: it skips a
# pipeline on the same commit as the new one, and marking a merge request
# ready changes no commit. The draft's lint and build jobs then take runners
# for a second run of what the full pipeline also runs. No CI setting
# changes that, and a job cannot do it: CI_JOB_TOKEN may not cancel a
# pipeline.
#
# The draft-gate job (.gitlab-ci.yml) tells the two apart. It is in the
# pipelines a merge can never rely on and in no other, so only a pipeline
# that has it is cancelled. A full run is left alone, also that of a draft
# with the ci:full label. While merge trains are on, no pipeline has the
# job: nothing is cancelled, and a draft's pipeline counts as the full one,
# because the train runs the full set.
#
# tools/testsuite/start-ready-pipeline-test.sh covers it.

set -euo pipefail

iid="${1:-}"
if ! [[ "$iid" =~ ^[0-9]+$ ]]; then
  echo "usage: start-ready-pipeline.sh <merge request number>" >&2
  exit 64
fi
# glab may exit 0 when GitLab refuses a call (1.36 does) and print GitLab's
# error body in place of the answer. Each answer is therefore checked for
# what it should contain.
project='projects/onetimesecret%2Fonetimesecret'

merge_request="$(glab api "${project}/merge_requests/${iid}")"
if ! jq -e '.state == "opened" and (.draft | not)' <<< "$merge_request" > /dev/null; then
  echo "!${iid} is not open and ready: mark it ready first. Nothing was started." >&2
  exit 1
fi
head="$(jq -er '.sha' <<< "$merge_request")"

# tests_head <pipeline commit>: whether that commit is the merge request's
# head, or the merge of it into the target that GitLab tests.
tests_head() {
  [ "$1" = "$head" ] && return 0
  local commit
  commit="$(glab api "${project}/repository/commits/$1")" || return 1
  jq -e --arg head "$head" '.parent_ids | index($head) != null' <<< "$commit" > /dev/null 2>&1
}

# Only pipelines that are queued, running or passed matter. A `manual` one
# has no job queued or running. Pipelines of outside services have another
# source.
pipelines="$(glab api "${project}/merge_requests/${iid}/pipelines?per_page=100")"
candidates="$(jq -r '
  .[] | select(.source == "merge_request_event")
      | select(.status | IN("created", "waiting_for_resource", "preparing", "pending", "running", "success"))
      | "\(.id) \(.status) \(.sha)"' <<< "$pipelines")"
full=''
drafts=''
while read -r id status sha; do
  [ -n "$id" ] || continue
  jobs="$(glab api "${project}/pipelines/${id}/jobs?per_page=100" < /dev/null)" || continue
  jq -e 'type == "array" and length > 0' <<< "$jobs" > /dev/null || continue
  if jq -e 'any(.[]; .name == "draft-gate")' <<< "$jobs" > /dev/null; then
    [ "$status" = success ] || drafts="${drafts} ${id}"
  elif [ -z "$full" ] && tests_head "$sha" < /dev/null; then
    full="$id"
  fi
done <<< "$candidates"

# The full pipeline first: if GitLab does not create it, nothing is cancelled.
if [ -n "$full" ]; then
  echo "!${iid} already has a full pipeline: ${full}"
else
  created="$(glab api --method POST "${project}/merge_requests/${iid}/pipelines")"
  jq -er '"started \(.web_url // error("no pipeline in the answer"))"' <<< "$created"
fi

for id in $drafts; do
  answer="$(glab api --method POST "${project}/pipelines/${id}/cancel")" || answer='{}'
  if jq -e --argjson id "$id" '.id == $id' <<< "$answer" > /dev/null; then
    echo "cancelled the draft's pipeline ${id}"
  else
    echo "could not cancel pipeline ${id}: cancel it on the merge request's Pipelines tab" >&2
  fi
done

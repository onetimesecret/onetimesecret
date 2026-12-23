#!/usr/bin/env bash
#
# .agents/skills/merge/start-ready-pipeline.sh <merge request number>
#
# Starts the full pipeline of a merge request that was marked ready, then
# cancels the one its draft left behind. Needs glab, signed in, and jq.
#
# GitLab's auto-cancel leaves the draft's pipeline running: it skips a
# pipeline on the same commit as the new one, and marking a merge request
# ready changes no commit. The draft's lint and build jobs then take runners
# for a second run of what the full pipeline also runs. No CI setting
# changes that, and a job cannot do it: CI_JOB_TOKEN may not cancel a
# pipeline.
#
# Only a pipeline with a draft-gate job (.gitlab-ci.yml) is cancelled. That
# job is in the pipelines a merge can never rely on and in no other, so a
# full run is left alone, also that of a draft with the ci:full label.
#
# tools/testsuite/start-ready-pipeline-test.sh covers it.

set -euo pipefail

iid="${1:-}"
if ! [[ "$iid" =~ ^[0-9]+$ ]]; then
  echo "usage: start-ready-pipeline.sh <merge request number>" >&2
  exit 64
fi
project='projects/onetimesecret%2Fonetimesecret'

merge_request="$(glab api "${project}/merge_requests/${iid}")"
if ! jq -e '.state == "opened" and (.draft | not)' <<< "$merge_request" > /dev/null; then
  echo "!${iid} is not open and ready: mark it ready first. Nothing was started." >&2
  exit 1
fi

# The new pipeline first: if GitLab does not create it, nothing is cancelled.
created="$(glab api --method POST "${project}/merge_requests/${iid}/pipelines")"
new_id="$(jq -er '.id' <<< "$created")"
jq -r '"started \(.web_url)"' <<< "$created"

# A `manual` pipeline has no job queued or running, so it is left as it is.
older="$(glab api "${project}/merge_requests/${iid}/pipelines?per_page=100" | jq -r --argjson new "$new_id" '
  .[] | select(.id < $new)
      | select(.status | IN("created", "waiting_for_resource", "preparing", "pending", "running"))
      | .id')"
for id in $older; do
  jobs="$(glab api "${project}/pipelines/${id}/jobs?per_page=100")" || jobs='[]'
  jq -e 'any(.[]; .name == "draft-gate")' <<< "$jobs" > /dev/null || continue
  if glab api --method POST "${project}/pipelines/${id}/cancel" > /dev/null; then
    echo "cancelled the draft's pipeline ${id}"
  else
    echo "could not cancel pipeline ${id}: cancel it on the merge request's Pipelines tab" >&2
  fi
done

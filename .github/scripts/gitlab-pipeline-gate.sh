#!/usr/bin/env bash
#
# .github/scripts/gitlab-pipeline-gate.sh
#
# The release gate of .github/workflows/build-and-publish-oci-images.yml. It
# exits 0 only when GitLab's pipeline for a release tag has succeeded.
#
# The tests run on GitLab (https://gitlab.com/onetimesecret/onetimesecret).
# GitHub is a push mirror that builds and publishes the images. A v* tag
# reaches GitHub through the mirror while GitLab's pipeline for that tag is
# still running, so this script waits for the pipeline and reports its result.
# A tag whose pipeline does not succeed publishes no image.
#
# The pipeline it accepts is the newest one that GitLab created for the push
# of this tag at this commit. Everything else ends in a non-zero exit: no such
# pipeline; a pipeline for another commit or another ref; one started by hand
# or by a schedule, which can run a smaller set of jobs; a failed, cancelled
# or skipped pipeline; a request that fails or returns something other than
# the expected JSON, for as long as it does; and the time limit.
#
# The verdict is read twice: the list request finds the pipeline, and a
# request for that one pipeline must agree on its project, ref, commit and
# source and say it is a tag pipeline. The list does not report the last.
#
# Environment:
#   GATE_REF                the tag name, for example v1.2.3 (required)
#   GATE_SHA                the tagged commit, 40 hex characters (required)
#   GITLAB_PROJECT_ID       the numeric GitLab project id (required)
#   GITLAB_API              default https://gitlab.com/api/v4
#   GATE_TIMEOUT_SECONDS    how long to wait for a pipeline to finish (5400)
#   GATE_APPEAR_SECONDS     how long to wait for the pipeline to exist (600)
#   GATE_INTERVAL_SECONDS   pause between requests (30)
#
# The waits count the pauses, not the clock: a limit of 600 with an interval
# of 30 is 21 requests. The job's own timeout-minutes bounds the clock.
#
# The project is public, so the pipelines API needs no token and none is sent.
#
# Exit status: 0 the pipeline succeeded; 1 it did not, or the wait ran out;
# 64 a required value is missing or malformed.
#
set -euo pipefail

GITLAB_API="${GITLAB_API:-https://gitlab.com/api/v4}"
GATE_TIMEOUT_SECONDS="${GATE_TIMEOUT_SECONDS:-5400}"
GATE_APPEAR_SECONDS="${GATE_APPEAR_SECONDS:-600}"
GATE_INTERVAL_SECONDS="${GATE_INTERVAL_SECONDS:-30}"

usage_error() {
  echo "::error::gitlab-pipeline-gate: $1"
  exit 64
}

[[ "${GATE_REF:-}" =~ ^v[0-9A-Za-z._-]+$ ]] \
  || usage_error "GATE_REF must be a v* tag name (got '${GATE_REF:-}')"
[[ "${GATE_SHA:-}" =~ ^[0-9a-f]{40}$ ]] \
  || usage_error "GATE_SHA must be a full commit id (got '${GATE_SHA:-}')"
[[ "${GITLAB_PROJECT_ID:-}" =~ ^[0-9]+$ ]] \
  || usage_error "GITLAB_PROJECT_ID must be a number (got '${GITLAB_PROJECT_ID:-}')"
[[ "$GITLAB_API" =~ ^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._/-]*)?$ ]] \
  || usage_error "GITLAB_API must be an https URL (got '${GITLAB_API}')"
for name in GATE_TIMEOUT_SECONDS GATE_APPEAR_SECONDS; do
  [[ "${!name}" =~ ^[0-9]+$ ]] || usage_error "${name} must be a whole number (got '${!name}')"
done
# Zero would make the loop below spin without ever reaching a limit.
[[ "$GATE_INTERVAL_SECONDS" =~ ^[1-9][0-9]*$ ]] \
  || usage_error "GATE_INTERVAL_SECONDS must be a whole number above zero (got '${GATE_INTERVAL_SECONDS}')"

pipelines_url="${GITLAB_API}/projects/${GITLAB_PROJECT_ID}/pipelines"

# The id of the newest pipeline for the push of this tag at this commit, or
# nothing when the list has none. Fails when the request fails or the response
# is not a JSON array.
#
# The filters are sent to GitLab and applied again here. A server that ignored
# one would otherwise hand back another ref's or another commit's pipelines.
newest_pipeline_id() {
  local body
  body="$(curl --fail --silent --show-error --max-time 30 --get \
    --data-urlencode "ref=${GATE_REF}" \
    --data-urlencode "sha=${GATE_SHA}" \
    --data-urlencode 'scope=tags' \
    --data-urlencode 'source=push' \
    --data-urlencode 'per_page=100' \
    "$pipelines_url")" || return 1
  jq -r --arg ref "$GATE_REF" --arg sha "$GATE_SHA" --argjson project "$GITLAB_PROJECT_ID" '
    if type != "array" then error("the pipeline list is not an array") else . end
    | map(select(
        type == "object"
        and .project_id == $project and .ref == $ref and .sha == $sha
        and .source == "push" and (.id | type) == "number"))
    | (max_by(.id) // empty)
    | .id
  ' <<< "$body"
}

# "<status><TAB><web url>" of one pipeline, after checking that it is the
# pipeline of this tag at this commit. Fails when the request fails, when the
# response is not the expected object, and when any identifying field differs.
pipeline_status() { # <id>
  local body
  body="$(curl --fail --silent --show-error --max-time 30 "${pipelines_url}/${1}")" || return 1
  jq -r --arg ref "$GATE_REF" --arg sha "$GATE_SHA" --argjson project "$GITLAB_PROJECT_ID" \
    --argjson id "$1" '
    if type != "object" then error("the pipeline is not an object") else . end
    | if .id == $id and .project_id == $project and .ref == $ref and .sha == $sha
         and .source == "push" and .tag == true and (.status | type) == "string"
      then [.status, (.web_url // "")] | @tsv
      else error("the pipeline is not the push pipeline of this tag at this commit")
      end
  ' <<< "$body"
}

fail() {
  echo "::error::$1"
  exit 1
}

echo "Waiting for GitLab's pipeline for ${GATE_REF} at ${GATE_SHA} (project ${GITLAB_PROJECT_ID})."

waited=0
seen=false
status=''
url=''
while :; do
  if id="$(newest_pipeline_id)" && [ -n "$id" ]; then
    # An empty answer is no answer: jq prints nothing for an empty body.
    if line="$(pipeline_status "$id")" && [ -n "$line" ]; then
      seen=true
      IFS=$'\t' read -r status url <<< "$line"
      echo "Pipeline ${id}: ${status} (${waited}s) ${url}"
      case "$status" in
        success)
          if [ -n "${GITHUB_OUTPUT:-}" ]; then
            printf 'sha=%s\npipeline_url=%s\n' "$GATE_SHA" "$url" >> "$GITHUB_OUTPUT"
          fi
          echo "::notice::GitLab pipeline ${id} for ${GATE_REF} succeeded: ${url}"
          exit 0
          ;;
        failed | canceled | skipped)
          fail "GitLab pipeline ${id} for ${GATE_REF} is ${status}, so no image is published: ${url}. If its jobs are retried and pass, re-run this job."
          ;;
      esac
    else
      echo "Pipeline ${id}: could not be read or is not this tag's pipeline (${waited}s)"
    fi
  else
    echo "No pipeline for ${GATE_REF} at ${GATE_SHA} in GitLab's answer (${waited}s)"
  fi

  limit="$GATE_TIMEOUT_SECONDS"
  [ "$seen" = true ] || limit="$GATE_APPEAR_SECONDS"
  if [ "$waited" -ge "$limit" ]; then
    if [ "$seen" = true ]; then
      fail "GitLab's pipeline for ${GATE_REF} did not finish within ${GATE_TIMEOUT_SECONDS}s (last status: ${status}), so no image is published: ${url}"
    fi
    fail "GitLab created no pipeline for the push of ${GATE_REF} at ${GATE_SHA} within ${GATE_APPEAR_SECONDS}s, so no image is published."
  fi
  sleep "$GATE_INTERVAL_SECONDS"
  waited=$((waited + GATE_INTERVAL_SECONDS))
done

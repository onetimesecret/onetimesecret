#!/usr/bin/env bash
#
# tools/testsuite/gitlab-pipeline-gate-test.sh
#
# Covers .github/scripts/gitlab-pipeline-gate.sh and its wiring in
# .github/workflows/build-and-publish-oci-images.yml.
#
# WHAT THIS PROTECTS
#
# A v* tag publishes images to Docker Hub and GHCR only after GitLab's
# pipeline for that tag succeeded. The gate is a script that asks GitLab's
# API, so every way of not getting a clear "this tag's pipeline succeeded"
# has to end without a publish: a failed pipeline, none at all, another
# commit's, one started by hand, an API error, a response that is not the
# expected JSON, and a pipeline that never finishes. Each case below is one
# of those. The last section pins the workflow side: the tag trigger exists
# only together with the gate job, the build job needs it, and no other
# workflow can start a publish around it.
#
# curl and sleep are stubs on PATH. The script's requests are answered from
# two queues of canned responses, one for the list request and one for the
# request for a single pipeline; a queue's last response repeats.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

SCRIPT="${REPO_ROOT}/.github/scripts/gitlab-pipeline-gate.sh"
OCI_WORKFLOW="${REPO_ROOT}/.github/workflows/build-and-publish-oci-images.yml"
WORKFLOWS_DIR="${REPO_ROOT}/.github/workflows"

printf '%s\n' "$ASSERT_SUITE"

for file in "$SCRIPT" "$OCI_WORKFLOW"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/stubs"

# curl: answers from $GATE_TEST_DIR/list or /detail by the request's URL. A
# response file `NNN` is printed; `NNN.exit` makes the call fail with that
# status and print nothing, as `curl --fail` does for an HTTP error.
cat > "$WORK/stubs/curl" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GATE_TEST_DIR/calls.log"
url="${*: -1}"
case "$url" in
  */pipelines) queue=list ;;
  */pipelines/*) queue=detail ;;
  *) echo "curl stub: unexpected URL ${url}" >&2; exit 99 ;;
esac
counter="$GATE_TEST_DIR/${queue}.count"
n=$(($(cat "$counter" 2> /dev/null || echo 0) + 1))
echo "$n" > "$counter"
last="$(find "$GATE_TEST_DIR/$queue" -type f | sed 's/\.exit$//' | sort -u | tail -n 1)"
file="$GATE_TEST_DIR/$queue/$(printf '%03d' "$n")"
[ -e "$file" ] || [ -e "$file.exit" ] || file="$last"
if [ -e "$file.exit" ]; then
  exit "$(cat "$file.exit")"
fi
cat "$file"
STUB
cat > "$WORK/stubs/sleep" << 'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$GATE_TEST_DIR/sleeps.log"
STUB
chmod +x "$WORK/stubs/curl" "$WORK/stubs/sleep"

REF=v1.2.3
SHA=0123456789abcdef0123456789abcdef01234567
OTHER_SHA=89abcdef0123456789abcdef0123456789abcdef
PROJECT=4242

# One pipeline as GitLab's API returns it. Arguments are jq assignments that
# replace a field of the pipeline this gate accepts, for example
# `.status = "failed"`.
pipeline() { # <id> [<jq assignment>...]
  local id="$1" filter='.'
  shift
  local edit
  for edit in "$@"; do filter="${filter} | ${edit}"; done
  jq -cn --argjson id "$id" --arg ref "$REF" --arg sha "$SHA" --argjson project "$PROJECT" \
    '{id: $id, project_id: $project, ref: $ref, sha: $sha, source: "push", tag: true,
      status: "success", web_url: "https://gitlab.example/p/-/pipelines/\($id)"}' \
    | jq -c "$filter"
}

# Starts a scenario: empty queues and logs.
scenario() {
  rm -rf "$WORK/run"
  mkdir -p "$WORK/run/list" "$WORK/run/detail"
  : > "$WORK/run/calls.log"
  : > "$WORK/run/sleeps.log"
}
# Queues the next response of a kind: a body, or `exit <status>`.
respond() { # <list|detail> <body> | <list|detail> exit <status>
  local queue="$1" n
  n="$(printf '%03d' $(($(find "$WORK/run/$queue" -type f | wc -l) + 1)))"
  if [ "$2" = exit ]; then
    printf '%s\n' "$3" > "$WORK/run/$queue/$n.exit"
  else
    printf '%s\n' "$2" > "$WORK/run/$queue/$n"
  fi
}
list_of() { printf '%s\n' "$@" | jq -cs '.'; }

# Runs the gate against the queued responses. Arguments are VAR=value
# overrides. The limits are short so a scenario that never passes ends after
# a few requests: 3 pauses for a pipeline to appear, 5 for it to finish.
gate() {
  env -i PATH="$WORK/stubs:$PATH" GATE_TEST_DIR="$WORK/run" \
    GATE_REF="$REF" GATE_SHA="$SHA" GITLAB_PROJECT_ID="$PROJECT" \
    GITLAB_API=https://gitlab.example/api/v4 \
    GATE_INTERVAL_SECONDS=10 GATE_APPEAR_SECONDS=30 GATE_TIMEOUT_SECONDS=50 \
    "$@" bash "$SCRIPT" 2>&1
}
requests() { grep -c "$1" "$WORK/run/calls.log" || true; }
pauses() { grep -c '' "$WORK/run/sleeps.log" || true; }

# --- the pipeline succeeded ----------------------------------------------------
printf '\na tag whose pipeline succeeded\n'
protects "a release tag whose GitLab pipeline succeeded is published"
scenario
respond list "$(list_of "$(pipeline 7)")"
respond detail "$(pipeline 7)"
out="$(gate GITHUB_OUTPUT="$WORK/run/output")"
status=$?
assert_eq "GATE-01: exit" 0 "$status"
assert_contains "GATE-01: names the pipeline" "GitLab pipeline 7 for ${REF} succeeded" "$out"
assert_eq "GATE-01: no pause before the answer" 0 "$(pauses)"
assert_eq "GATE-01: the checked commit is the job output" "sha=${SHA}" \
  "$(grep '^sha=' "$WORK/run/output")"

protects "the gate waits for a pipeline that is still running"
scenario
respond list "$(list_of "$(pipeline 7 '.status = "running"')")"
respond detail "$(pipeline 7 '.status = "pending"')"
respond detail "$(pipeline 7 '.status = "running"')"
respond detail "$(pipeline 7)"
out="$(gate)"
status=$?
assert_eq "GATE-02: exit" 0 "$status"
assert_eq "GATE-02: two pauses, one per unfinished answer" 2 "$(pauses)"

protects "the tag reaches GitHub before GitLab has created its pipeline: an empty first answer is not a verdict"
scenario
respond list '[]'
respond list "$(list_of "$(pipeline 7)")"
respond detail "$(pipeline 7)"
out="$(gate)"
status=$?
assert_eq "GATE-03: exit" 0 "$status"
assert_contains "GATE-03: says nothing was found yet" "No pipeline for ${REF}" "$out"

protects "one failed request is retried: a network error is not a verdict in either direction"
scenario
respond list exit 22
respond list "$(list_of "$(pipeline 7)")"
respond detail exit 28
respond detail "$(pipeline 7)"
out="$(gate)"
status=$?
assert_eq "GATE-04: exit" 0 "$status"
assert_eq "GATE-04: two pauses" 2 "$(pauses)"

# --- the pipeline did not succeed ----------------------------------------------
printf '\na tag whose pipeline did not succeed\n'
for state in failed canceled skipped; do
  protects "a ${state} pipeline publishes nothing, and the job ends at once instead of waiting out the limit"
  scenario
  respond list "$(list_of "$(pipeline 7)")"
  respond detail "$(pipeline 7 ".status = \"${state}\"")"
  out="$(gate GITHUB_OUTPUT="$WORK/run/output")"
  status=$?
  assert_eq "GATE-05 ${state}: exit" 1 "$status"
  assert_contains "GATE-05 ${state}: error names the state" "::error::GitLab pipeline 7 for ${REF} is ${state}" "$out"
  assert_eq "GATE-05 ${state}: no pause" 0 "$(pauses)"
  assert_eq "GATE-05 ${state}: no commit is handed to the build job" "" \
    "$(cat "$WORK/run/output" 2> /dev/null)"
done

protects "the list and the pipeline itself can disagree while a status changes: the pipeline's own answer decides"
scenario
respond list "$(list_of "$(pipeline 7)")"
respond detail "$(pipeline 7 '.status = "failed"')"
out="$(gate)"
assert_eq "GATE-06: exit" 1 "$?"

protects "a pipeline that never finishes publishes nothing"
for state in running manual created some-future-status; do
  scenario
  respond list "$(list_of "$(pipeline 7)")"
  respond detail "$(pipeline 7 ".status = \"${state}\"")"
  out="$(gate)"
  status=$?
  assert_eq "GATE-07 ${state}: exit" 1 "$status"
  assert_contains "GATE-07 ${state}: error says it did not finish" "did not finish within 50s (last status: ${state})" "$out"
  assert_eq "GATE-07 ${state}: five pauses, the finish limit" 5 "$(pauses)"
done

protects "when GitLab created no pipeline for the tag, nothing is published, and the shorter limit applies"
scenario
respond list '[]'
out="$(gate)"
status=$?
assert_eq "GATE-08: exit" 1 "$status"
assert_contains "GATE-08: error says none was created" "created no pipeline for the push of ${REF}" "$out"
assert_eq "GATE-08: three pauses, the appear limit" 3 "$(pauses)"
assert_eq "GATE-08: no request for a single pipeline" 0 "$(requests '/pipelines/')"

# --- pipelines that are not this tag's -------------------------------------------
printf '\npipelines the gate must not accept\n'
protects "a successful pipeline for another commit, ref, project or trigger is not this tag's pipeline, even if the API returns it for this query"
while IFS='|' read -r label edit; do
  scenario
  respond list "$(list_of "$(pipeline 7 "$edit")")"
  respond detail "$(pipeline 7 "$edit")"
  out="$(gate)"
  status=$?
  assert_eq "GATE-09 ${label}: exit" 1 "$status"
  assert_contains "GATE-09 ${label}: treated as no pipeline" "created no pipeline" "$out"
  assert_eq "GATE-09 ${label}: never asked for" 0 "$(requests '/pipelines/')"
done << EOF
another commit|.sha = "${OTHER_SHA}"
another ref|.ref = "v9.9.9"
another project|.project_id = 1
started by hand|.source = "web"
started by a schedule|.source = "schedule"
an id that is not a number|.id = "7"
EOF

protects "the single-pipeline answer is checked again: the list does not say whether a pipeline is a tag pipeline"
while IFS='|' read -r label edit; do
  scenario
  respond list "$(list_of "$(pipeline 7)")"
  respond detail "$(pipeline 7 "$edit")"
  out="$(gate)"
  status=$?
  assert_eq "GATE-10 ${label}: exit" 1 "$status"
  assert_contains "GATE-10 ${label}: not accepted" "could not be read or is not this tag's pipeline" "$out"
done << EOF
a branch pipeline|.tag = false
no tag field|del(.tag)
another commit|.sha = "${OTHER_SHA}"
another ref|.ref = "main"
another project|.project_id = 1
another pipeline|.id = 8
started by hand|.source = "web"
no status|del(.status)
EOF

protects "of two pipelines for the same tag and commit, the newer one decides"
scenario
respond list "$(list_of "$(pipeline 7)" "$(pipeline 9 '.status = "failed"')" "$(pipeline 8)")"
respond detail "$(pipeline 9 '.status = "failed"')"
out="$(gate)"
assert_eq "GATE-11: an older success does not outvote a newer failure" 1 "$?"
assert_contains "GATE-11: asked for the newest" "/pipelines/9" "$(cat "$WORK/run/calls.log")"
scenario
respond list "$(list_of "$(pipeline 7 '.status = "failed"')" "$(pipeline 9)")"
respond detail "$(pipeline 9)"
out="$(gate)"
assert_eq "GATE-11: a newer success after an older failure passes" 0 "$?"

# --- answers that are not the expected JSON ------------------------------------
printf '\nrequests that fail and answers that are not the expected JSON\n'
protects "an API that keeps failing publishes nothing"
scenario
respond list exit 22
out="$(gate)"
assert_eq "GATE-12: exit" 1 "$?"
assert_eq "GATE-12: three pauses, the appear limit" 3 "$(pauses)"

protects "an answer that is not a JSON array of pipelines is not a verdict"
while IFS='|' read -r label body; do
  scenario
  respond list "$body"
  respond detail "$(pipeline 7)"
  out="$(gate)"
  assert_eq "GATE-13 ${label}: exit" 1 "$?"
done << 'EOF'
an error object|{"message":"401 Unauthorized"}
an HTML page|<html><body>Sign in</body></html>
an empty body|
a string|"success"
a list of strings|["success"]
null|null
EOF

protects "a single-pipeline answer that is not the expected object is not a verdict"
while IFS='|' read -r label body; do
  scenario
  respond list "$(list_of "$(pipeline 7)")"
  respond detail "$body"
  out="$(gate)"
  assert_eq "GATE-14 ${label}: exit" 1 "$?"
done << 'EOF'
an array|[{"status":"success"}]
an HTML page|<html><body>Sign in</body></html>
an empty body|
a bare status|"success"
EOF

# --- the request and the inputs ----------------------------------------------------
printf '\nthe request, and the values the gate requires\n'
protects "the list request asks for this project's push pipelines of this tag at this commit"
scenario
respond list "$(list_of "$(pipeline 7)")"
respond detail "$(pipeline 7)"
out="$(gate)"
first_call="$(head -n 1 "$WORK/run/calls.log")"
for part in "ref=${REF}" "sha=${SHA}" 'scope=tags' 'source=push' \
  "https://gitlab.example/api/v4/projects/${PROJECT}/pipelines"; do
  assert_contains "GATE-15: request carries ${part}" "$part" "$first_call"
done
assert_contains "GATE-15: an HTTP error fails the request" "--fail" "$first_call"
assert_not_contains "GATE-15: no token is sent" "TOKEN" "$(cat "$WORK/run/calls.log")"
assert_not_contains "GATE-15: no header is sent" "--header" "$(cat "$WORK/run/calls.log")"

protects "the values the workflow leaves to the script: gitlab.com, a 10 minute wait for the pipeline to exist, 30 seconds between requests"
# The workflow sets only the project, the tag and the commit, so these
# defaults are what a release runs with.
scenario
respond list '[]'
out="$(env -i PATH="$WORK/stubs:$PATH" GATE_TEST_DIR="$WORK/run" \
  GATE_REF="$REF" GATE_SHA="$SHA" GITLAB_PROJECT_ID="$PROJECT" bash "$SCRIPT" 2>&1)"
assert_eq "GATE-17: exit" 1 "$?"
assert_contains "GATE-17: asks gitlab.com" \
  "https://gitlab.com/api/v4/projects/${PROJECT}/pipelines" "$(head -n 1 "$WORK/run/calls.log")"
assert_contains "GATE-17: gives up on a missing pipeline after 600s" "within 600s" "$out"
assert_eq "GATE-17: 20 pauses of 30 seconds" "20 30" \
  "$(pauses) $(sort -u "$WORK/run/sleeps.log")"
# shellcheck disable=SC2016 # the script's own line, matched as written
assert_contains "the finish limit defaults to 90 minutes" \
  'GATE_TIMEOUT_SECONDS="${GATE_TIMEOUT_SECONDS:-5400}"' "$(cat "$SCRIPT")"

protects "a missing or malformed value stops the gate before any request"
while IFS='|' read -r label override; do
  scenario
  respond list "$(list_of "$(pipeline 7)")"
  respond detail "$(pipeline 7)"
  out="$(gate "$override")"
  assert_eq "GATE-16 ${label}: exit" 64 "$?"
  assert_eq "GATE-16 ${label}: no request" 0 "$(requests 'pipelines')"
done << 'EOF'
no ref|GATE_REF=
a branch name|GATE_REF=main
a ref with a query in it|GATE_REF=v1&sha=x
no commit|GATE_SHA=
a short commit|GATE_SHA=0123456
no project|GITLAB_PROJECT_ID=
a project path|GITLAB_PROJECT_ID=group/project
a plain http API|GITLAB_API=http://gitlab.example/api/v4
a zero interval|GATE_INTERVAL_SECONDS=0
a limit that is not a number|GATE_TIMEOUT_SECONDS=soon
EOF

# --- the workflow --------------------------------------------------------------
printf '\nthe image workflow runs the gate before a tag build\n'
# One job of the workflow: the lines between its key and the next job key.
oci_job() { # <job>
  awk -v job="$1" '
    /^jobs:$/ { jobs = 1; next }
    jobs && /^  [a-z0-9-]+:$/ { on = ($0 == "  " job ":"); next }
    on
  ' "$OCI_WORKFLOW"
}
gate_job="$(oci_job gitlab-gate)"
build_job="$(oci_job build-and-publish)"
assert_at_least "gitlab-gate job extracted" 10 "$(printf '%s\n' "$gate_job" | grep -c .)" "lines"
assert_at_least "build-and-publish job extracted" 100 "$(printf '%s\n' "$build_job" | grep -c .)" "lines"

protects "the triggers of the image workflow: a trigger added here starts a publish, and only the tag push is gated"
oci_triggers="$(awk '/^on:$/{f=1;next} f&&/^[^ #]/{exit} f&&/^  [a-z_]+:/{sub(/:.*/,""); sub(/^ +/,""); print}' "$OCI_WORKFLOW" \
  | sort | tr '\n' ' ')"
assert_eq "OCI workflow triggers are push, schedule and workflow_dispatch" \
  "push schedule workflow_dispatch " "$oci_triggers"
oci_push="$(awk '/^on:$/{f=1;next} f&&/^[^ #]/{exit} f&&/^  push:$/{p=1;next} p&&/^  [a-z_]+:/{exit} p&&!/^ *#/&&NF' "$OCI_WORKFLOW")"
assert_eq "the push trigger is v* tags and nothing else" "    tags: ['v*']" "$oci_push"

protects "the build job starts only after the gate job succeeded"
assert_contains "build-and-publish needs gitlab-gate" "    needs: [gitlab-gate]" "$build_job"
# A status function in the build job's `if:` would let it run after a failed
# gate: without one GitHub evaluates the condition as success() && ...
build_if="$(printf '%s\n' "$build_job" | grep '^    if:')"
assert_eq "build-and-publish's if has no status function" \
  "    if: github.repository == 'onetimesecret/onetimesecret'" "$build_if"
assert_eq "no job in the workflow sets continue-on-error at job level" "" \
  "$(grep -n '^    continue-on-error:' "$OCI_WORKFLOW" || true)"

protects "the gate step runs for every tag push and runs the gate script"
gate_step="$(printf '%s\n' "$gate_job" | awk '/^      - name: Require GitLab/ { on = 1 } on')"
assert_contains "the gate step runs on push events" "        if: github.event_name == 'push'" "$gate_step"
# The whole command, so that nothing after the script (`|| true`, a second
# command) can turn its failure into a pass.
assert_eq "the gate step's command is the script and nothing after it" "\
        run: |
          GATE_SHA=\"\$(git rev-parse --verify 'HEAD^{commit}')\"
          export GATE_SHA
          ./.github/scripts/gitlab-pipeline-gate.sh" \
  "$(printf '%s\n' "$gate_step" | awk '/^        run: \|$/ { on = 1 } on && NF')"
# A condition that skipped this job on a tag push would skip the build with
# it, and no release would publish.
assert_eq "the gate job runs on every event in this repository" \
  "    if: github.repository == 'onetimesecret/onetimesecret'" \
  "$(printf '%s\n' "$gate_job" | grep '^    if:')"
assert_not_contains "the gate step cannot be ignored" "continue-on-error" "$gate_job"
# shellcheck disable=SC2016 # GitHub expressions, matched as the workflow writes them
{
  assert_contains "the gate asks about the pushed tag" '          GATE_REF: ${{ github.ref_name }}' "$gate_step"
  assert_contains "the gate hands the checked commit to the build job" \
    '      sha: ${{ steps.gate.outputs.sha }}' "$gate_job"
}
# The id of gitlab.com/onetimesecret/onetimesecret. Another project's green
# pipeline for a tag of the same name would pass the gate.
assert_contains "the gate asks the onetimesecret project" "          GITLAB_PROJECT_ID: '88874403'" "$gate_step"
assert_not_contains "the gate job cannot push images" "packages: write" "$gate_job"

protects "a tag moved between the gate and the build is not built"
check_step="$(printf '%s\n' "$build_job" | awk '/^      - name: Assert the commit under build/ { on = 1; print; next } on && /^      - / { exit } on')"
assert_contains "the build job compares its checkout with the gate's commit" \
  "          if [ -z \"\$GATE_SHA\" ] || [ \"\$built\" != \"\$GATE_SHA\" ]; then" "$check_step"
assert_contains "the comparison runs for tag pushes" "        if: github.event_name == 'push'" "$check_step"
# shellcheck disable=SC2016 # a GitHub expression, matched as the workflow writes it
assert_contains "the comparison reads the gate job's output" \
  '          GATE_SHA: ${{ needs.gitlab-gate.outputs.sha }}' "$check_step"
first_steps="$(printf '%s\n' "$build_job" | grep '^      - name: ' | head -n 2 | tr '\n' '|')"
assert_eq "the comparison is the first step after the checkout" \
  "      - name: Checkout repository|      - name: Assert the commit under build is the one the gate checked|" "$first_steps"

protects "no other workflow starts the image workflow: a caller would publish without the gate"
callers="$(grep -ln 'build-and-publish-oci-images.yml' "$WORKFLOWS_DIR"/*.yml \
  | xargs grep -l 'uses: ./.github/workflows/build-and-publish-oci-images.yml' 2> /dev/null || true)"
assert_eq "no workflow calls the image workflow" "" "$callers"
dispatchers="$(grep -ln 'workflow run build-and-publish-oci-images' "$WORKFLOWS_DIR"/*.yml || true)"
assert_eq "no workflow dispatches the image workflow" "" "$dispatchers"

protects "a second run for the same tag waits: cancelling a publish part-way leaves some registry tags moved and others not"
oci_concurrency="$(awk '/^concurrency:$/{f=1;next} f&&/^[^ ]/{exit} f' "$OCI_WORKFLOW")"
assert_contains "the image workflow does not cancel a run in progress" "  cancel-in-progress: false" "$oci_concurrency"
# shellcheck disable=SC2016 # a GitHub expression, matched as the workflow writes it
assert_contains "the concurrency group is keyed on the ref" \
  '  group: ${{ github.workflow }}-${{ github.ref }}' "$oci_concurrency"

finish

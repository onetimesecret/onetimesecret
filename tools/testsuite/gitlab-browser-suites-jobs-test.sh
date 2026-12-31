#!/usr/bin/env bash
#
# tools/testsuite/gitlab-browser-suites-jobs-test.sh
#
# Asserts that the browser-suite jobs in .gitlab/ci/e2e.yml are selected for
# the events of the GitHub workflows they replace (e2e-full-auth.yml,
# e2e-tenant-connect.yml, visual.yml), start the same services, and keep the
# steps that decide their verdict. It reads the GitLab YAML as text.
#
# WHAT THIS PROTECTS
#
# A job that rules leave out is absent from the pipeline, and the pipeline is
# green without it. So a path dropped from the visual list, a rule set with
# one condition less, or a job moved to another rule set shows up nowhere:
# the suite stops running for some merge requests and nothing fails. The
# same holds for the frontend build these jobs need. If its rules do not
# cover a pipeline that has one of them, GitLab refuses to create that
# pipeline.
#
# Inside a job, the entries of `script:` are the whole test. An entry removed
# (the Playwright browser, the suite itself), a service left out, or
# `bin/setup` added back (it deletes the frontend build the job received)
# either fails every run or, worse, passes one that tested less.
#
# What `bin/ci e2e` does inside its one entry is covered by
# tools/ci/tests/e2e-test.sh.
#
# This suite reads the GitHub workflow files. When one of them is deleted,
# its comparisons go with it; the assertions on the GitLab files stay.
#
# GitHub expressions and GitLab variables are matched as written.
# shellcheck disable=SC2016
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

ROOT_CONFIG="${REPO_ROOT}/.gitlab-ci.yml"
RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
E2E_JOBS="${REPO_ROOT}/.gitlab/ci/e2e.yml"
FRONTEND_JOBS="${REPO_ROOT}/.gitlab/ci/frontend.yml"
RUBY_JOBS="${REPO_ROOT}/.gitlab/ci/ruby.yml"
E2E_COMMAND="${REPO_ROOT}/tools/ci/e2e.sh"
AUTH_WORKFLOW="${REPO_ROOT}/.github/workflows/e2e-full-auth.yml"
TENANT_WORKFLOW="${REPO_ROOT}/.github/workflows/e2e-tenant-connect.yml"
VISUAL_WORKFLOW="${REPO_ROOT}/.github/workflows/visual.yml"
SELECTOR="${REPO_ROOT}/.github/scripts/compute-auth-selection.sh"
COMPOSE_TEST="${REPO_ROOT}/compose.test.yml"
PLAYWRIGHT_CONFIG="${REPO_ROOT}/e2e/playwright.config.ts"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

printf '%s\n' "$ASSERT_SUITE"

for file in "$ROOT_CONFIG" "$RULES" "$E2E_JOBS" "$FRONTEND_JOBS" "$RUBY_JOBS" "$E2E_COMMAND" \
  "$AUTH_WORKFLOW" "$TENANT_WORKFLOW" "$VISUAL_WORKFLOW" "$SELECTOR" "$COMPOSE_TEST" "$PLAYWRIGHT_CONFIG"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# ── Reading the GitLab files ─────────────────────────────────────────────

# The items of one list under a top-level key of rules.yml (`.changes` for
# the path lists, `.rules` for the rule sets), unquoted.
gitlab_block() { # <top-level key> <name>
  awk -v top="$1" -v key="$2" '
    /^[^ #]/ { inside = ($0 == top ":") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && /^ {0,2}[^ #]/ { exit }
    on && /^    - / {
      sub(/^    - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$RULES"
}

# A rule set of rules.yml as written: every line of it, comments left out.
# gitlab_block prints a rule's first line only, and a rule here can have a
# second (`if` with `changes`).
rule_set() { # <name>
  awk -v key="$1" '
    /^[^ #]/ { inside = ($0 == ".rules:") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && /^ {0,2}[^ #]/ { exit }
    on && /^ *#/ { next }
    on && NF { print }
  ' "$RULES"
}

# One job or template of a GitLab CI file: from its key to the next
# top-level key, comments left out.
gitlab_job() { # <file> <job>
  awk -v job="$2" '
    /^[^ #]/ { on = ($0 == job ":") }
    on && !/^ *#/
  ' "$1"
}

# The items of one list of a job in e2e.yml: `script` at depth 2, the
# `paths` of `artifacts` at depth 4.
job_list() { # <job> <depth> <key>
  gitlab_job "$E2E_JOBS" "$1" | awk -v depth="$2" -v key="$3" '
    BEGIN { pad = sprintf("%" depth "s", ""); item = pad "  - " }
    $0 == pad key ":" { on = 1; next }
    on && index($0, item) == 1 { print substr($0, length(item) + 1); next }
    on { exit }
  '
}

# The value of one key of a job in e2e.yml, at a depth.
job_value() { # <job> <depth> <key>
  gitlab_job "$E2E_JOBS" "$1" | awk -v depth="$2" -v key="$3" '
    BEGIN { lead = sprintf("%" depth "s", "") key ": " }
    index($0, lead) == 1 { print substr($0, length(lead) + 1) }
  '
}

# ── Reading the GitHub files ─────────────────────────────────────────────

# The `paths:` of visual.yml's pull_request trigger, unquoted.
github_visual_paths() {
  awk '
    $0 == "    paths:" { on = 1; next }
    on && /^ *#/ { next }
    on && /^      - / {
      sub(/^      - /, "")
      gsub(/^'\''|'\''$/, "")
      print
      next
    }
    on { exit }
  ' "$VISUAL_WORKFLOW"
}

# The events of a workflow's `on:` block.
github_events() { # <workflow>
  awk '
    /^[^ #]/ { on = ($0 == "on:"); next }
    on && /^  [a-z_]+:/ { sub(/^  /, ""); sub(/:.*$/, ""); print }
  ' "$1" | LC_ALL=C sort | tr '\n' ' '
}

# One job of a workflow: from its key to the next job's.
github_job() { # <workflow> <job>
  awk -v job="$2" '
    /^  [a-z0-9-]+:$/ { on = ($0 == "  " job ":") }
    /^[^ #]/ { on = 0 }
    on
  ' "$1"
}

# The script of one step of a workflow, by the step's name: the block under
# `run: |`, or the command after `run:`.
workflow_step() { # <workflow> <step name>
  awk -v name="$2" '
    $0 == "      - name: " name { on = 1; next }
    on && /^      - / { exit }
    on && !body && /^        run: \|$/ { body = 1; next }
    on && !body && /^        run: / { sub(/^        run: /, ""); print; exit }
    body && /^$/ { print ""; next }
    body && /^          / { print substr($0, 11); next }
    body { exit }
  ' "$1"
}

# The services a workflow's "start services" step brings up: the step is run
# here with a `docker` that prints the names after `up --wait -d`.
mkdir -p "${WORK}/bin"
cat > "${WORK}/bin/docker" << 'STUB'
#!/usr/bin/env bash
while [ "$#" -gt 0 ] && [ "$1" != -d ]; do shift; done
shift
printf '%s\n' "$*"
STUB
chmod +x "${WORK}/bin/docker"
github_services() { # <workflow> <step name> [<NAME=value>...]
  local workflow="$1" name="$2"
  shift 2
  env -i PATH="${WORK}/bin:${PATH}" "$@" bash -e -o pipefail -c "$(workflow_step "$workflow" "$name")" 2> /dev/null
}

# GitHub's `/**` (any depth) is GitLab's `/**/*`.
for_gitlab() { sed 's|/\*\*$|/**/*|'; }
count() { printf '%s' "$1" | grep -c ''; }
in_file() { # <file> <text>: yes when the file has the text
  if grep -qF -- "$2" "$1"; then echo yes; else echo no; fi
}

# ── Selection: the auth suites ───────────────────────────────────────────

protects "the auth suites run in every pipeline but a topic merge request's, and there by auth path, pipeline change or label"
# A promotion (a merge request from develop) is on the first side: its
# pipeline is the only run a merge into develop gets while it is open.
assert_eq "rules.yml auth-suites, as written" "\
    - !reference [.rules, not-weekly]
    - if: '\$CI_PIPELINE_SOURCE != \"merge_request_event\" || \$CI_MERGE_REQUEST_SOURCE_BRANCH_NAME == \"develop\"'
    - if: '\$CI_MERGE_REQUEST_LABELS =~ /(^|,)ci:auth(,|\$)/'
    - changes: !reference [.changes, ci]
    - changes: !reference [.changes, auth]
    - changes: !reference [.changes, browser-jobs]" "$(rule_set auth-suites)"
# The first three merge request rules are auth-lanes' own; the last is
# e2e.yml, which has no auth lane. If one set changed and
# not the other, the Ruby auth lanes and these suites would run on different
# merge requests, and docs/development/auth-ci.md describes one selection.
auth_lanes="$(rule_set auth-lanes)"
while IFS= read -r rule; do
  assert_contains "auth-lanes has the same rule: ${rule#    - }" "$rule" "$auth_lanes"
done < <(rule_set auth-suites | sed -n '3,5p')

protects "the GitHub workflows these jobs replace select the same way"
for workflow in "$AUTH_WORKFLOW" "$TENANT_WORKFLOW"; do
  name="${workflow##*/}"
  # A push, a nightly run and a manual run have no path filter: the workflow
  # runs, and its test job follows the selector below.
  assert_eq "${name} runs on these events" \
    "merge_group pull_request push schedule workflow_dispatch " "$(github_events "$workflow")"
  assert_eq "${name} has no paths filter" 0 "$(grep -cE '^ +paths(-ignore)?:' "$workflow")"
done
# Only a pull request is decided by paths and the label.
assert_eq "the selector runs auth on every event but a pull request" yes \
  "$(in_file "$SELECTOR" '  schedule | push | merge_group | workflow_dispatch)')"
assert_eq "the selector reads the ci:auth label" yes "$(in_file "$SELECTOR" 'index("ci:auth")')"

protects "each auth suite uses the auth-suites rule set, through one template"
# keep-develop-run comes before auth-suites: GitLab takes the first entry
# that matches, and only that one carries `interruptible: false`. Both match
# every push to develop, so it selects nothing that auth-suites does not.
assert_eq "the template's rules are full-suite, keep-develop-run, then that set" "!reference [.rules, full-suite]
!reference [.rules, keep-develop-run]
!reference [.rules, auth-suites]" \
  "$(job_list .auth-suite 2 rules)"
for job in e2e-full-auth e2e-tenant-connect; do
  assert_eq "${job} extends the template" ".auth-suite" "$(job_value "$job" 2 extends)"
  assert_not_contains "${job} has no rules of its own" "rules:" "$(gitlab_job "$E2E_JOBS" "$job")"
done

# ── Selection: visual ────────────────────────────────────────────────────

protects "rules.yml visual selects what visual.yml's paths select"
github_paths="$(github_visual_paths)"
assert_at_least "visual.yml paths extracted" 8 "$(count "$github_paths")" "patterns"
# The workflow's own file is the one entry with no path here: on GitLab a
# pipeline change is the `ci` list, which the rule set names.
assert_eq "the only .github/ path in visual.yml is the workflow itself" ".github/workflows/visual.yml" \
  "$(printf '%s\n' "$github_paths" | grep '^\.github/')"
assert_eq "rules.yml visual is visual.yml's paths without that file, /** rewritten to /**/*" \
  "$(printf '%s\n' "$github_paths" | grep -v '^\.github/' | for_gitlab)" "$(gitlab_block .changes visual)"

protects "visual runs for a merge request that changes its paths or the pipeline, for a manual run, and for nothing else"
assert_eq "visual.yml runs on these events" "pull_request workflow_dispatch " "$(github_events "$VISUAL_WORKFLOW")"
# Each path rule carries the merge request condition. Without it the rule
# would add the job to every tag and scheduled pipeline, where rules:changes
# is true, and to pushes that touch src/.
assert_eq "rules.yml visual-regression, as written" "\
    - !reference [.rules, not-weekly]
    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\"'
      changes: !reference [.changes, ci]
    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\"'
      changes: !reference [.changes, visual]
    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\"'
      changes: !reference [.changes, browser-jobs]
    - if: '\$CI_PIPELINE_SOURCE =~ /^(web|api)\$/'" "$(rule_set visual-regression)"
assert_eq "the visual job's rules are full-suite, then that set" "!reference [.rules, full-suite]
!reference [.rules, visual-regression]" \
  "$(job_list visual 2 rules)"

# ── The frontend build ───────────────────────────────────────────────────

protects "the frontend build exists in every pipeline that has a browser suite"
build_rules="$(gitlab_job "$FRONTEND_JOBS" frontend-build)"
for name in auth-suites visual-regression; do
  assert_contains "frontend-build uses ${name}" "    - !reference [.rules, ${name}]" "$build_rules"
done
assert_eq "every browser suite waits for frontend-build and ruby-bundle and takes their artifacts" "\
    - job: frontend-build
      artifacts: true
    - job: ruby-bundle
      artifacts: true" "$(gitlab_job "$E2E_JOBS" .browser-suite | awk '$0 == "  needs:" { on = 1; next } on && /^    / { print; next } on { exit }')"
for job in .auth-suite e2e-full-auth e2e-tenant-connect visual; do
  assert_not_contains "${job} keeps the template's needs" "needs:" "$(gitlab_job "$E2E_JOBS" "$job")"
done
assert_eq "frontend-build's artifact is the directory the server serves" "      - public/web/dist/" \
  "$(gitlab_job "$FRONTEND_JOBS" frontend-build | awk '$0 == "    paths:" { getline; print }')"

# ── The jobs ─────────────────────────────────────────────────────────────

protects "the jobs prepare the checkout without bin/setup, which deletes the build they received"
jobs_text="$(awk '!/^ *#/' "$E2E_JOBS")"
for command in 'bin/setup' 'pnpm run build' 'pnpm run clean'; do
  assert_not_contains "no entry in e2e.yml runs ${command}" "$command" "$jobs_text"
done
assert_eq "bin/setup still ends by removing the build" yes \
  "$(in_file "${REPO_ROOT}/tools/setup/setup.sh" '  pnpm run clean')"
assert_eq "the toolchain, the daemon, the services, the checkout, then bin/setup's two generators" "\
bin/ci toolchain
bin/ci docker up
bin/ci services up \$E2E_SERVICES
bin/ci prepare
pnpm run locales:sync
pnpm run schemas:json:generate" "$(job_list .browser-suite 2 before_script)"
# The server reads both at runtime; without them it boots and the suite fails
# on missing translations or schemas.
for generator in 'pnpm run locales:sync' 'pnpm run schemas:json:generate'; do
  assert_eq "bin/setup runs ${generator}" yes "$(in_file "${REPO_ROOT}/tools/setup/lib.sh" "  if ${generator}; then")"
done

protects "an auth suite installs jq and the workflow's browser, then runs its profile"
assert_eq "the template's script" "\
apt-get install -y -qq --no-install-recommends jq
pnpm exec playwright install chromium --with-deps
bin/ci e2e \$E2E_PROFILE" "$(job_list .auth-suite 2 script)"
for workflow in "$AUTH_WORKFLOW" "$TENANT_WORKFLOW"; do
  assert_eq "${workflow##*/} installs the same browser the same way" \
    "pnpm exec playwright install chromium --with-deps" "$(workflow_step "$workflow" "Install Playwright browser")"
done
for job in e2e-full-auth e2e-tenant-connect; do
  assert_not_contains "${job} keeps the template's script" "script:" "$(gitlab_job "$E2E_JOBS" "$job")"
done
assert_eq "visual runs bin/visual through its profile, with no browser on the runner" "bin/ci e2e visual" \
  "$(job_list visual 2 script)"

protects "each job runs the profile and starts the services of its GitHub job"
# e2e-full-auth.yml is a matrix of two modes; the profile of a mode is
# <mode>-auth.
modes="$(sed -nE 's/^          - mode: ([a-z]+)$/\1/p' "$AUTH_WORKFLOW" | tr '\n' ' ')"
assert_eq "e2e-full-auth.yml's matrix modes" "full simple " "$modes"
expected_rows=""
for mode in $modes; do
  services="$(github_services "$AUTH_WORKFLOW" "Start test services" "E2E_MODE=${mode}")"
  assert_matches "the workflow's services for the ${mode} row" '^valkey mailpit' "$services"
  expected_rows="${expected_rows}${mode}-auth: ${services}"$'\n'
done
actual_rows="$(gitlab_job "$E2E_JOBS" e2e-full-auth | awk '
  /^      - E2E_PROFILE: / { profile = $3 }
  /^        E2E_SERVICES: / { sub(/^        E2E_SERVICES: /, ""); print profile ": " $0 }
')"
assert_eq "e2e-full-auth's matrix: one row per mode, with that mode's services" "${expected_rows%$'\n'}" "$actual_rows"
assert_eq "e2e-tenant-connect runs the tenant-connect profile" "tenant-connect" \
  "$(job_value e2e-tenant-connect 4 E2E_PROFILE)"
tenant_services="$(github_services "$TENANT_WORKFLOW" "Start test services (valkey)")"
assert_matches "the workflow's services for tenant Connect" '^valkey' "$tenant_services"
assert_eq "e2e-tenant-connect starts the workflow's services" \
  "$tenant_services" "$(job_value e2e-tenant-connect 4 E2E_SERVICES)"
# visual.yml's Valkey is a service container; here it is the compose service
# of the same name and image.
assert_eq "visual.yml's only service is valkey" "valkey" \
  "$(github_job "$VISUAL_WORKFLOW" visual | awk '$0 == "    services:" { on = 1; next } on && /^      [a-z]+:$/ { sub(/^ +/, ""); sub(/:$/, ""); print } on && /^    [a-z]/ { exit }')"
assert_eq "visual starts valkey" "valkey" "$(job_value visual 4 E2E_SERVICES)"
github_valkey="$(github_job "$VISUAL_WORKFLOW" visual | sed -nE 's/^        image: (.+)$/\1/p')"
assert_matches "visual.yml pins its Valkey by digest" '^[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$' "$github_valkey"
assert_eq "compose.test.yml's Valkey is the image visual.yml pins" "$github_valkey" \
  "$(awk '$0 == "  valkey:" { on = 1; next } on && /^    image: / { print $2; exit }' "$COMPOSE_TEST" |
    sed -E 's/^\$\{OTS_TEST_VALKEY_IMAGE:-(.*)\}$/\1/')"

protects "every profile a job names is one bin/ci e2e has, and every profile has a job"
command_profiles="$(sed -nE 's/^  ([a-z-]+( \| [a-z-]+)+)\) ;;$/\1/p' "$E2E_COMMAND" | tr -d '|' | tr -s ' ' '\n' | LC_ALL=C sort | tr '\n' ' ')"
job_profiles="$({
  sed -nE 's/^ +(- )?E2E_PROFILE: ([a-z-]+)$/\2/p' "$E2E_JOBS"
  sed -nE 's/^    - bin\/ci e2e ([a-z-]+)$/\1/p' "$E2E_JOBS"
} | LC_ALL=C sort | tr '\n' ' ')"
assert_eq "the profiles of bin/ci e2e" "full-auth simple-auth tenant-connect visual " "$command_profiles"
assert_eq "the profiles the jobs run" "$command_profiles" "$job_profiles"

protects "a job outlasts Playwright's global timeout and its GitHub job"
minutes() { printf '%s' "${1%m}"; }
at_least() { [ "$1" -ge "$2" ] && echo true || echo false; }
global_minutes="$(sed -nE 's/^  globalTimeout: ([0-9]+) \* 60 \* 1000,.*$/\1/p' "$PLAYWRIGHT_CONFIG")"
assert_matches "playwright.config.ts states its global timeout in minutes" '^[0-9]+$' "$global_minutes"
auth_timeout="$(minutes "$(job_value .auth-suite 2 timeout)")"
visual_timeout="$(minutes "$(job_value visual 2 timeout)")"
for pair in "${AUTH_WORKFLOW}:e2e-full-auth" "${TENANT_WORKFLOW}:e2e-tenant-connect"; do
  github_minutes="$(github_job "${pair%%:*}" "${pair##*:}" | sed -nE 's/^    timeout-minutes: ([0-9]+)$/\1/p')"
  assert_matches "${pair##*:} has a GitHub limit" '^[0-9]+$' "$github_minutes"
  assert_eq "the auth suites' ${auth_timeout} minutes are at least ${pair##*:}'s ${github_minutes} on GitHub" \
    true "$(at_least "$auth_timeout" "$github_minutes")"
done
# A job cut off before the global timeout uploads no report and no traces.
assert_eq "and above the ${global_minutes} minute global timeout with ten minutes for setup" \
  true "$(at_least "$auth_timeout" "$((global_minutes + 10))")"
github_minutes="$(github_job "$VISUAL_WORKFLOW" visual | sed -nE 's/^    timeout-minutes: ([0-9]+)$/\1/p')"
assert_eq "visual's ${visual_timeout} minutes are at least its ${github_minutes} on GitHub" \
  true "$(at_least "$visual_timeout" "$github_minutes")"

protects "a red job is a red pipeline: no job is allowed to fail, is manual, or retries"
for key in allow_failure 'when: manual' retry; do
  assert_not_contains "e2e.yml has no ${key}" "$key" "$jobs_text"
done

protects "every job states its stage, runner, timeout, needs and rules, itself or through its template"
assert_contains ".gitlab-ci.yml has the e2e stage" "  - e2e" "$(cat "$ROOT_CONFIG")"
assert_contains ".gitlab-ci.yml includes e2e.yml" "  - local: .gitlab/ci/e2e.yml" "$(cat "$ROOT_CONFIG")"
assert_eq "the shared template is in the e2e stage" "e2e" "$(job_value .browser-suite 2 stage)"
assert_eq "the shared template takes the image and the cache of the lane jobs" ".ruby-job" \
  "$(job_value .browser-suite 2 extends)"
assert_matches "the lane template names a runner class" '^  tags: \[\$RUNNER_HEAVY\]$' \
  "$(gitlab_job "$RUBY_JOBS" .ruby-job | grep '^  tags:')"
assert_matches "the shared template names the medium runner class" '^  tags: \[\$RUNNER_MEDIUM\]$' \
  "$(gitlab_job "$E2E_JOBS" .browser-suite | grep '^  tags:')"
assert_matches "and an image by digest" '^  image: [a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$' \
  "$(gitlab_job "$RUBY_JOBS" .ruby-job | grep '^  image:')"
assert_not_contains "no job in e2e.yml names another image" "image:" "$jobs_text"
assert_eq "visual extends the shared template" ".browser-suite" "$(job_value visual 2 extends)"
assert_eq "the auth template extends the shared template" ".browser-suite" "$(job_value .auth-suite 2 extends)"

# ── What a job keeps ─────────────────────────────────────────────────────

protects "the report, the traces and the logs of a failed run are kept"
for job in .auth-suite visual; do
  assert_eq "${job} uploads its artifacts whatever the result" "always" "$(job_value "$job" 4 when)"
done
assert_eq "an auth suite keeps the HTML report, the test results and tmp/ci/" "\
e2e/playwright-report/
e2e/test-results/
tmp/ci/" "$(job_list .auth-suite 4 paths)"
assert_eq "visual keeps the rendered set, the report, the diffs, bin/visual's server log and tmp/ci/" "\
e2e/visual/.artifacts/render/
e2e/playwright-report/
e2e/test-results/
tmp/visual-server.log
tmp/ci/" "$(job_list visual 4 paths)"
# bin/ci e2e writes the logs where a job keeps them, and the env file, which
# has the secrets, where it does not.
assert_eq "bin/ci e2e writes the server log under tmp/ci/" 'SERVER_LOG="tmp/ci/e2e-${profile}-server.log"' \
  "$(grep -F 'SERVER_LOG="' "$E2E_COMMAND")"
assert_eq "and the worker log" 'WORKER_LOG="tmp/ci/e2e-${profile}-worker.log"' "$(grep -F 'WORKER_LOG="' "$E2E_COMMAND")"
assert_eq "bin/visual writes its server log where the job looks for it" yes \
  "$(in_file "${REPO_ROOT}/bin/visual" 'SERVER_LOG="$REPO_ROOT/tmp/visual-server.log"')"
assert_eq "the env file is not under a kept path" 'ENV_FILE="tmp/e2e-${profile}.env"' \
  "$(grep -F 'ENV_FILE="' "$E2E_COMMAND")"
# GitLab does not show an exposed artifact whose paths have a wildcard.
assert_not_contains "no kept path has a wildcard" '*' "$(job_list .auth-suite 4 paths)$(job_list visual 4 paths)"

protects "artifacts are kept as long as on GitHub"
for workflow in "$AUTH_WORKFLOW" "$TENANT_WORKFLOW"; do
  assert_eq "${workflow##*/} keeps every artifact 7 days" "7" \
    "$(sed -nE 's/^ +retention-days: ([0-9]+)$/\1/p' "$workflow" | sort -u)"
done
assert_eq "an auth suite keeps its artifacts 7 days" "7 days" "$(job_value .auth-suite 4 expire_in)"
longest="$(sed -nE 's/^ +retention-days: ([0-9]+)$/\1/p' "$VISUAL_WORKFLOW" | sort -n | tail -n 1)"
assert_eq "visual keeps its artifacts as long as visual.yml's longest (${longest} days)" "${longest} days" \
  "$(job_value visual 4 expire_in)"

protects "the JUnit report GitLab reads is the one Playwright is told to write"
assert_eq "Playwright adds the junit reporter" "junit" "$(job_value .auth-suite 4 PW_TEST_REPORTER)"
assert_eq "the report path and the reporter's output file are one path" \
  "$(job_value .auth-suite 4 PLAYWRIGHT_JUNIT_OUTPUT_FILE)" "$(job_value .auth-suite 6 junit)"
assert_matches "under the directory the job keeps" '^e2e/test-results/' "$(job_value .auth-suite 6 junit)"
# The flaky gate reads the JSON report, so the config's own reporter list
# has to stay: a --reporter argument would replace it.
assert_not_contains "no entry passes --reporter" "--reporter" "$jobs_text"

finish

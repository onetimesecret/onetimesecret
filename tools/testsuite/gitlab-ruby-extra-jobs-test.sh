#!/usr/bin/env bash
#
# tools/testsuite/gitlab-ruby-extra-jobs-test.sh
#
# Asserts that the GitLab jobs for the host proxy wire check, the migration
# tests and the Ruby preview (.gitlab/ci/ruby.yml) are selected for the
# events their GitHub jobs run on, pin the versions those jobs pin, and keep
# every step that decides a GitHub job's verdict.
#
# WHAT THIS PROTECTS
#
# Each of these jobs is a second copy of a GitHub job (ci.yml's
# host-proxy-wire, migration-tests.yml, ruby-4-preview.yml), and the GitHub
# copy is switched off once the GitLab one runs. From then on a difference
# shows nowhere: a path missing from the migrations list is a merge request
# that changes a migration and gets no migration job, in a green pipeline.
#
#   * Selection. The migrations path list is the workflow's `paths:` with
#     the `/**` rewrite (migration plan §4.4), and the rule set is the
#     workflow's three triggers. A `changes` rule without the merge request
#     condition is true in every tag pipeline.
#   * Pins. The Caddy release and the preview Ruby are literals in two
#     places each on the GitLab side and one on the GitHub side.
#   * The preview's warning. The preview jobs may fail with one exit status
#     and show a warning. If that status were 1, or were allowed on another
#     job, a broken job would pass. The pin, the image and the cache prefix
#     must name one Ruby: with the default image the preview would test the
#     Ruby everything else already tests, and say so in green.
#   * Verdict steps. Each job's `script:` is the command that carries the
#     GitHub job's steps; bin/ci prepare leaves the bundle to
#     bin/ci ruby-preview in the preview lanes, because Bundler refuses the
#     lockfile until the pin has run.
#
# The commands themselves are executed against stand-ins by
# tools/ci/tests/ruby-preview-test.sh, tools/ci/tests/concurrent-boot-test.sh
# and tools/host-seam/tests/wire-fixture-test.sh. The lane table and the
# rule that every job has rules are in gitlab-rules-paths-test.sh.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

CI_WORKFLOW="${REPO_ROOT}/.github/workflows/ci.yml"
MIGRATIONS_WORKFLOW="${REPO_ROOT}/.github/workflows/migration-tests.yml"
PREVIEW_WORKFLOW="${REPO_ROOT}/.github/workflows/ruby-4-preview.yml"
RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
RUBY_JOBS="${REPO_ROOT}/.gitlab/ci/ruby.yml"
WIRE_FIXTURE="${REPO_ROOT}/tools/host-seam/wire-fixture.sh"
CONCURRENT_BOOT="${REPO_ROOT}/tools/ci/concurrent-boot.sh"
RUBY_PREVIEW="${REPO_ROOT}/tools/ci/ruby-preview.sh"

printf '%s\n' "$ASSERT_SUITE"

for file in "$CI_WORKFLOW" "$MIGRATIONS_WORKFLOW" "$PREVIEW_WORKFLOW" "$RULES" "$RUBY_JOBS" \
  "$WIRE_FIXTURE" "$CONCURRENT_BOOT" "$RUBY_PREVIEW"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# --- GitLab side --------------------------------------------------------------

# The items of one path list under `.changes` in rules.yml, unquoted.
gitlab_list() { # <name>
  awk -v key="$1" '
    /^[^ #]/ { inside = ($0 == ".changes:") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && (/^[^ #]/ || /^  [^ #]/) { exit }
    on && /^    - / {
      sub(/^    - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$RULES"
}

# One rule set under `.rules` in rules.yml, as written: every line from its
# key to the next rule set's comment or key.
rule_set() { # <name>
  awk -v key="$1" '
    /^[^ #]/ { inside = ($0 == ".rules:") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && (/^[^ #]/ || /^  [^ ]/) { exit }
    on
  ' "$RULES"
}

# One job or template of ruby.yml: from its key to the next top-level key.
gitlab_job() { # <job>
  awk -v job="$1" '
    /^[^ #]/ { on = ($0 == job ":") }
    on
  ' "$RUBY_JOBS"
}

# The lines under one key of a job: to the job's next key, or to the blank
# line or comment that ends the job.
job_block() { # <job> <key>
  gitlab_job "$1" | awk -v key="$2" '
    $0 == "  " key ":" { on = 1; next }
    on && (/^  [^ ]/ || /^#/ || /^$/) { exit }
    on
  '
}

# The value of a one-line key of a job (`  timeout: 10m` gives `10m`).
job_value() { # <job> <key>
  gitlab_job "$1" | awk -v key="$2" 'index($0, "  " key ": ") == 1 { sub(/^  [a-z_]+: /, ""); print; exit }'
}

# "<job> <lane> <overlay> <services>" for every lane ruby.yml runs, with "-"
# for none. The same reading as gitlab-rules-paths-test.sh.
lane_rows() {
  awk '
    function flush(   n, i, names) {
      if (lanes == "") return
      gsub(/[][ ]/, "", lanes)
      n = split(lanes, names, ",")
      for (i = 1; i <= n; i++)
        print job, names[i], (overlay == "" ? "-" : overlay), (services == "" ? "-" : services)
      lanes = ""; overlay = ""; services = ""
    }
    /^[^ #]/ { flush(); job = $0; sub(/:$/, "", job); next }
    /^    LANE: / || /^      - LANE: / { flush(); lanes = $0; sub(/^.*LANE: /, "", lanes); next }
    /^        LANE_OVERLAY: / { overlay = $2; next }
    /^        LANE_EXTRA_SERVICES: / { services = $2; next }
    END { flush() }
  ' "$RUBY_JOBS"
}

# --- GitHub side --------------------------------------------------------------

# One job of a workflow: from its key under `jobs:` to the next job's key.
github_job() { # <workflow> <job>
  awk -v job="$2" '
    /^[^ #]/ { on = 0 }
    /^  [^ #]/ { on = ($0 == "  " job ":") }
    on
  ' "$1"
}

github_timeout() { # <workflow> <job>
  github_job "$1" "$2" | sed -nE 's/^    timeout-minutes: ([0-9]+)$/\1/p'
}

# The items of a list under migration-tests.yml's pull_request trigger.
migration_trigger_list() { # <key: paths|branches>
  awk -v key="$1" '
    /^  [a-z_]+:/ { pr = ($0 == "  pull_request:") }
    pr && $0 == "    " key ":" { on = 1; next }
    on && /^      - / {
      sub(/^      - /, "")
      gsub(/^'\''|'\''$/, "")
      print
      next
    }
    on { exit }
  ' "$MIGRATIONS_WORKFLOW"
}

# The events a workflow runs on: the keys under its top-level `on:`.
workflow_events() { # <workflow>
  awk '
    /^[^ #]/ { on = ($0 == "on:") }
    on && /^  [a-z_]+:/ { sub(/^  /, ""); sub(/:.*$/, ""); print }
  ' "$1" | sort | tr '\n' ' '
}

# The lane and overlay pairs ruby-4-preview.yml runs, "<lane> <overlay>" with
# "-" for none: the `lane:` of each run-test-lane step and of each matrix
# row, with the row's `overlay:`. The matrix job's own step passes
# expressions, which are not lanes.
preview_pairs() {
  awk '
    function flush() { if (lane != "") print lane, (overlay == "" ? "-" : overlay); lane = ""; overlay = "" }
    /^ +lane: / { flush(); if ($2 !~ /^\$/) lane = $2; next }
    /^ +overlay: / { if (lane != "" && $2 !~ /^\$/) { overlay = $2; gsub(/'\''/, "", overlay) } next }
    END { flush() }
  ' "$PREVIEW_WORKFLOW" | sort
}

# --- helpers --------------------------------------------------------------------

# GitHub's `/**` (any depth) is GitLab's `/**/*`.
for_gitlab() { sed 's|/\*\*$|/**/*|'; }
count() { printf '%s' "$1" | grep -c ''; }
minutes() { printf '%s' "${1%m}"; }

# Prints the single value a sed -nE expression extracts from a file, or
# nothing when it matches no line or more than one distinct value.
only() { # <sed-expression> <file>
  local values
  values="$(sed -nE "$1" "$2" | sort -u)"
  [ "$(count "$values")" -eq 1 ] && printf '%s' "$values"
}

at_least_github() { # <label> <gitlab timeout, like 10m> <github minutes>
  local ok=false
  [ -n "$3" ] && [ "$(minutes "$2")" -ge "$3" ] 2> /dev/null && ok=true
  assert_eq "$1 (GitLab ${2}, GitHub ${3:-?} minutes)" true "$ok"
}

# ==============================================================================
# Selection
# ==============================================================================

protects "rules.yml migrations selects what migration-tests.yml's paths select"
github_paths="$(migration_trigger_list paths)"
assert_at_least "migration-tests.yml paths extracted" 9 "$(count "$github_paths")" "patterns"
# An entry under .github/ is the `ci` list on GitLab. That is right for the
# workflow's own file and for a composite action, and for nothing else: a
# script path dropped this way would stop selecting the jobs.
assert_eq "the only .github/ entries are the workflow itself and composite actions" \
  ".github/workflows/migration-tests.yml" \
  "$(printf '%s\n' "$github_paths" | grep '^\.github/' | grep -v '^\.github/actions/')"
assert_eq "rules.yml migrations is the workflow's paths without .github/ entries, /** rewritten to /**/*" \
  "$(printf '%s\n' "$github_paths" | grep -v '^\.github/' | for_gitlab)" "$(gitlab_list migrations)"

protects "the migration jobs run for the workflow's three triggers and no other pipeline"
assert_eq "migration-tests.yml runs on its schedule, on pull requests and on dispatch" \
  "pull_request schedule workflow_dispatch " "$(workflow_events "$MIGRATIONS_WORKFLOW")"
# `rel/*` on GitHub is one path segment: its `*` does not match a slash.
branches="$(migration_trigger_list branches | sed -e 's|/|\\/|g' -e 's|\*|[^\\/]+|g' | paste -sd '|' -)"
assert_matches "migration-tests.yml base branches extracted" '^main\|develop\|rel' "$branches"
merge_request="\$CI_PIPELINE_SOURCE == \"merge_request_event\" && \$CI_MERGE_REQUEST_TARGET_BRANCH_NAME =~ /^(${branches})\$/"
# The whole set: a rule added to it (a tag, a push) or a `changes` that lost
# its merge request condition is a difference from the workflow.
assert_eq "the migrations rule set: not weekly; a merge request into those branches that changes the pipeline or a migration path; schedules and manual runs" "\
    - !reference [.rules, not-weekly]
    - if: '${merge_request}'
      changes: !reference [.changes, ci]
    - if: '${merge_request}'
      changes: !reference [.changes, migrations]
    - if: '\$CI_PIPELINE_SOURCE =~ /^(schedule|web|api)\$/'" "$(rule_set migrations)"

protects "each job uses the rule set of its GitHub job, and no rule of its own beside it"
assert_contains "ci.yml host-proxy-wire runs on the ruby filter" \
  "    if: needs.changes.outputs.ruby == 'true'" "$(github_job "$CI_WORKFLOW" host-proxy-wire)"
assert_eq "ruby-4-preview.yml runs on its schedule and on dispatch" \
  "schedule workflow_dispatch " "$(workflow_events "$PREVIEW_WORKFLOW")"
for pair in host-proxy-wire:ruby-lanes .ruby-preview:nightly-only; do
  assert_eq "${pair%%:*} rules are ${pair##*:} and nothing else" \
    "    - !reference [.rules, ${pair##*:}]" "$(job_block "${pair%%:*}" rules)"
done
# The migration jobs are in the test stage, so a draft's pipeline skips them.
for job in ruby-migration-lanes ruby-migration-concurrent-boot; do
  assert_eq "${job} rules are full-suite, then migrations" "\
    - !reference [.rules, full-suite]
    - !reference [.rules, migrations]" "$(job_block "$job" rules)"
done
# `extends` merges in order and the last entry wins: with .ruby-preview
# first, a preview job would take the default image and the rubocop job's
# rules.
assert_eq "ruby-preview-rubocop is the rubocop job with the preview template last" \
  "[rubocop, .ruby-preview]" "$(job_value ruby-preview-rubocop extends)"
assert_eq "ruby-preview-lanes is the lane template with the preview template last" \
  "[.lane, .ruby-preview]" "$(job_value ruby-preview-lanes extends)"
for job in ruby-preview-rubocop ruby-preview-lanes; do
  assert_eq "${job} has no rules of its own" "" "$(job_block "$job" rules)"
  assert_eq "${job} names no image of its own" "" "$(job_value "$job" image)"
done

protects "the nightly Valkey lanes run on every line of docker/valkey-versions.conf but the default, and only at night"
assert_eq "valkey-lanes rules are nightly-only and nothing else" \
  "    - !reference [.rules, nightly-only]" "$(job_block valkey-lanes rules)"
listed="$(awk '/^#/ || NF == 0 || $2 == "default" { next } { printf "%s%s", sep, "\x27" $1 "\x27"; sep = ", " }' "${REPO_ROOT}/docker/valkey-versions.conf")"
assert_matches "the list has lines beside the default" "^'[0-9]" "$listed"
assert_contains "the matrix has the lines of the list" "VALKEY_LINE: [${listed}]" "$(gitlab_job valkey-lanes)"

# ==============================================================================
# Pins
# ==============================================================================

protects "GitLab and GitHub run the wire check against the same Caddy release"
github_caddy="$(only 's/^ +docker pull caddy:([0-9]+\.[0-9]+\.[0-9]+)$/\1/p' "$CI_WORKFLOW")"
assert_matches "ci.yml pulls one Caddy version" '^[0-9]+\.[0-9]+\.[0-9]+$' "$github_caddy"
caddy_image="$(only "s/^CADDY_IMAGE='(.*)'\$/\\1/p" "$WIRE_FIXTURE")"
assert_matches "wire-fixture.sh names its Caddy image by digest" \
  '^caddy:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$' "$caddy_image"
caddy_tag="${caddy_image#caddy:}"
assert_eq "wire-fixture.sh's Caddy release is ci.yml's" "$github_caddy" "${caddy_tag%%@*}"

protects "the preview image, the version beside it, the cache prefix and the GitHub pin name one Ruby"
github_preview="$(only 's/^ +run: \.github\/scripts\/pin-ruby-version\.sh ([0-9.]+)$/\1/p' "$PREVIEW_WORKFLOW")"
assert_matches "ruby-4-preview.yml pins one Ruby version" '^[0-9]+\.[0-9]+\.[0-9]+$' "$github_preview"
preview_image="$(job_value .ruby-preview image)"
assert_matches "the preview image is an exact Ruby patch release, by digest" \
  '^ruby:[0-9]+\.[0-9]+\.[0-9]+-[a-z]+@sha256:[0-9a-f]{64}$' "$preview_image"
preview_tag="${preview_image#ruby:}"
preview_tag="${preview_tag%%@*}"
assert_eq "the preview image's Ruby is ruby-4-preview.yml's" "$github_preview" "${preview_tag%%-*}"
assert_eq "RUBY_PREVIEW_VERSION is ruby-4-preview.yml's" "    RUBY_PREVIEW_VERSION: '${github_preview}'" \
  "$(job_block .ruby-preview variables)"
default_image="$(job_value .ruby-job image)"
default_tag="${default_image#ruby:}"
default_tag="${default_tag%%@*}"
# The preview varies the Ruby and nothing else, so the same Debian release.
assert_eq "the preview image is on the default image's Debian release" "${default_tag#*-}" "${preview_tag#*-}"
assert_eq "the default image's Ruby is .ruby-version's" "$(tr -d '[:space:]' < "${REPO_ROOT}/.ruby-version")" \
  "${default_tag%%-*}"
# bin/lint version-pins compares the first Ruby image of this file
# with .ruby-version. The preview image, which never matches, stays below.
assert_eq "the first Ruby image in ruby.yml is the default one" "  image: ${default_image}" \
  "$(grep -E '^ *image: *ruby:' "$RUBY_JOBS" | head -n 1)"
assert_eq "ruby.yml names two images: the default and the preview" 2 "$(grep -cE '^ *image:' "$RUBY_JOBS")"

protects "the preview's gems are cached apart from the default Ruby's"
default_prefix="$(gitlab_job .ruby-job | sed -nE 's/^      prefix: (.+)$/\1/p')"
preview_prefix="$(gitlab_job .ruby-preview | sed -nE 's/^      prefix: (.+)$/\1/p')"
assert_matches "the default cache prefix extracted" '^bundle-' "$default_prefix"
assert_eq "the preview cache prefix names the preview image's Ruby and Debian release" \
  "bundle-ruby-${preview_tag}" "$preview_prefix"
ok=false
[ -n "$preview_prefix" ] && [ "$preview_prefix" != "$default_prefix" ] && ok=true
assert_eq "the preview cache prefix is not the default one" true "$ok"

# ==============================================================================
# The preview's warning
# ==============================================================================

protects "the preview jobs may fail with one exit status, which only bin/ci ruby-preview's advisory steps produce"
assert_eq ".ruby-preview allows exit codes, not every failure" "    exit_codes: 90" "$(job_block .ruby-preview allow_failure)"
allowed="$(job_block .ruby-preview allow_failure | sed -nE 's/^    exit_codes: ([0-9]+)$/\1/p')"
assert_eq "the allowed exit status is bin/ci ruby-preview's advisory status" \
  "$(only 's/^ADVISORY_STATUS=([0-9]+)$/\1/p' "$RUBY_PREVIEW")" "$allowed"
# 1 is a failed pin, a failed test and the lane runner's generic failure;
# 64 to 78 are the lane runner's own errors (tests/lanes/run).
ok=false
[ -n "$allowed" ] && [ "$allowed" -gt 1 ] && { [ "$allowed" -lt 64 ] || [ "$allowed" -gt 78 ]; } && ok=true
assert_eq "the allowed exit status (${allowed:-none}) is not 1 and is outside the lane runner's 64 to 78" true "$ok"
assert_eq "no other job in ruby.yml may fail" 1 "$(grep -cE '^ *allow_failure:' "$RUBY_JOBS")"

# ==============================================================================
# Verdict steps
# ==============================================================================

protects "host-proxy-wire runs the wire check and keeps the evidence the GitHub job uploads"
github_wire="$(github_job "$CI_WORKFLOW" host-proxy-wire)"
# shellcheck disable=SC2016 # the workflow's own text, matched as written
assert_contains "ci.yml runs proxy-wire.py's fixture mode with the provisioned binary" \
  'python3 tools/host-seam/proxy-wire.py fixture --caddy "$PWD/tmp/host-proxy-wire/caddy"' "$github_wire"
assert_eq "host-proxy-wire's script is the command that provisions Caddy and runs the check" \
  "    - bin/host-seam wire-fixture" "$(job_block host-proxy-wire script)"
assert_eq "host-proxy-wire starts a daemon for the image pull, and nothing else" "\
    - bin/ci toolchain
    - bin/ci docker up" "$(job_block host-proxy-wire before_script)"
assert_eq "host-proxy-wire waits on no job" "[]" "$(job_value host-proxy-wire needs)"
github_evidence="$(printf '%s\n' "$github_wire" | sed -nE 's/^            (tmp\/host-proxy-wire\/.+)$/\1/p')"
assert_at_least "ci.yml host-proxy-wire evidence paths extracted" 3 "$(count "$github_evidence")" "paths"
assert_eq "host-proxy-wire keeps the GitHub job's evidence files" "$github_evidence" \
  "$(job_block host-proxy-wire artifacts | sed -nE 's/^      - (tmp\/host-proxy-wire\/.+)$/\1/p')"
assert_eq "host-proxy-wire keeps them as long as GitHub does" \
  "$(printf '%s\n' "$github_wire" | sed -nE 's/^          retention-days: ([0-9]+)$/\1/p') days" \
  "$(job_block host-proxy-wire artifacts | sed -nE 's/^    expire_in: (.+)$/\1/p')"
assert_contains "host-proxy-wire keeps them when the check fails" "    when: always" \
  "$(job_block host-proxy-wire artifacts)"
at_least_github "host-proxy-wire has at least the GitHub job's time" \
  "$(job_value host-proxy-wire timeout)" "$(github_timeout "$CI_WORKFLOW" host-proxy-wire)"

protects "the migration lanes are the workflow's two, set up as its jobs are: gems, no frontend build, no node modules"
rows="$(lane_rows)"
assert_eq "ruby-migration-lanes runs the lanes migration-tests.yml runs" \
  "$(sed -nE 's/^ +lane: ([a-z0-9-]+)$/\1/p' "$MIGRATIONS_WORKFLOW" | sort)" \
  "$(printf '%s\n' "$rows" | awk '$1 == "ruby-migration-lanes" { print $2 }' | sort)"
# The lane template waits for frontend-build, which is absent from a merge
# request pipeline that only a migration path selected.
assert_eq "ruby-migration-lanes waits on no job" "[]" "$(job_value ruby-migration-lanes needs)"
setups="$(grep -c 'uses: ./.github/actions/setup-ruby-test-env' "$MIGRATIONS_WORKFLOW")"
assert_at_least "migration-tests.yml Ruby setups found" 3 "$setups" "setup steps"
assert_eq "no migration-tests.yml job downloads the frontend build" "$setups" \
  "$(grep -c "download-artifacts: 'false'" "$MIGRATIONS_WORKFLOW")"
assert_eq "no migration-tests.yml job sets up Node" 0 "$(grep -cE 'setup-node|pnpm' "$MIGRATIONS_WORKFLOW")"
assert_eq "ruby-migration-lanes prepares the checkout, etc/ and the bundle" \
  "    LANE_PREPARE_STEPS: checkout etc bundle" "$(job_block ruby-migration-lanes variables)"
assert_contains "the lane template passes the prepare steps" \
  "    - bin/ci prepare \$LANE_PREPARE_STEPS" "$(job_block .lane before_script)"
assert_eq "ruby-migration-lanes runs the lane template's script" "" "$(job_block ruby-migration-lanes script)"
github_lane_minutes="$(printf '%s\n%s\n' "$(github_timeout "$MIGRATIONS_WORKFLOW" migration-tests-sqlite)" \
  "$(github_timeout "$MIGRATIONS_WORKFLOW" migration-tests-postgres)" | sort -n | tail -n 1)"
at_least_github "ruby-migration-lanes has at least the longer GitHub job's time" \
  "$(job_value ruby-migration-lanes timeout)" "$github_lane_minutes"
assert_eq "ruby-migration-lanes keeps its results as long as GitHub does" \
  "$(only 's/^          retention-days: ([0-9]+)$/\1/p' "$MIGRATIONS_WORKFLOW") days" \
  "$(job_block ruby-migration-lanes artifacts | sed -nE 's/^    expire_in: (.+)$/\1/p')"

protects "the concurrent-boot job starts the GitHub job's services and runs its boots: as many, against the same database, with the same script"
github_boot="$(github_job "$MIGRATIONS_WORKFLOW" migration-tests-concurrent)"
assert_eq "ruby-migration-concurrent-boot's script is the command that carries the GitHub job's steps" \
  "    - bin/ci concurrent-boot" "$(job_block ruby-migration-concurrent-boot script)"
github_services="$(printf '%s\n' "$github_boot" | sed -nE 's/^        run: docker compose -f compose\.test\.yml up --wait -d (.+)$/\1/p')"
assert_matches "migration-tests-concurrent's services extracted" '^[a-z ]+$' "$github_services"
assert_eq "ruby-migration-concurrent-boot starts those services and installs the bundle" "\
    - bin/ci toolchain
    - bin/ci docker up
    - bin/ci services up ${github_services}
    - bin/ci prepare checkout etc bundle" "$(job_block ruby-migration-concurrent-boot before_script)"
assert_eq "ruby-migration-concurrent-boot waits on no job" "[]" "$(job_value ruby-migration-concurrent-boot needs)"
at_least_github "ruby-migration-concurrent-boot has at least the GitHub job's time" \
  "$(job_value ruby-migration-concurrent-boot timeout)" "$(github_timeout "$MIGRATIONS_WORKFLOW" migration-tests-concurrent)"
loops="$(printf '%s\n' "$github_boot" | sed -nE 's/^ +for i in \{1\.\.([0-9]+)\}; do$/\1/p' | tr '\n' ' ')"
assert_matches "migration-tests-concurrent's two loops extracted" '^[0-9]+ [0-9]+ $' "$loops"
assert_eq "bin/ci concurrent-boot boots as many at once, and as many in a row" "$loops" \
  "$(only 's/^BOOTS=([0-9]+)$/\1/p' "$CONCURRENT_BOOT") $(only 's/^REPEATS=([0-9]+)$/\1/p' "$CONCURRENT_BOOT") "
database="$(printf '%s\n' "$github_boot" | sed -nE "s/^.*-c 'CREATE DATABASE ([a-z_]+)'\$/\\1/p")"
assert_matches "migration-tests-concurrent's database extracted" '^[a-z_]+$' "$database"
assert_eq "bin/ci concurrent-boot uses that database" "$database" "$(only 's/^DATABASE=([a-z_]+)$/\1/p' "$CONCURRENT_BOOT")"
# Step-level env of the GitHub boot steps, as `export NAME=value` here.
# AUTH_DATABASE_URL is written with ${DATABASE} in the command.
github_env="$(printf '%s\n' "$github_boot" |
  sed -nE 's/^          (RACK_ENV|AUTHENTICATION_MODE|AUTH_DATABASE_URL|REDIS_URL): (.+)$/\1=\2/p' | sort -u)"
assert_eq "migration-tests-concurrent gives its boots four variables" 4 "$(count "$github_env")"
assert_eq "bin/ci concurrent-boot exports the GitHub boot steps' environment" "$github_env" \
  "$(sed -nE "s/^export (RACK_ENV|AUTHENTICATION_MODE|AUTH_DATABASE_URL|REDIS_URL)=[\"']?([^\"']+)[\"']?\$/\\1=\\2/p" "$CONCURRENT_BOOT" |
    sed "s/\${DATABASE}/${database}/" | sort -u)"
# The boot script: the lines of the GitHub step's first `ruby -e`, and the
# lines of BOOT_SCRIPT, without indentation and blank lines.
ruby_lines() { sed -E 's/^ +//' | grep -v '^$'; }
github_script="$(printf '%s\n' "$github_boot" |
  awk '/bundle exec ruby -e .$/ && !seen { on = 1; seen = 1; next } on && /^ *. 2>&1/ { exit } on' | ruby_lines)"
assert_at_least "migration-tests-concurrent's boot script extracted" 4 "$(count "$github_script")" "lines"
assert_eq "bin/ci concurrent-boot's boot is the GitHub step's Ruby script" "$github_script" \
  "$(awk '/^BOOT_SCRIPT=.$/ { on = 1; next } on && /^.$/ { exit } on' "$CONCURRENT_BOOT" | ruby_lines)"

protects "the preview runs RuboCop and the workflow's ten lane and overlay pairs, each through bin/ci ruby-preview"
github_pairs="$(preview_pairs)"
assert_at_least "ruby-4-preview.yml lane and overlay pairs extracted" 10 "$(count "$github_pairs")" "pairs"
assert_eq "ruby-preview-lanes runs the pairs ruby-4-preview.yml runs" "$github_pairs" \
  "$(printf '%s\n' "$rows" | awk '$1 == "ruby-preview-lanes" { print $2, $3 }' | sort)"
# shellcheck disable=SC2016 # GitLab CI variables, matched as ruby.yml writes them
{
  assert_eq "ruby-preview-rubocop's script is the pin, the version check, the install and RuboCop" \
    '    - bin/ci ruby-preview $RUBY_PREVIEW_VERSION rubocop' "$(job_block ruby-preview-rubocop script)"
  assert_eq "ruby-preview-lanes' script is the pin, the version check, the install and the lane" \
    '    - bin/ci ruby-preview $RUBY_PREVIEW_VERSION lane $LANE $LANE_OVERLAY' "$(job_block ruby-preview-lanes script)"
}
# bin/ci prepare with no step would install the bundle before the pin, under
# a Ruby the lockfile does not name, and fail the job outside the advisory
# steps.
assert_eq "ruby-preview-lanes leaves the bundle to bin/ci ruby-preview" \
  "    LANE_PREPARE_STEPS: checkout etc pnpm" "$(job_block ruby-preview-lanes variables)"
# The lane template also takes ruby-bundle's gems, which are built for the
# default Ruby.
assert_eq "ruby-preview-lanes takes the frontend build, and no gems of the default Ruby" "\
    - job: frontend-build
      artifacts: true" "$(job_block ruby-preview-lanes needs)"
assert_eq "ruby-4-preview.yml writes no RSpec results" 0 "$(grep -cE '^ +results-file:' "$PREVIEW_WORKFLOW")"
assert_not_contains "ruby-preview-lanes keeps no RSpec results" "rspec" "$(job_block ruby-preview-lanes artifacts)"
assert_contains "ruby-preview-lanes keeps the lane's logs" "tmp/lanes/*/*/last.log" \
  "$(job_block ruby-preview-lanes artifacts)"
github_preview_lane_minutes="$(sed -nE 's/^    timeout-minutes: ([0-9]+)$/\1/p' "$PREVIEW_WORKFLOW" | sort -n | tail -n 1)"
at_least_github "the lane template has at least the longest preview job's time" \
  "$(job_value .lane timeout)" "$github_preview_lane_minutes"
at_least_github "the rubocop job has at least the preview lint job's time" \
  "$(job_value rubocop timeout)" "$(github_timeout "$PREVIEW_WORKFLOW" ruby-lint)"
assert_eq "ruby-preview-rubocop keeps its results as long as GitHub does" \
  "$(github_job "$PREVIEW_WORKFLOW" ruby-lint | sed -nE 's/^          retention-days: ([0-9]+)$/\1/p') days" \
  "$(job_block ruby-preview-rubocop artifacts | sed -nE 's/^    expire_in: (.+)$/\1/p')"

finish

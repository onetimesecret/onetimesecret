#!/usr/bin/env bash
#
# tools/testsuite/gitlab-image-jobs-test.sh
#
# Asserts that the image jobs in .gitlab/ci/images.yml, and the bin/oci
# commands they call, select and run what the GitHub jobs they replace
# select and run: check-oci-image in ci.yml and container-e2e-tests in
# e2e.yml.
#
# WHAT THIS PROTECTS
#
# A job that rules:changes leaves out is absent from the pipeline, and the
# pipeline is green without it. So the three path lists these jobs use must
# stay copies of their GitHub filters (with `/**` written `/**/*`, plan §7,
# S3 results), and each job must use the rule set that names its lists.
#
# One job builds the image and the others pull it. A job that `needs` a job
# missing from the pipeline makes GitLab refuse to create the pipeline, so
# the build job's rules must cover every consumer's. A consumer that skipped
# `bin/oci pull`, or did not take the build job's artifacts, would have no
# image reference, or one that is not this pipeline's.
#
# The logic of both GitHub jobs is inline in a workflow and in a composite
# action, and those keep running until the GitHub workflows are disabled.
# Until then there are two copies of every number and name that decides a
# verdict: the Valkey image, the build arguments, the wait budget, the
# container settings of each e2e lane, the flaky gate. A change to one copy
# only would make the two hosts test different things, and nothing else
# fails when that happens.
#
# The expected values are lines of shell and YAML, matched as they are
# written, so many single-quoted strings below contain a literal `$`.
# shellcheck disable=SC2016
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

ROOT_CONFIG="${REPO_ROOT}/.gitlab-ci.yml"
CI_WORKFLOW="${REPO_ROOT}/.github/workflows/ci.yml"
E2E_WORKFLOW="${REPO_ROOT}/.github/workflows/e2e.yml"
RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
IMAGES="${REPO_ROOT}/.gitlab/ci/images.yml"
COMPOSE_TEST="${REPO_ROOT}/compose.test.yml"
COMPOSE_E2E="${REPO_ROOT}/compose.e2e.yml"
PLAYWRIGHT_CONFIG="${REPO_ROOT}/e2e/playwright.config.ts"
OCI_LIB="${REPO_ROOT}/tools/oci/lib.sh"
OCI_STAGE="${REPO_ROOT}/tools/oci/stage.sh"
OCI_SMOKE="${REPO_ROOT}/tools/oci/smoke.sh"
OCI_E2E="${REPO_ROOT}/tools/oci/e2e.sh"
OCI_README="${REPO_ROOT}/tools/oci/README.md"
SHELL_LINT="${REPO_ROOT}/tools/lint/shell.sh"

printf '%s\n' "$ASSERT_SUITE"

for file in "$ROOT_CONFIG" "$CI_WORKFLOW" "$E2E_WORKFLOW" "$RULES" "$IMAGES" "$COMPOSE_TEST" "$COMPOSE_E2E" \
  "$PLAYWRIGHT_CONFIG" "$OCI_LIB" "$OCI_STAGE" "$OCI_SMOKE" "$OCI_E2E" "$OCI_README" "$SHELL_LINT"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# The patterns of one dorny/paths-filter filter in a workflow, one per line,
# unquoted. Filters are 12-space keys inside the `filters: |` block, their
# patterns 14-space list items.
github_filter() { # <workflow> <name>
  awk -v key="$2" '
    $0 == "            " key ":" { on = 1; next }
    on && /^            [a-z_]+:$/ { exit }
    on && /^      - name: / { exit }
    on && /^              - / {
      sub(/^              - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$1"
}

# The items of one list under `.changes` of rules.yml, unquoted.
gitlab_list() { # <name>
  awk -v key="$1" '
    /^[^ #]/ { inside = ($0 == ".changes:") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && /^ {0,2}[^ #]/ { exit }
    on && /^    - / {
      sub(/^    - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "$RULES"
}

# One rule set of rules.yml as written, without comments: every line from
# its key to the next key at its depth.
rule_set() { # <name>
  awk -v key="$1" '
    /^[^ #]/ { inside = ($0 == ".rules:") }
    inside && $0 == "  " key ":" { on = 1; next }
    on && /^ *#/ { next }
    on && /^ {0,2}[^ ]/ { exit }
    on
  ' "$RULES"
}

# One job of a GitLab CI file: from its key to the next top-level key.
gitlab_job() { # <file> <job>
  awk -v job="$2" '
    /^[^ #]/ { on = ($0 == job ":") }
    on
  ' "$1"
}

# The lines under one key of a job in images.yml, without comments.
job_block() { # <job> <key>
  gitlab_job "$IMAGES" "$1" | awk -v key="$2" '
    $0 == "  " key ":" { on = 1; next }
    on && /^ *#/ { next }
    on && /^    / { print; next }
    on { exit }
  '
}

# The value of a one-line key of a job in images.yml.
job_value() { # <job> <key>
  gitlab_job "$IMAGES" "$1" | sed -n "s/^  $2: //p"
}

# One job of a GitHub workflow: from its key to the next job.
github_job() { # <workflow> <job>
  awk -v job="$2" '
    /^  [A-Za-z0-9_-]+:$/ { on = ($0 == "  " job ":") }
    on
  ' "$1"
}

# Every file GitLab reads jobs from: the root file and what it includes.
ci_files() { printf '%s\n' "$ROOT_CONFIG" "${REPO_ROOT}"/.gitlab/ci/*.yml; }

# Prints the single value a sed -nE expression extracts from stdin, or
# nothing when it matches no line or more than one.
only() { # <sed-expression>
  local values
  values="$(sed -nE "$1")"
  [ "$(printf '%s' "$values" | grep -c '')" -eq 1 ] && printf '%s' "$values"
}

# GitHub's `/**` (any depth) is GitLab's `/**/*`.
for_gitlab() { sed 's|/\*\*$|/**/*|'; }

count() { printf '%s' "$1" | grep -c ''; }

# The `jq -r '...'` programs of a file, one per line, whitespace collapsed.
jq_programs() { tr '\n' ' ' < "$1" | grep -oE "jq -r '[^']*'" | sed -E 's/ +/ /g'; }

protects "the image jobs are part of the pipeline"
assert_contains ".gitlab-ci.yml includes images.yml" "  - local: .gitlab/ci/images.yml" "$(cat "$ROOT_CONFIG")"
assert_eq "images.yml defines the build job and the jobs that run the image" "\
image-build
container-validation
container-lite
container-e2e" "$(sed -nE 's/^([a-z][a-z0-9-]*):$/\1/p' "$IMAGES")"

protects "rules.yml frontend and oci select what ci.yml's filters select for check-oci-image"
github_frontend="$(github_filter "$CI_WORKFLOW" frontend)"
github_oci="$(github_filter "$CI_WORKFLOW" oci)"
assert_at_least "ci.yml frontend filter extracted" 5 "$(count "$github_frontend")" "patterns"
assert_at_least "ci.yml oci filter extracted" 5 "$(count "$github_oci")" "patterns"
assert_eq "rules.yml frontend is ci.yml's filter with /** rewritten to /**/*" \
  "$(printf '%s\n' "$github_frontend" | for_gitlab)" "$(gitlab_list frontend)"
# The action that tests the container is under .github/actions/ on GitHub,
# where a change selects every job. Here it is tools/oci and bin/oci, which
# no other pattern of the list matches (plan §4.4).
assert_eq "rules.yml oci is ci.yml's filter, rewritten, then tools/oci and bin/oci" \
  "$(printf '%s\n' "$github_oci" | for_gitlab)
tools/oci/**/*
bin/oci" "$(gitlab_list oci)"
# ci.yml: `needs.changes.outputs.oci == 'true' || needs.changes.outputs.frontend == 'true'`.
check_if="$(github_job "$CI_WORKFLOW" check-oci-image | grep -F 'needs.changes.outputs.')"
for name in oci frontend; do
  assert_contains "ci.yml's check-oci-image runs on its ${name} filter" \
    "needs.changes.outputs.${name} == 'true'" "$check_if"
done
assert_eq "check-oci-image runs on those two filters and no other" 2 \
  "$(printf '%s' "$check_if" | grep -o 'needs\.changes\.outputs\.' | grep -c '')"
assert_eq "container-image is not-weekly, then the pipeline, oci, frontend and image-jobs lists" "\
    - !reference [.rules, not-weekly]
    - changes: !reference [.changes, ci]
    - changes: !reference [.changes, oci]
    - changes: !reference [.changes, frontend]
    - changes: !reference [.changes, image-jobs]" "$(rule_set container-image)"

protects "a change to what the image installs its gems from, or to what its build context leaves out, boots the image before it merges"
# The Dockerfile's dependencies stage copies the Ruby version and the two gem
# manifests and installs from them, and .dockerignore decides what the other
# COPY steps see. A gem or Ruby bump changes the image and touches no other
# path of the oci list: without these entries the first boot of the changed
# image was the nightly pipeline's, after the merge.
manifests="$(sed -nE 's/^COPY (\.ruby-version Gemfile Gemfile\.lock) \.\/$/\1/p' "${REPO_ROOT}/Dockerfile" | tr ' ' '\n')"
assert_eq "the Dockerfile's dependencies stage copies the Ruby version and the gem manifests" "\
.ruby-version
Gemfile
Gemfile.lock" "$manifests"
listed() { # <list, one pattern per line> <path>: how many entries are exactly that path
  printf '%s\n' "$1" | grep -cxF -- "$2"
}
while read -r path; do
  assert_eq "rules.yml oci lists ${path}" 1 "$(listed "$(gitlab_list oci)" "$path")"
  assert_eq "ci.yml's oci filter lists ${path}" 1 "$(listed "$github_oci" "$path")"
done <<< "${manifests}
.dockerignore"

protects "rules.yml container-e2e selects what e2e.yml's changes job selects"
github_e2e="$(github_filter "$E2E_WORKFLOW" e2e)"
assert_at_least "e2e.yml e2e filter extracted" 10 "$(count "$github_e2e")" "patterns"
# The filter's entry for GitHub's own workflows is the `ci` list here, which
# the rule set names.
assert_eq "the only .github/ entry of e2e.yml's filter is its workflows" ".github/workflows/**" \
  "$(printf '%s\n' "$github_e2e" | grep '^\.github/')"
assert_eq "rules.yml container-e2e is e2e.yml's filter without .github/, rewritten, then tools/oci" \
  "$(printf '%s\n' "$github_e2e" | grep -v '^\.github/' | for_gitlab)
tools/oci/**/*" "$(gitlab_list container-e2e)"
# Since Dec 15 2026 the list only decides when a merge request offers the
# manual job, and the nightly pipeline runs the lanes against every change:
# it is how the image is built, configured, migrated and installed, its
# dependency manifests and the suite, not the application code.
assert_eq "rules.yml container-e2e is the image's environment, its manifests, the suite and tools/oci" "\
Dockerfile
.dockerignore
docker/**/*
.ruby-version
Gemfile
Gemfile.lock
config.ru
etc/**/*
migrations/**/*
tools/setup/**/*
package.json
pnpm-lock.yaml
pnpm-workspace.yaml
e2e/**/*
tools/oci/**/*" "$(gitlab_list container-e2e)"
assert_eq "e2e.yml has no push trigger" "" "$(grep -E '^  push:' "$E2E_WORKFLOW" || true)"

protects "container e2e is an environment check: automatic in the nightly, tag and manual pipelines, manual in a merge request outside the train, never in the train or on a branch push"
# Since Dec 15 2026. In a merge request the job waits for a click and may
# fail without failing the pipeline; a manual job in the train would hold
# the train up, so the merge request rules leave the train out. A push to a
# branch matches no rule: the lanes run in the nightly after a merge.
mr_outside_train="    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\" && \$CI_MERGE_REQUEST_EVENT_TYPE != \"merge_train\"'"
assert_eq "container-e2e-checks: not-weekly, the nightly, tags, web and API runs, then manual merge request rules for the pipeline, container-e2e and image-jobs lists" "\
    - !reference [.rules, not-weekly]
    - if: '\$PIPELINE_SCHEDULE == \"nightly\"'
    - if: '\$CI_COMMIT_TAG'
    - if: '\$CI_PIPELINE_SOURCE =~ /^(web|api)\$/'
${mr_outside_train}
      changes: !reference [.changes, ci]
      when: manual
      allow_failure: true
${mr_outside_train}
      changes: !reference [.changes, container-e2e]
      when: manual
      allow_failure: true
${mr_outside_train}
      changes: !reference [.changes, image-jobs]
      when: manual
      allow_failure: true" "$(rule_set container-e2e-checks)"
# image-build cannot list container-e2e-checks: its `when: manual` would make
# the build wait for a click too. container-playwright is the same merge
# request rules without `when` and allow_failure.
assert_eq "container-playwright is container-e2e-checks' merge request rules, automatic" \
  "$(rule_set container-e2e-checks | sed -n '/merge_request_event/,$p' | grep -vE '^      (when|allow_failure):')" \
  "$(rule_set container-playwright | sed -n '/merge_request_event/,$p')"
assert_eq "container-playwright starts with not-weekly, then its merge request rules" \
  "    - !reference [.rules, not-weekly]" "$(rule_set container-playwright | head -n 1)"
assert_eq "container-playwright has no other rule" 7 "$(rule_set container-playwright | wc -l | tr -d ' ')"
# In the nightly, tag, web and API pipelines rules:changes is always true, so
# a container-image rule with `changes` and no `if` creates image-build there.
assert_contains "container-image selects on changes alone, which the nightly, tag, web and API pipelines always match" \
  "    - changes: !reference [.changes, ci]" "$(rule_set container-image)"

protects "each job uses the rule set of its GitHub job, and the build job exists wherever a job needs it"
assert_eq "container-validation uses full-suite, then container-image" "\
    - !reference [.rules, full-suite]
    - !reference [.rules, container-image]" "$(job_block container-validation rules)"
# No GitHub job tests the lite image. This one runs in tag pipelines too, whose
# success .github/scripts/gitlab-pipeline-gate.sh waits for before the release
# workflow publishes an image.
assert_eq "container-lite runs where container-validation runs" \
  "$(job_block container-validation rules)" "$(job_block container-lite rules)"
assert_eq "container-e2e uses not-draft, then container-e2e-checks" "\
    - !reference [.rules, not-draft]
    - !reference [.rules, container-e2e-checks]" "$(job_block container-e2e rules)"
build_rules="$(job_block image-build rules)"
assert_eq "image-build has no need of its own" "[]" "$(job_value image-build needs)"
# Every job, in any CI file, that needs image-build: each line of its rules
# must be a line of image-build's rules.
consumers=0
while read -r file; do
  while read -r job; do
    [ -n "$job" ] || continue
    gitlab_job "$file" "$job" | grep '^    - job: image-build$' > /dev/null || continue
    consumers=$((consumers + 1))
    while IFS= read -r line; do
      # not-draft and full-suite only remove a consumer from a pipeline:
      # image-build may run where its consumers do not (the build stage of a
      # merge request pipeline outside the train).
      case "$line" in
        "    - !reference [.rules, not-draft]" | "    - !reference [.rules, full-suite]") continue ;;
        # container-e2e's own set makes it manual in a merge request; the
        # build takes container-playwright for it, which the section above
        # holds to the same merge request rules.
        "    - !reference [.rules, container-e2e-checks]") line="    - !reference [.rules, container-playwright]" ;;
      esac
      assert_contains "image-build has the rule of ${job}: ${line#    }" "$line" "$build_rules"
    done < <(gitlab_job "$file" "$job" | awk '
      $0 == "  rules:" { on = 1; next }
      on && /^ *#/ { next }
      on && /^    / { print; next }
      on { exit }')
  done < <(sed -nE 's/^([A-Za-z0-9_.][^:]*):$/\1/p' "$file")
done < <(ci_files)
assert_at_least "jobs that need image-build found" 3 "$consumers" "jobs"

protects "a consumer takes the build job's reference and pulls it before it uses the image"
assert_eq "image-build builds and pushes with bin/oci stage" "    - bin/oci stage" "$(job_block image-build script)"
assert_eq "image-build reports the reference where bin/oci stage writes it" \
  "      dotenv: tmp/ci/oci-image.env" "$(job_block image-build artifacts | grep 'dotenv:')"
assert_contains "bin/oci stage writes that file" 'dotenv="${OCI_OUT_DIR}/oci-image.env"' "$(cat "$OCI_STAGE")"
assert_contains "the file is under tmp/ci/" 'OCI_OUT_DIR="${OCI_REPO_ROOT}/tmp/ci"' "$(cat "$OCI_LIB")"
for job in container-validation container-lite container-e2e; do
  assert_eq "${job} needs image-build with its artifacts, which carry the dotenv report" "\
    - job: image-build
      artifacts: true" "$(job_block "$job" needs)"
done
assert_eq "container-validation pulls, then validates" "\
    - bin/oci pull
    - bin/oci smoke" "$(job_block container-validation script)"
assert_eq "container-lite pulls, then builds and tests the lite image, every lane of it" "\
    - bin/oci pull
    - bin/oci lite" "$(job_block container-lite script)"
assert_eq "container-e2e pulls, then runs its lane" "\
    - bin/oci pull
    - bin/oci e2e \$E2E_LANE" "$(job_block container-e2e script)"
for job in image-build container-validation container-lite container-e2e; do
  assert_eq "${job} starts a daemon after installing one" "\
    - bin/ci toolchain
    - bin/ci docker up" "$(job_block "$job" before_script | head -n 2)"
  for key in stage timeout; do
    assert_matches "${job} states its ${key}" '^[a-z0-9]+$' "$(job_value "$job" "$key")"
  done
  assert_eq "${job} extends the image job template" ".image-job" "$(job_value "$job" extends)"
done
# container-e2e is allowed to fail as a manual job in a merge request
# (.rules.container-e2e-checks); no job here allows it in every pipeline.
assert_eq "no image job is allowed to fail in its own definition" "" "$(grep -n 'allow_failure' "$IMAGES" || true)"
assert_contains "the template's jobs talk to the daemon bin/ci docker up starts" \
  "    DOCKER_HOST: unix:///var/run/docker.sock" "$(gitlab_job "$IMAGES" .image-job)"

protects "the registry tag is the pipeline's own, and the cleanup pattern matches it"
assert_contains "the tag is pipeline-<pipeline id>" 'tag="pipeline-${CI_PIPELINE_ID}"' "$(cat "$OCI_STAGE")"
assert_contains "the image is in the project's own registry" 'name="${CI_REGISTRY_IMAGE}/staging"' "$(cat "$OCI_STAGE")"
assert_contains "the documented cleanup pattern is for that prefix" '| Remove tags matching | `pipeline-\d+` |' "$(cat "$OCI_README")"

protects "one Valkey image for the container jobs on both hosts and for the lanes"
valkey_of() { grep -oE 'ghcr\.io/valkey-io/valkey:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}' "$1" | sort -u; }
pinned="$(valkey_of "$OCI_LIB")"
assert_eq "tools/oci/lib.sh pins one Valkey image" 1 "$(count "$pinned")"
assert_eq "it is the image of ci.yml's check-oci-image service" "$(valkey_of "$CI_WORKFLOW")" "$pinned"
assert_eq "it is the image e2e.yml starts" "$(valkey_of "$E2E_WORKFLOW")" "$pinned"
assert_eq "it is the valkey service of compose.test.yml" "$(valkey_of "$COMPOSE_TEST")" "$pinned"
image_of() { grep -oE "$1:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}" "$2" | sort -u; }
for pair in "rabbitmq $COMPOSE_TEST" "axllent/mailpit $COMPOSE_E2E" "axllent/mailpit $E2E_WORKFLOW"; do
  name="${pair%% *}" other="${pair#* }"
  assert_eq "tools/oci/lib.sh pins one ${name}" 1 "$(count "$(image_of "$name" "$OCI_LIB")")"
  assert_eq "it is the ${name} of $(basename "$other")" "$(image_of "$name" "$other")" "$(image_of "$name" "$OCI_LIB")"
done
assert_eq "images.yml names no image of its own" "" "$(grep -nE '^ *(image|services):' "$IMAGES" || true)"

protects "the image is built as the GitHub test jobs build it"
github_args="$(cat "$CI_WORKFLOW" "$E2E_WORKFLOW" | sed -nE 's/^ +(main\.args\.[A-Z_]+=.+)$/\1/p' | sort -u)"
assert_at_least "bake arguments of the GitHub test jobs extracted" 2 "$(count "$github_args")" "arguments"
assert_eq "bin/oci stage sets the arguments ci.yml and e2e.yml set" "$github_args" \
  "$(sed -nE 's/^ +--set (main\.args\.[A-Z_]+=[^ )]+)\)?$/\1/p' "$OCI_STAGE" | sort -u)"
for workflow in "$CI_WORKFLOW" "$E2E_WORKFLOW"; do
  job=check-oci-image
  [ "$workflow" = "$E2E_WORKFLOW" ] && job=container-e2e-tests
  assert_eq "$(basename "$workflow") builds the target main from docker/bake.hcl" "docker/bake.hcl main" \
    "$(github_job "$workflow" "$job" | awk '$1 == "files:" { f = $2 } $1 == "targets:" { print f, $2 }')"
done
assert_contains "bin/oci stage builds from docker/bake.hcl" "bake=(docker buildx bake -f docker/bake.hcl" "$(cat "$OCI_STAGE")"
# OCI_PLATFORM is for a run on a machine of another architecture.
assert_eq "no image job changes the platform: a pipeline builds linux/amd64" "" "$(grep -n 'OCI_PLATFORM' "$IMAGES" || true)"
assert_contains "bin/oci stage pushes the target main" '"${bake[@]}" --push main' "$(cat "$OCI_STAGE")"

protects "the jobs that build or run the linux/amd64 image do not start on an ARM64 runner of a mixed fleet"
# Hosted runner tags name the architecture. A self-managed class tag does
# not: a fleet with ARM64 runners in a class would give them these jobs, and
# an amd64 image neither builds nor runs there without emulation. The .amd64
# map of rules.yml adds the architecture tag for a self-managed class
# (gitlab-rules-paths-test.sh checks the map and its includes).
assert_contains "bin/oci stage builds linux/amd64 unless OCI_PLATFORM says otherwise" \
  'platform="${OCI_PLATFORM:-linux/amd64}"' "$(cat "$OCI_STAGE")"
assert_eq "the image job template selects amd64 in the medium class" "!reference [.amd64, medium]" \
  "$(gitlab_job "$IMAGES" .image-job | sed -n 's/^  tags: //p')"
assert_eq "container-validation selects amd64 in the light Docker class" "!reference [.amd64, light_docker]" \
  "$(job_value container-validation tags)"
for job in image-build container-lite container-e2e; do
  assert_eq "${job} takes the template's runner tags" "" "$(job_value "$job" tags)"
done
assert_eq "no image job names a runner class without the architecture" "" \
  "$(grep -nE '^ +tags: \[' "$IMAGES" || true)"

protects "container validation gives the container what check-oci-image gives it, for as long"
check_job="$(github_job "$CI_WORKFLOW" check-oci-image)"
input() { printf '%s\n' "$check_job" | only "s/^          $1: '([^']+)'\$/\\1/p"; }
assert_eq "smoke waits as many attempts as the job's max-wait-attempts" \
  "WAIT_ATTEMPTS=$(input max-wait-attempts)" "$(grep '^WAIT_ATTEMPTS=' "$OCI_SMOKE")"
assert_eq "smoke waits the job's wait-interval between attempts" \
  "WAIT_INTERVAL=$(input wait-interval)" "$(grep '^WAIT_INTERVAL=' "$OCI_SMOKE")"
assert_eq "smoke publishes the job's port" "PORT=$(input port)" "$(grep '^PORT=' "$OCI_SMOKE")"
endpoints="$(printf '%s\n' "$check_job" | awk '
  /^          test-endpoints: \|$/ { on = 1; next }
  on && /^            / { sub(/^ +/, ""); printf "%s%s", sep, $0; sep = " "; next }
  on { exit }')"
assert_eq "smoke tests the job's test-endpoints" "ENDPOINTS=(${endpoints})" "$(grep '^ENDPOINTS=' "$OCI_SMOKE")"
secrets="$(printf '%s\n' "$check_job" | sed -nE 's/^            ([A-Z0-9_]+)=\$\{\{ env\.[A-Z0-9_]+ \}\}$/\1/p' | tr '\n' ' ')"
assert_at_least "secrets of check-oci-image extracted" 6 "$(printf '%s' "$secrets" | wc -w | tr -d ' ')" "names"
assert_eq "smoke generates the secrets the job passes" "SECRETS=(${secrets% })" "$(grep '^SECRETS=' "$OCI_SMOKE")"

protects "each container e2e lane is e2e.yml's: its auth mode, its suite, its container settings"
github_lanes="$(awk '
  /^          - lane: / { lane = $3 }
  /^            auth_mode: / { mode = $2 }
  /^            suite: / { print lane, mode, $2 }' "$E2E_WORKFLOW")"
assert_at_least "lanes of e2e.yml's matrix extracted" 3 "$(count "$github_lanes")" "lanes"
assert_eq "bin/oci e2e knows the lanes of e2e.yml's matrix, with their auth modes and suites" "$github_lanes" \
  "$(sed -nE 's/^  ([a-z0-9]+)\) AUTH_MODE=([a-z]+) SUITE=([^ ]+) ;;$/\1 \2 \3/p' "$OCI_E2E")"
assert_eq "container-e2e has one job per lane of e2e.yml's matrix" \
  "      - E2E_LANE: [$(printf '%s\n' "$github_lanes" | awk '{ printf "%s%s", sep, $1; sep = ", " }')]" \
  "$(job_block container-e2e parallel | grep 'E2E_LANE')"
# Every `-e NAME[=value]` outside a comment, in order: the shared settings,
# then the full lane's, then the i18n lane's.
docker_env() { grep -v '^ *#' "$1" | grep -oE -- '-e [A-Z][A-Z0-9_]*(=[^ )]*)?'; }
assert_at_least "container settings of e2e.yml extracted" 15 "$(count "$(docker_env "$E2E_WORKFLOW")")" "settings"
assert_eq "bin/oci e2e boots the container with e2e.yml's settings" \
  "$(docker_env "$E2E_WORKFLOW")" "$(docker_env "$OCI_E2E")"
for lane in full i18n; do
  assert_contains "e2e.yml sets the ${lane} lane's settings for that lane only" \
    "if [ \"\$LANE\" = \"${lane}\" ]; then" "$(cat "$E2E_WORKFLOW")"
  assert_contains "bin/oci e2e sets the ${lane} lane's settings for that lane only" \
    "if [ \"\$LANE\" = ${lane} ]; then" "$(cat "$OCI_E2E")"
done

protects "container e2e runs Playwright and the flaky gate as e2e.yml does"
assert_contains "e2e.yml runs the suite through pnpm test:playwright" \
  '          pnpm test:playwright "$SUITE"' "$(cat "$E2E_WORKFLOW")"
# Same command; the `env -u` in front keeps the container's secrets out of it.
assert_contains "bin/oci e2e runs the suite the same way" \
  '  env -u SECRET -u ACCOUNT_ID_SECRET -u AUTH_SECRET pnpm test:playwright "$SUITE"' "$(cat "$OCI_E2E")"
assert_eq "the flaky gate's jq programs are e2e.yml's" "$(jq_programs "$E2E_WORKFLOW")" "$(jq_programs "$OCI_E2E")"
assert_at_least "jq programs of the flaky gate extracted" 2 "$(count "$(jq_programs "$E2E_WORKFLOW")")" "programs"
report="$(sed -nE 's/^ +REPORT=(.+)$/\1/p' "$E2E_WORKFLOW")"
assert_eq "the gate reads the report e2e.yml's gate reads" "REPORT=${report}" "$(grep '^REPORT=' "$OCI_E2E")"
assert_contains "that report is the one the config's JSON reporter writes" \
  "['json', { outputFile: '${report#e2e/}' }]" "$(cat "$PLAYWRIGHT_CONFIG")"
# The JUnit report is converted from the blob report, which the config
# writes whenever CI is set.
assert_contains "the config writes the blob report bin/oci e2e converts" \
  "['blob', { outputDir: 'blob-report' }]" "$(cat "$PLAYWRIGHT_CONFIG")"
assert_eq "bin/oci e2e converts that directory" "BLOB_REPORT=e2e/blob-report" "$(grep '^BLOB_REPORT=' "$OCI_E2E")"
browsers() { sed -e 's/.*playwright install//' -e 's/--with-deps//' | tr -s ' ' '\n' | grep . | sort | tr '\n' ' '; }
assert_eq "container-e2e installs the browsers e2e.yml installs, with their OS packages" \
  "$(grep 'playwright install' "$E2E_WORKFLOW" | browsers)" \
  "$(job_block container-e2e before_script | grep 'playwright install --with-deps' | browsers)"

protects "the jobs have at least the time of their GitHub jobs, and keep what those upload"
minutes() { printf '%s' "${1%m}"; }
github_e2e_timeout="$(github_job "$E2E_WORKFLOW" container-e2e-tests | only 's/^    timeout-minutes: ([0-9]+)$/\1/p')"
github_check_timeout="$(printf '%s\n' "$check_job" | only 's/^    timeout-minutes: ([0-9]+)$/\1/p')"
playwright_timeout="$(only 's/^  globalTimeout: ([0-9]+) \* 60 \* 1000,.*$/\1/p' < "$PLAYWRIGHT_CONFIG")"
assert_matches "e2e.yml's lane timeout extracted" '^[0-9]+$' "$github_e2e_timeout"
assert_matches "ci.yml's check-oci-image timeout extracted" '^[0-9]+$' "$github_check_timeout"
assert_matches "Playwright's globalTimeout extracted" '^[0-9]+$' "$playwright_timeout"
longer() { [ "$(minutes "$1")" -gt "$2" ] 2> /dev/null && echo true || echo false; }
assert_eq "container-e2e has more than e2e.yml's ${github_e2e_timeout} minutes (toolchain, daemon, pull)" true \
  "$(longer "$(job_value container-e2e timeout)" "$github_e2e_timeout")"
assert_eq "container-e2e outlasts Playwright's ${playwright_timeout} minute globalTimeout" true \
  "$(longer "$(job_value container-e2e timeout)" "$playwright_timeout")"
for job in image-build container-validation; do
  assert_eq "${job} has more than check-oci-image's ${github_check_timeout} minutes" true \
    "$(longer "$(job_value "$job" timeout)" "$github_check_timeout")"
done
e2e_artifacts="$(job_block container-e2e artifacts)"
retention="$(sed -nE 's/^ +retention-days: ([0-9]+)$/\1/p' "$E2E_WORKFLOW" | sort -u)"
assert_eq "container-e2e keeps its artifacts as long as e2e.yml does" \
  "    expire_in: ${retention} days" "$(printf '%s\n' "$e2e_artifacts" | grep 'expire_in:')"
assert_contains "container-e2e keeps them from a failed run too" "    when: always" "$e2e_artifacts"
log_dir="$(only 's/^      CONTAINER_LOG_DIR: \$\{\{ github\.workspace \}\}\/(.+)$/\1/p' < "$E2E_WORKFLOW")"
assert_matches "e2e.yml's container log directory extracted" '^tmp/' "$log_dir"
uploads="$(sed -nE 's/^          path: (e2e\/.+)$/\1/p' "$E2E_WORKFLOW")"
assert_at_least "e2e.yml's Playwright uploads extracted" 2 "$(count "$uploads")" "paths"
while read -r path; do
  assert_contains "container-e2e keeps ${path}" "      - ${path%/}/" "$e2e_artifacts"
done <<< "${uploads}
${log_dir}"
assert_eq "bin/oci e2e writes the container logs there" "LOG_DIR=\"\${OCI_REPO_ROOT}/${log_dir}\"" \
  "$(grep '^LOG_DIR=' "$OCI_E2E")"
junit="$(job_block container-e2e variables | sed -n 's/^    PLAYWRIGHT_JUNIT_OUTPUT_FILE: //p')"
assert_matches "container-e2e names a JUnit file under a directory it keeps" '^e2e/test-results/[a-z]+\.xml$' "$junit"
assert_contains "container-e2e reports that file as JUnit" "      junit: ${junit}" "$e2e_artifacts"

protects "the new shell files are held to the strict lint tier"
for glob in 'tools/oci/*.sh' 'tools/oci/**/*.sh'; do
  assert_contains "bin/lint shell's strict tier lists ${glob}" "  \"${glob}\"" "$(cat "$SHELL_LINT")"
done

finish

#!/usr/bin/env bash
#
# tools/testsuite/gitlab-install-lanes-jobs-test.sh
#
# Holds the install and boot lanes in .gitlab/ci/smoke.yml to the GitHub
# workflows they come from.
#
# WHAT THIS PROTECTS
#
# Each lane runs in the weekly pipeline, and in a merge request that changes
# one of its workflow's `paths:` or the lanes' own definition. A path dropped
# from a list in rules.yml, or a job pointed at another list, means a change
# to an install path merges without its lane, and nothing fails: the job is
# simply absent. The lists here are compared with the workflows, and each
# job's rules with the list of its workflow.
#
# These lanes test what a machine with nothing prepared does, so they take no
# bundle cache and no artifact from another job; either would hide a step the
# documented path is missing. And one exit status, a compose smoke that
# skipped its bring-up, is a warning instead of a pass: that status belongs to
# one job only.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
SMOKE="${REPO_ROOT}/.gitlab/ci/smoke.yml"
WORKFLOWS="${REPO_ROOT}/.github/workflows"
COMPOSE_SMOKE_COMMAND="${REPO_ROOT}/tools/ci/compose-smoke.sh"

printf '%s\n' "$ASSERT_SUITE"

for file in "$RULES" "$SMOKE" "$COMPOSE_SMOKE_COMMAND"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# The `paths:` of a workflow's pull_request trigger, one per line, unquoted.
workflow_paths() { # <workflow file name>
  awk '
    /^  pull_request:$/ { pr = 1; next }
    pr && /^  [a-z_]+:/ { exit }
    pr && /^    paths:$/ { on = 1; next }
    on && /^      - / {
      sub(/^      - /, "")
      gsub(/^'\''|'\''$/, "")
      print
      next
    }
    on && !/^ *#/ && NF { exit }
  ' "${WORKFLOWS}/$1"
}

# The items of one list under `.changes` in rules.yml, unquoted.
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

# One job of smoke.yml: from its key to the next top-level key.
smoke_job() { # <job>
  awk -v job="$1" '
    /^[^ #]/ { on = ($0 == job ":") }
    on
  ' "$SMOKE"
}

# A job's own `rules:` entries with their continuation lines.
job_rules() { # <job>
  smoke_job "$1" | awk '
    $0 == "  rules:" { on = 1; next }
    on && /^    / { print; next }
    on { exit }
  '
}

# GitHub's `/**` (any depth) is GitLab's `/**/*`.
for_gitlab() { sed 's|/\*\*$|/**/*|'; }
count() { printf '%s' "$1" | grep -c ''; }

protects "a lane's list in rules.yml is its workflow's paths: a path missing here is a change that merges without the lane"
# The workflow's entry for its own file is not in the list. A change to the
# lanes' definition selects the lane through the `install-lanes` list instead.
while read -r list workflow; do
  github="$(workflow_paths "$workflow" | grep -v "^\.github/workflows/${workflow}\$")"
  gitlab="$(gitlab_list "$list")"
  assert_at_least "${workflow} paths extracted" 5 "$(count "$github")" "paths"
  assert_eq "rules.yml ${list} is ${workflow}'s paths without that file, /** rewritten to /**/*" \
    "$(printf '%s\n' "$github" | for_gitlab)" "$gitlab"
done << 'EOF'
compose-smoke compose-smoke.yml
baremetal-boot baremetal-boot.yml
fresh-clone fresh-clone.yml
installer installer.yml
devcontainer devcontainer-ci.yml
secret-rotation secret-rotation.yml
EOF

protects "each lane runs in the nightly and weekly pipelines, and is a manual job in a merge request outside the train that changes its workflow's paths or the lanes' definition"
# The merge request condition keeps a path rule out of nightly, tag and
# manual pipelines, where rules:changes is always true, and out of the merge
# train, which a manual job would hold up (Dec 15 2026). allow_failure lets
# the merge request pipeline finish while the job waits for a click.
mr_outside_train="    - if: '\$CI_PIPELINE_SOURCE == \"merge_request_event\" && \$CI_MERGE_REQUEST_EVENT_TYPE != \"merge_train\"'"
while read -r job list; do
  assert_eq "${job} rules" "\
    - !reference [.rules, not-draft]
    - !reference [.rules, weekly]
${mr_outside_train}
      changes: !reference [.changes, install-lanes]
      when: manual
      allow_failure: true
${mr_outside_train}
      changes: !reference [.changes, ${list}]
      when: manual
      allow_failure: true" "$(job_rules "$job")"
done << 'EOF'
compose-smoke compose-smoke
full-stack-smoke compose-smoke
baremetal-boot baremetal-boot
secret-rotation secret-rotation
fresh-clone fresh-clone
clean-room installer
bash-32-gate installer
devcontainer devcontainer
EOF

protects "a change to smoke.yml or to a command a lane calls runs the lanes, and a change to another job's definition runs none of them"
# On GitHub a change to one workflow ran no other install workflow. The whole
# `ci` list here would run these ten jobs, the longest in the pipeline, for a
# change to a lint job.
# Commands, not comments: a comment that names another bin/ci command would
# otherwise ask for its file in the list.
called="$(grep -v '^ *#' "$SMOKE" | grep -oE 'bin/ci [a-z0-9-]+' | awk '{ print "tools/ci/" $2 ".sh" }' | sort -u)"
assert_at_least "commands the lanes call through bin/ci" 5 "$(count "$called")" "commands"
assert_eq "install-lanes is smoke.yml and the commands its jobs call" \
  "$(printf '%s\n%s\n' '.gitlab/ci/smoke.yml' "$called" | sort)" "$(gitlab_list install-lanes | sort)"
while read -r file; do
  assert_eq "${file} is a tracked file" "$file" "$(git -C "$REPO_ROOT" ls-files -- "$file")"
done <<< "$(gitlab_list install-lanes)"
assert_eq "no job in smoke.yml names the whole ci list" "" "$(grep -n 'changes, ci\]' "$SMOKE" || true)"

protects "the two lanes that test published images run in the nightly and weekly pipelines only, never in a merge request, as their GitHub jobs do"
for job in app-boot-pinned docker-run-readme; do
  assert_eq "${job} rules" "    - !reference [.rules, weekly]" "$(job_rules "$job")"
done

protects "every job in smoke.yml is one of the lanes above: a job added here without a row is unchecked"
jobs="$(awk '/^[a-z][a-z0-9-]*:$/ { sub(/:$/, ""); print }' "$SMOKE" | sort | tr '\n' ' ')"
assert_eq "the jobs of smoke.yml" \
  "app-boot-pinned baremetal-boot bash-32-gate clean-room compose-smoke devcontainer docker-run-readme fresh-clone full-stack-smoke secret-rotation " \
  "$jobs"

protects "an install lane starts with nothing prepared: no bundle cache and no artifact from another job"
template="$(smoke_job .smoke)"
assert_contains "the lane template takes no cache" "  cache: []" "$template"
assert_contains "the lane template waits on no job" "  needs: []" "$template"
assert_contains "the lanes are in the smoke stage" "  stage: smoke" "$template"
# A job that set its own cache or needs would get the bundle cache or the
# frontend build back.
assert_eq "no job in smoke.yml declares a cache or needs of its own" "" \
  "$(grep -nE '^  (cache|needs):' "$SMOKE" | grep -vE '^[0-9]+:  (cache|needs): \[\]$' || true)"
for job in $jobs; do
  assert_matches "${job} extends a lane template" '^  extends: \.smoke(-docker|-host)?$' \
    "$(smoke_job "$job" | grep '^  extends:')"
done

protects "a compose smoke that skipped its bring-up shows as a warning, and no other failure does"
skipped="$(sed -n 's/^SKIPPED_BRING_UP=\([0-9]*\).*/\1/p' "$COMPOSE_SMOKE_COMMAND")"
assert_matches "compose-smoke.sh has one status for a skipped bring-up" '^[0-9]+$' "$skipped"
assert_eq "compose-smoke allows that status" "\
  allow_failure:
    exit_codes: [${skipped}]" "$(smoke_job compose-smoke | awk '/^  allow_failure:$/ { on = 1; print; next } on { print; exit }')"
# The other allow_failure lines are the manual merge request rules above,
# one per rule.
assert_eq "it is the only job-level allow_failure in smoke.yml" 1 "$(grep -c '^  allow_failure:' "$SMOKE")"
assert_eq "every other allow_failure in smoke.yml is a manual merge request rule's" \
  "$(grep -c '^      when: manual$' "$SMOKE")" "$(grep -c '^      allow_failure: true$' "$SMOKE")"
assert_eq "smoke.yml has no other allow_failure" \
  "$(($(grep -c '^      allow_failure: true$' "$SMOKE") + 1))" "$(grep -v '^ *#' "$SMOKE" | grep -c 'allow_failure')"

protects "the clean-room lanes are the three of installer.yml's matrix"
github_lanes="$(awk '/^  clean-room:$/ { on = 1 } on && /lane: \[/ { sub(/^.*lane: /, ""); print; exit }' "${WORKFLOWS}/installer.yml")"
assert_matches "installer.yml's clean-room matrix extracted" '^\[.+\]$' "$github_lanes"
assert_eq "clean-room runs the same lanes" "      - INSTALLER_LANE: ${github_lanes}" \
  "$(smoke_job clean-room | grep 'INSTALLER_LANE:')"

finish

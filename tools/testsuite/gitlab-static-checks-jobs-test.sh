#!/usr/bin/env bash
#
# tools/testsuite/gitlab-static-checks-jobs-test.sh
#
# Asserts that the GitLab static check jobs select, install and run what the
# GitHub jobs they come from select, install and run. It reads the YAML on
# both sides as text; it starts no job.
#
#   GitLab job            from
#   typescript-lint       ci.yml, typescript-lint, and the test type check of
#                         typescript-unit
#   i18n-validate         ci.yml, i18n-validate
#   hygiene               ci.yml, hygiene
#   drift-guards          drift-guards.yml, drift-guards (not envref-macos),
#                         and docs-command-drift.yml, drift
#   config-validate       validate-config.yml, the last two steps
#   validate-register     validate-register.yml
#   resolved-derive-gate  resolved-derive-gate.yml
#   api-docs-diff         bump-api-docs.yml, generate and diff
#
# WHAT THIS PROTECTS
#
# A job that rules leave out of a pipeline is absent from it, and the
# pipeline is green without it. So a path dropped from a list, a job moved to
# a rule set that selects less, or a step removed from a script fails
# nothing: the check stops running for some changes, or stops checking. The
# GitHub workflows are the record of what each check is for until they are
# deleted, so the lists, the steps and the pinned versions here are compared
# with them, and each job's rule set and script with the text below.
#
# The commands behind `bin/ci ...` entries have their own suites in
# tools/ci/tests/. tools/testsuite/gitlab-rules-paths-test.sh holds every
# list and rule set in rules.yml to GitLab's limits and to the weekly rule.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

ROOT_CONFIG="${REPO_ROOT}/.gitlab-ci.yml"
RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
LINT_JOBS="${REPO_ROOT}/.gitlab/ci/lint.yml"
FRONTEND_JOBS="${REPO_ROOT}/.gitlab/ci/frontend.yml"
RELEASE_JOBS="${REPO_ROOT}/.gitlab/ci/release.yml"
RUBY_JOBS="${REPO_ROOT}/.gitlab/ci/ruby.yml"
WORKFLOWS="${REPO_ROOT}/.github/workflows"

printf '%s\n' "$ASSERT_SUITE"

for file in "$ROOT_CONFIG" "$RULES" "$LINT_JOBS" "$FRONTEND_JOBS" "$RELEASE_JOBS" "$RUBY_JOBS" \
  "$WORKFLOWS"/{ci,drift-guards,docs-command-drift,validate-config,validate-register,resolved-derive-gate,bump-api-docs}.yml; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# --- GitHub side --------------------------------------------------------------

# The `paths:` of one trigger of a workflow, one per line, unquoted.
workflow_paths() { # <workflow> <event>
  awk -v event="$2" '
    /^[^ #]/ { in_event = 0; in_paths = 0 }
    /^  [a-z_]+:/ { in_event = ($0 == "  " event ":"); in_paths = 0; next }
    in_event && /^    [a-z_-]+:/ { in_paths = ($0 == "    paths:"); next }
    in_event && in_paths && /^      - / {
      sub(/^      - /, "")
      gsub(/^'\''|'\''$/, "")
      print
    }
  ' "${WORKFLOWS}/$1"
}

# The one-line `run:` commands of a workflow job, in order. A `run: |` block
# is a script of its own and is left out.
workflow_runs() { # <workflow> <job>
  awk -v job="$2" '
    /^  [A-Za-z0-9_-]+:$/ { on = ($0 == "  " job ":") }
    on && /^ +(- )?run: [^|>]/ { sub(/^ +(- )?run: /, ""); print }
  ' "${WORKFLOWS}/$1"
}

# The distinct values a sed -nE expression extracts from a workflow, one per
# line. A pin written twice with one value is one value.
workflow_values() { # <workflow> <sed-expression>
  sed -nE "$2" "${WORKFLOWS}/$1" | sort -u
}

# --- GitLab side --------------------------------------------------------------

# The items of one list under a top-level key of rules.yml, unquoted.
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

# A rule set of rules.yml as written, from its key to the next key or comment
# at its depth.
rule_set() { # <name>
  awk -v key="$1" '
    /^[^ #]/ { inside = ($0 == ".rules:") }
    inside && $0 == "  " key ":" { on = 1; next }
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

# The entries of one list of a job (rules, before_script, script), unquoted
# of their `- `. Comment lines inside the list are skipped.
job_list() { # <file> <job> <key>
  gitlab_job "$1" "$2" | awk -v key="$3" '
    $0 == "  " key ":" { on = 1; next }
    on && /^ *#/ { next }
    on && /^    - / { sub(/^    - /, ""); print; next }
    on { exit }
  '
}

# The value of one of a job's variables, unquoted.
job_variable() { # <file> <job> <name>
  gitlab_job "$1" "$2" | sed -nE "s/^    $3: '?([^']+)'?\$/\\1/p"
}

# A job together with the template it extends (one-line `extends: .name`),
# for the keys a job may take from either.
job_and_template() { # <file> <job>
  local template
  gitlab_job "$1" "$2"
  template="$(gitlab_job "$1" "$2" | sed -nE 's/^  extends: (\.[a-z-]+)$/\1/p')"
  [ -z "$template" ] || cat "$LINT_JOBS" "$FRONTEND_JOBS" "$RELEASE_JOBS" "$RUBY_JOBS" |
    awk -v job="$template" '/^[^ #]/ { on = ($0 == job ":") } on'
}

# GitHub's `/**` (any depth) is GitLab's `/**/*`.
for_gitlab() { sed 's|/\*\*$|/**/*|'; }

count() { printf '%s' "$1" | grep -c ''; }

# The file each job is defined in.
job_file() { # <job>
  case "$1" in
    typescript-lint | i18n-validate | validate-register | resolved-derive-gate) printf '%s' "$FRONTEND_JOBS" ;;
    hygiene | drift-guards | config-validate) printf '%s' "$LINT_JOBS" ;;
    api-docs-diff) printf '%s' "$RELEASE_JOBS" ;;
  esac
}
JOBS="typescript-lint i18n-validate validate-register resolved-derive-gate hygiene drift-guards config-validate api-docs-diff"

# --- path lists ---------------------------------------------------------------

protects "a ported path list selects what its GitHub workflow selects"
# <list>:<workflow>:<what the workflow lists besides paths GitLab ports>. A
# workflow that lists its own file gets the `ci` list in the rule set.
for row in \
  "validate-register:validate-register.yml:.github/workflows/validate-register.yml" \
  "resolved-derive-gate:resolved-derive-gate.yml:.github/workflows/resolved-derive-gate.yml" \
  "api-docs:bump-api-docs.yml:"; do
  IFS=: read -r list workflow own <<< "$row"
  on_pull_request="$(workflow_paths "$workflow" pull_request)"
  on_push="$(workflow_paths "$workflow" push)"
  assert_at_least "${workflow} pull_request paths extracted" 1 "$(count "$on_pull_request")" "patterns"
  # One GitLab list serves merge requests and pushes.
  assert_eq "${workflow} lists the same paths for push and pull_request" "$on_pull_request" "$on_push"
  assert_eq "${workflow} names no .github/ path but its own file" "$own" \
    "$(printf '%s\n' "$on_pull_request" | grep '^\.github/' || true)"
  assert_eq "rules.yml ${list} is ${workflow}'s paths without .github/ entries, /** rewritten to /**/*" \
    "$(printf '%s\n' "$on_pull_request" | grep -v '^\.github/' | for_gitlab)" "$(gitlab_list "$list")"
done

protects "config-validate is selected by paths that exist"
# This list has no GitHub source to compare with. A file that is renamed and
# not renamed here stops selecting the job.
config_paths="$(gitlab_list config-validate)"
assert_at_least "rules.yml config-validate list extracted" 5 "$(count "$config_paths")" "patterns"
while read -r pattern; do
  fixed="${pattern%%\**}"
  present=no
  [ -e "${REPO_ROOT}/${fixed%/}" ] && present=yes
  assert_eq "config-validate path ${pattern} is in the tree" yes "$present"
done <<< "$config_paths"
for path in etc/defaults/config.defaults.yaml 'src/schemas/**/*' 'lib/onetime/operations/config/**/*'; do
  assert_contains "config-validate lists ${path}" "$path" "$config_paths"
done

# --- rule sets ----------------------------------------------------------------

protects "each rule set selects the pipelines its GitHub triggers select"
assert_eq "typescript-checks: the typescript list, or a change to the pipeline" "\
    - !reference [.rules, not-weekly]
    - changes: !reference [.changes, ci]
    - changes: !reference [.changes, typescript]" "$(rule_set typescript-checks)"
# The locale checks take one list more. `bin/locale validate hashes` reads
# locales/content/en, and the typescript list, like GitHub's filter, names
# the locale tooling and not the content it checks. Without the list, a merge
# request that edits a source string and leaves its content_hash stale runs
# no job that reports it. The list is not added to the typescript list: a
# translation would then start the type checks and the Vitest job.
assert_eq "locale-checks: the typescript-checks set, and the locale content" "\
    - !reference [.rules, not-weekly]
    - changes: !reference [.changes, ci]
    - changes: !reference [.changes, typescript]
    - changes: !reference [.changes, locale-content]" "$(rule_set locale-checks)"
assert_eq "rules.yml locale-content is every file under locales/content" \
  'locales/content/**/*' "$(gitlab_list locale-content)"
assert_not_contains "the typescript list names no locale content" "locales/content" "$(gitlab_list typescript)"
assert_at_least "the English source files the hash check reads are under locales/content" 1 \
  "$(git -C "$REPO_ROOT" ls-files -- 'locales/content/en/*.json' | grep -c '')" "files"
# shellcheck disable=SC2016 # GitLab CI variables, matched as rules.yml writes them
{
  assert_eq "merge-requests: merge request pipelines only" '    - !reference [.rules, not-weekly]
    - if: '\''$CI_PIPELINE_SOURCE == "merge_request_event"'\''' "$(rule_set merge-requests)"
  assert_eq "merge-requests-and-manual: merge request, web and API pipelines" '    - !reference [.rules, not-weekly]
    - if: '\''$CI_PIPELINE_SOURCE =~ /^(merge_request_event|web|api)$/'\''' "$(rule_set merge-requests-and-manual)"
  assert_eq "api-docs-diff: merge requests into main or develop, on the api-docs list, a pipeline change or release.yml" \
    '    - !reference [.rules, not-weekly]
    - if: '\''$CI_PIPELINE_SOURCE == "merge_request_event" && $CI_MERGE_REQUEST_TARGET_BRANCH_NAME =~ /^(main|develop)$/'\''
      changes: !reference [.changes, ci]
    - if: '\''$CI_PIPELINE_SOURCE == "merge_request_event" && $CI_MERGE_REQUEST_TARGET_BRANCH_NAME =~ /^(main|develop)$/'\''
      changes: !reference [.changes, api-docs]
    - if: '\''$CI_PIPELINE_SOURCE == "merge_request_event" && $CI_MERGE_REQUEST_TARGET_BRANCH_NAME =~ /^(main|develop)$/'\''
      changes: !reference [.changes, release-jobs]' "$(rule_set api-docs-diff)"
}
for name in config-validate validate-register resolved-derive-gate; do
  assert_eq "${name}: its own list, or a change to the pipeline, outside the scheduled pipelines" "\
    - !reference [.rules, not-weekly]
    - !reference [.rules, not-nightly]
    - changes: !reference [.changes, ci]
    - changes: !reference [.changes, ${name}]" "$(rule_set "$name")"
done

protects "each job uses the rule set of its GitHub job, and i18n-validate also runs for a change to locale content"
for row in \
  "typescript-lint|!reference [.rules, typescript-checks]" \
  "i18n-validate|!reference [.rules, locale-checks]" \
  "hygiene|!reference [.rules, merge-requests]" \
  "drift-guards|!reference [.rules, merge-requests-and-manual]" \
  "config-validate|!reference [.rules, config-validate]" \
  "resolved-derive-gate|!reference [.rules, resolved-derive-gate]" \
  "api-docs-diff|!reference [.rules, api-docs-diff]"; do
  assert_eq "${row%%|*} rules" "${row#*|}" "$(job_list "$(job_file "${row%%|*}")" "${row%%|*}" rules)"
done
assert_eq "validate-register rules: the weekly set (nightly and weekly pipelines), then its paths" "\
!reference [.rules, weekly]
!reference [.rules, validate-register]" "$(job_list "$FRONTEND_JOBS" validate-register rules)"
# The GitHub triggers these rule sets stand for. A trigger added there has to
# be added here.
assert_eq "validate-register.yml has one schedule, weekly" "0 6 * * 1" \
  "$(workflow_values validate-register.yml "s/^ +- cron: '([^']+)'\$/\\1/p")"
assert_eq "resolved-derive-gate.yml has no schedule" "" \
  "$(workflow_values resolved-derive-gate.yml 's/^  (schedule):$/\1/p')"
assert_eq "drift-guards.yml selects no pull request by path" "" "$(workflow_paths drift-guards.yml pull_request)"
assert_eq "drift-guards.yml runs on pull requests and dispatch" "pull_request workflow_dispatch" \
  "$(sed -nE 's/^  ([a-z_]+):$/\1/p' "${WORKFLOWS}/drift-guards.yml" | grep -E '^(push|pull_request|schedule|workflow_dispatch|merge_group)$' | tr '\n' ' ' | sed 's/ $//')"
assert_contains "ci.yml's hygiene job runs on pull requests only" \
  "    if: github.event_name == 'pull_request'" "$(cat "${WORKFLOWS}/ci.yml")"
for job in typescript-lint i18n-validate; do
  assert_contains "ci.yml's ${job} job is selected by the typescript filter" \
    "    if: needs.changes.outputs.typescript == 'true'" \
    "$(awk -v job="$job" '/^  [A-Za-z0-9_-]+:$/ { on = ($0 == "  " job ":") } on' "${WORKFLOWS}/ci.yml")"
done
assert_contains "bump-api-docs.yml's diff job names main and develop" \
  "github.base_ref == 'main' || github.base_ref == 'develop'" "$(cat "${WORKFLOWS}/bump-api-docs.yml")"

# --- steps --------------------------------------------------------------------

protects "typescript-lint and i18n-validate run the steps of their GitHub jobs"
# typescript-lint also type-checks the test code. tsconfig.json leaves
# src/tests out, so `pnpm type-check` does not read it, and the other run of
# `pnpm type-check:tests` is in typescript-pilot, which is not in every
# merge request pipeline (full-suite in rules.yml). The test code imports
# generated/locales/en.json, which is not committed, so the locale files are
# generated first, as in ci.yml's typescript-unit job. The heap size is the
# one typescript-pilot gives the same check.
typecheck_heap="$(jq -r '.typecheck_heap_mib' "${REPO_ROOT}/ci/typescript-pilot/toolchain.json")"
assert_eq "typescript-lint script: ci.yml's four steps, then the locale files and the test type check" "\
$(workflow_runs ci.yml typescript-lint)
pnpm run locales:sync
NODE_OPTIONS=--max-old-space-size=${typecheck_heap} pnpm type-check:tests" \
  "$(job_list "$FRONTEND_JOBS" typescript-lint script)"
assert_matches "the test type check's heap size is a number of MiB" '^[0-9]+$' "$typecheck_heap"
unit_steps="$(workflow_runs ci.yml typescript-unit)"
assert_contains "ci.yml's typescript-unit generates the locale files" "pnpm run locales:sync" "$unit_steps"
assert_contains "ci.yml's typescript-unit type-checks the test code" "pnpm type-check:tests" "$unit_steps"
assert_eq "package.json's type-check:tests reads the test configuration" \
  "pnpm run type-check:base -p ./tsconfig.test.json" \
  "$(jq -r '.scripts["type-check:tests"]' "${REPO_ROOT}/package.json")"
assert_contains "tsconfig.json leaves the test code out of pnpm type-check" '"src/tests/**"' \
  "$(grep -F '"exclude":' "${REPO_ROOT}/tsconfig.json")"
assert_eq "ci.yml's typescript-lint steps" "\
pnpm type-check
pnpm lint:ci
pnpm lint:tests
bin/openapi test" "$(workflow_runs ci.yml typescript-lint)"
assert_eq "typescript-lint installs Node and the node modules first" "\
bin/ci toolchain
bin/ci prepare pnpm" "$(job_list "$FRONTEND_JOBS" typescript-lint before_script)"
# The audit is a `run: |` block on GitHub and bin/ci i18n-audit here; the two
# steps that fail the job are one-line commands on both sides. GitHub's uv
# install is a step; here it is before_script.
i18n_steps="$(workflow_runs ci.yml i18n-validate | grep -v '^python -m pip install ')"
assert_eq "i18n-validate script: the audit, then ci.yml's two blocking steps" "\
bin/ci i18n-audit
${i18n_steps}" "$(job_list "$FRONTEND_JOBS" i18n-validate script)"
assert_eq "ci.yml's i18n-validate blocking steps" "\
bin/locale validate hashes
uv run --locked --project tools/locale python -m unittest discover -s tools/locale/tests -v" "$i18n_steps"
# shellcheck disable=SC2016 # a GitLab CI variable, matched as frontend.yml writes it
assert_contains "i18n-validate installs the pinned uv that bin/locale starts" '"uv==${LOCALE_UV_VERSION}"' \
  "$(job_list "$FRONTEND_JOBS" i18n-validate before_script)"

protects "the lint step fails on an error ESLint could fix: it does not rewrite the job's checkout and pass"
# `pnpm lint` is ESLint with --fix. In a job, a fixable error is rewritten in
# a checkout that is then thrown away, and the command exits 0: the error
# merges. lint:ci is the same command over the same files, without --fix and
# without the cache, which a job does not keep.
package_script() { jq -r --arg name "$1" '.scripts[$name] // empty' "${REPO_ROOT}/package.json"; }
lint_files="'src/**/*.{mjs,ts,d.ts,vue}' './*.{mjs,ts,js}'"
assert_eq "package.json's lint:ci is lint:base over the files pnpm lint covers" \
  "pnpm run lint:base ${lint_files}" "$(package_script lint:ci)"
assert_eq "pnpm lint covers those files, with --fix and a cache" \
  "pnpm run lint:base --fix --cache-location ./node_modules/.cache/eslint --cache ${lint_files}" "$(package_script lint)"
assert_not_contains "lint:base itself fixes nothing" "--fix" "$(package_script lint:base)"
# lint:base leaves src/tests out, so the test code has a command of its own.
assert_contains "lint:base leaves the test code out" "--ignore-pattern 'src/tests/**'" "$(package_script lint:base)"
assert_eq "package.json's lint:tests lints the test code and fixes nothing" \
  "eslint --quiet 'src/tests/**/*.{mjs,ts,vue}'" "$(package_script lint:tests)"
assert_eq "no GitLab job runs a lint script that fixes" "" \
  "$(grep -nE '^ +- pnpm (run )?lint(:[a-z:]*fix)?( |$)' "$ROOT_CONFIG" "${REPO_ROOT}"/.gitlab/ci/*.yml || true)"
assert_eq "no GitHub job runs a lint script that fixes" "" \
  "$(grep -nE '^ +(- )?run: pnpm (run )?lint(:[a-z:]*fix)?( |$)' "${WORKFLOWS}"/*.yml || true)"

protects "hygiene runs pre-commit over the merge request's change"
assert_eq "hygiene script" "bin/ci hygiene" "$(job_list "$LINT_JOBS" hygiene script)"
hygiene_setup="$(job_list "$LINT_JOBS" hygiene before_script)"
# shellcheck disable=SC2016 # a GitLab CI variable, matched as lint.yml writes it
assert_contains "hygiene installs the pinned pre-commit" '"pre-commit==${PRE_COMMIT_VERSION}"' "$hygiene_setup"
assert_matches "hygiene pins one pre-commit release" '^[0-9]+\.[0-9]+\.[0-9]+$' \
  "$(job_variable "$LINT_JOBS" hygiene PRE_COMMIT_VERSION)"
# bin/lint adr is a hook of the hygiene set and runs a Ruby script.
assert_matches "hygiene installs Ruby for the ADR reference hook" 'apt-get install .* ruby$' "$hygiene_setup"
assert_contains "the ADR reference hook is bin/lint adr" "entry: bin/lint adr" \
  "$(cat "${REPO_ROOT}/.pre-commit-config.yaml")"
# shellcheck disable=SC2016 # a shell line, matched as lint.sh writes it
assert_contains "bin/lint adr runs a Ruby script" 'exec ruby "${HERE}/adr.rb"' \
  "$(cat "${REPO_ROOT}/tools/lint/lint.sh")"

protects "drift-guards runs every guard of drift-guards.yml, in order, then the documented-command check"
drift_script="$(job_list "$LINT_JOBS" drift-guards script)"
# GitHub's steps without its two setup commands, which are in before_script
# here. The envref check carries its variables on the command.
github_guards="$(workflow_runs drift-guards.yml drift-guards | grep -vE '^(git remote add|python -m pip install) ')"
assert_at_least "drift-guards.yml guard steps extracted" 5 "$(count "$github_guards")" "steps"
assert_eq "drift-guards script: the workflow's guards, then docs-command-drift.yml's check" "\
${github_guards}
$(workflow_runs docs-command-drift.yml drift)" \
  "$(printf '%s\n' "$drift_script" | sed -E 's/^([A-Z_]+=[^ ]+ )+//')"
assert_eq "docs-command-drift.yml's check" "bin/testsuite-installer check-docs-commands" \
  "$(workflow_runs docs-command-drift.yml drift)"
envref_line="$(printf '%s\n' "$drift_script" | grep -F 'bin/envref check')"
# Without the first the check passes with no base to compare against; without
# the second it does not ask GitHub which versions are released.
for name in CONFIG_VERSION_REQUIRE_BASE CONFIG_VERSION_RELEASE_REMOTE; do
  value="$(workflow_values drift-guards.yml "s/^ +${name}: '?([^']+)'?\$/\\1/p")"
  assert_matches "drift-guards.yml sets ${name} once" '^[A-Za-z0-9-]+$' "$value"
  assert_contains "the envref check runs with ${name}=${value}" "${name}=${value} " "$envref_line"
done
# shellcheck disable=SC2016 # a GitLab CI variable, matched as lint.yml writes it
assert_contains "the envref check compares against the merge request's target branch" \
  'CONFIG_VERSION_BASE_REF="origin/${CI_MERGE_REQUEST_TARGET_BRANCH_NAME}" ' "$envref_line"
drift_setup="$(job_list "$LINT_JOBS" drift-guards before_script)"
release_remote="$(workflow_values drift-guards.yml 's/^ +run: git remote add envref-release (.+)$/\1/p')"
assert_matches "drift-guards.yml names one release-tag remote" '^https://github\.com/[a-z/]+\.git$' "$release_remote"
assert_contains "drift-guards reads release tags from the same remote" \
  "git config remote.envref-release.url ${release_remote}" "$drift_setup"
# shellcheck disable=SC2016 # a GitLab CI variable, matched as lint.yml writes it
assert_contains "drift-guards installs the pinned uv" '"uv==${ENVREF_UV_VERSION}"' "$drift_setup"
# check-docs-commands reads package.json with `node -e`.
assert_matches "drift-guards installs Node for the documented-command check" 'apt-get install .* nodejs$' "$drift_setup"

protects "config-validate generates the schema and validates the defaults against it"
assert_eq "config-validate script" "\
pnpm run schemas:json:generate
bin/ci config-validate" "$(job_list "$LINT_JOBS" config-validate script)"
# bin/ci config-validate is the workflow's `bin/ots config validate`
# (tools/ci/tests/config-validate-test.sh).
assert_eq "validate-config.yml ends with the two steps this job runs" "\
pnpm run schemas:json:generate
bin/ots config validate" "$(workflow_runs validate-config.yml config-validation | tail -n 2)"
assert_eq "config-validate installs the bundle and the node modules first" "\
bin/ci toolchain
bin/ci prepare bundle pnpm" "$(job_list "$LINT_JOBS" config-validate before_script)"

protects "each register gate derives with its workflow's options, and only validate-register scans content"
for gate in validate-register resolved-derive-gate; do
  emit="$(workflow_values "${gate}.yml" 's/^ +emit: ([a-z,]+)$/\1/p')"
  lint="$(workflow_values "${gate}.yml" "s/^ +lint: '(true|false)'\$/\\1/p")"
  assert_matches "${gate}.yml asks the derive action for one emit set" '^(json|md,json)$' "$emit"
  assert_matches "${gate}.yml turns the authority lint on or off" '^(true|false)$' "$lint"
  expected="bin/ci register-gate derive ${emit}"
  [ "$lint" != true ] || expected="${expected} --lint"
  [ "$gate" != validate-register ] || expected="${expected}"$'\n'"bin/ci register-gate scan"
  assert_eq "${gate} script" "$expected" "$(job_list "$FRONTEND_JOBS" "$gate" script)"
done

protects "api-docs-diff generates, compares and keeps the documents"
assert_eq "api-docs-diff script" "bin/ci api-docs-diff" "$(job_list "$RELEASE_JOBS" api-docs-diff script)"
diff_setup="$(job_list "$RELEASE_JOBS" api-docs-diff before_script)"
# shellcheck disable=SC2016 # a GitLab CI variable, matched as release.yml writes it
assert_contains "api-docs-diff installs the pinned Bump.sh CLI" 'npm install -g "bump-cli@${BUMP_CLI_VERSION}"' "$diff_setup"
diff_job="$(gitlab_job "$RELEASE_JOBS" api-docs-diff)"
uploaded="$(workflow_values bump-api-docs.yml 's/^ +path: (generated\/openapi\/.+)$/\1/p')"
assert_matches "bump-api-docs.yml uploads the generated documents" '^generated/openapi/openapi\.\*\.json$' "$uploaded"
assert_contains "api-docs-diff keeps the generated documents" "      - ${uploaded}" "$diff_job"
assert_contains "api-docs-diff keeps the diffs" "      - tmp/api-docs-diff/" "$diff_job"
assert_contains "api-docs-diff keeps them when it fails" "    when: always" "$diff_job"
assert_eq "api-docs-diff keeps them as long as the workflow does" \
  "$(workflow_values bump-api-docs.yml 's/^ +retention-days: ([0-9]+)$/\1/p') days" \
  "$(printf '%s\n' "$diff_job" | sed -nE 's/^    expire_in: (.+)$/\1/p')"
assert_not_contains "api-docs-diff reads no Bump.sh token" "BUMP_TOKEN" "$diff_job"

# --- pins ---------------------------------------------------------------------

protects "a tool pinned on both hosts has one version"
expected="$(workflow_values drift-guards.yml "s/.*'uv==([0-9.]+)'.*/\\1/p")"
assert_matches "drift-guards.yml installs one uv version" '^[0-9]+\.[0-9]+\.[0-9]+$' "$expected"
assert_eq "drift-guards ENVREF_UV_VERSION matches drift-guards.yml" \
  "$expected" "$(job_variable "$LINT_JOBS" drift-guards ENVREF_UV_VERSION)"
# bin/locale runs the locale checks on both hosts: ci.yml's i18n-validate
# and validate-register.yml's coverage report install the same uv, and the
# GitLab jobs copy it.
expected="$(workflow_values ci.yml "s/.*'uv==([0-9.]+)'.*/\\1/p")"
assert_matches "ci.yml installs one uv version" '^[0-9]+\.[0-9]+\.[0-9]+$' "$expected"
assert_eq "validate-register.yml installs ci.yml's uv" \
  "$expected" "$(workflow_values validate-register.yml "s/.*'uv==([0-9.]+)'.*/\\1/p")"
assert_eq "i18n-validate LOCALE_UV_VERSION matches ci.yml" \
  "$expected" "$(job_variable "$FRONTEND_JOBS" i18n-validate LOCALE_UV_VERSION)"
assert_eq ".register-gate LOCALE_UV_VERSION matches ci.yml" \
  "$expected" "$(job_variable "$FRONTEND_JOBS" .register-gate LOCALE_UV_VERSION)"
# shellcheck disable=SC2016 # a GitLab CI variable, matched as frontend.yml writes it
assert_contains ".register-gate installs the pinned uv for the coverage report" '"uv==${LOCALE_UV_VERSION}"' \
  "$(job_list "$FRONTEND_JOBS" .register-gate before_script)"
expected="$(workflow_values bump-api-docs.yml 's/.*npm install -g bump-cli@([0-9.]+)$/\1/p')"
assert_matches "bump-api-docs.yml installs one bump-cli version" '^[0-9]+\.[0-9]+\.[0-9]+$' "$expected"
assert_eq "api-docs-diff BUMP_CLI_VERSION matches bump-api-docs.yml" \
  "$expected" "$(job_variable "$RELEASE_JOBS" api-docs-diff BUMP_CLI_VERSION)"

protects "the register gates derive at the release and the commit the workflows pin"
for gate in validate-register resolved-derive-gate; do
  ref="$(workflow_values "${gate}.yml" 's/^  TRANSLATION_RULES_REF: (v[0-9]+\.[0-9]+\.[0-9]+)$/\1/p')"
  commit="$(workflow_values "${gate}.yml" 's/^ +uses: onetimesecret\/translation-rules\/\.github\/actions\/derive@([0-9a-f]{40}) .*$/\1/p')"
  assert_matches "${gate}.yml pins one translation-rules release" '^v[0-9]+\.[0-9]+\.[0-9]+$' "$ref"
  assert_matches "${gate}.yml pins the derive action by one commit" '^[0-9a-f]{40}$' "$commit"
  assert_eq "TRANSLATION_RULES_REF matches ${gate}.yml" \
    "$ref" "$(job_variable "$FRONTEND_JOBS" .register-gate TRANSLATION_RULES_REF)"
  assert_eq "TRANSLATION_RULES_COMMIT matches ${gate}.yml's action digest" \
    "$commit" "$(job_variable "$FRONTEND_JOBS" .register-gate TRANSLATION_RULES_COMMIT)"
done
for gate in validate-register resolved-derive-gate; do
  assert_contains "${gate} takes the pins from the shared template" "  extends: .register-gate" \
    "$(gitlab_job "$FRONTEND_JOBS" "$gate")"
  assert_not_contains "${gate} does not set a ref of its own" "TRANSLATION_RULES" \
    "$(gitlab_job "$FRONTEND_JOBS" "$gate")"
done

protects "the Python jobs run the Python their GitHub jobs set up"
lint_python="$(sed -nE 's/^  image: python:([0-9]+\.[0-9]+)\.[0-9]+-.*$/\1/p' <<< "$(gitlab_job "$LINT_JOBS" .lint-python)")"
assert_matches ".lint-python names one Python" '^[0-9]+\.[0-9]+$' "$lint_python"
for workflow in ci.yml drift-guards.yml; do
  assert_eq "${workflow} sets up the Python of .lint-python" "$lint_python" \
    "$(workflow_values "$workflow" "s/^ +python-version: '([0-9.]+)'\$/\\1/p")"
done
for job in hygiene drift-guards i18n-validate; do
  assert_contains "${job} runs on .lint-python" "  extends: .lint-python" "$(gitlab_job "$(job_file "$job")" "$job")"
done

protects "every image is a digest literal"
images="$(grep -hE '^ +image: ' "$LINT_JOBS" "$FRONTEND_JOBS" "$RELEASE_JOBS" | sed -E 's/^ +image: //')"
assert_at_least "image lines found" 3 "$(count "$images")" "images"
while read -r image; do
  assert_matches "image ${image%%@*} is pinned by digest" \
    '^[a-z0-9./-]+:[A-Za-z0-9._-]+@sha256:[0-9a-f]{64}$' "$image"
done <<< "$images"

# --- job shape ----------------------------------------------------------------

protects "each job states its stage, runner, needs and timeout, and none may fail without failing the pipeline"
for job in $JOBS; do
  definition="$(job_and_template "$(job_file "$job")" "$job")"
  assert_at_least "${job} found" 5 "$(count "$definition")" "lines"
  assert_contains "${job} is in the lint stage" "  stage: lint" "$definition"
  if [[ $job == typescript-lint ]]; then
    # shellcheck disable=SC2016 # Match the literal GitLab variable.
    assert_matches "typescript-lint uses the medium runner class" '^  tags: \[\$RUNNER_MEDIUM\]$' "$definition"
  else
    # shellcheck disable=SC2016 # Match the literal GitLab variable.
    assert_matches "${job} names a runner class" '^  tags: \[\$RUNNER_(LIGHT|HEAVY)\]$' "$definition"
  fi
  assert_contains "${job} waits on no job" "  needs: []" "$definition"
  assert_matches "${job} has a timeout" '^  timeout: [0-9]+m' "$definition"
  assert_not_contains "${job} is not allowed to fail" "allow_failure" "$definition"
done

protects "the jobs that read a merge request's base commit clone the full history"
for job in hygiene drift-guards validate-register api-docs-diff; do
  assert_eq "${job} sets GIT_DEPTH to 0" 0 "$(job_variable "$(job_file "$job")" "$job" GIT_DEPTH)"
done

protects "the root file includes the release jobs"
assert_contains ".gitlab-ci.yml includes release.yml" "  - local: .gitlab/ci/release.yml" "$(cat "$ROOT_CONFIG")"

finish

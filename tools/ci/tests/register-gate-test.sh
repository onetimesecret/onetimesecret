#!/usr/bin/env bash
#
# tools/ci/tests/register-gate-test.sh
#
# bin/ci register-gate against two scratch git repositories, one standing in
# for onetimesecret/translation-rules and one for this checkout, and
# stand-ins for `python3` and `uv` (which this checkout's bin/locale starts)
# on PATH that record what they were asked to run. No network: the clone
# source is a file:// URL.
#
# WHAT THIS PROTECTS
#
# derive runs Python from another repository. The check that the fetched
# commit is the pinned one is what stops a moved tag from changing the code
# a job runs, so it must come before the resolver starts and must fail the
# command. The two gates differ in two arguments: validate-register resolves
# without the authority lint, resolved-derive-gate with it, and swapping
# them makes one gate fail on the other's findings or stop checking its own.
#
# scan decides what a merge request is held to. Scanning too little passes a
# forbidden token in a locale the merge request changed; scanning every
# locale in every merge request holds it to content it did not touch. A
# change to the gate's own files must widen the scan to every locale. A scan
# of every locale that finds nothing to scan must fail, because that is what
# a wrong path looks like. The coverage report must never fail the scan, and
# a locale's lint failure must not stop the locales after it.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
COMMAND="${REPO_ROOT}/tools/ci/register-gate.sh"
# pwd -P: the paths the command prints are physical, and macOS's temporary
# directory is behind a symlink.
WORK="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
RULES="${WORK}/translation-rules"
APP="${WORK}/app"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# A git that reads no configuration but its repository's own: a developer's
# signing key, hooks path or default branch must not reach these fixtures.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git_as() { # <repository> <git arguments...>
  local repo="$1"
  shift
  git -C "$repo" -c user.name=suite -c user.email=suite@example.com "$@"
}

# python3: records its working directory and arguments, then stands in for
# the two translation-rules scripts the command runs. The resolver writes a
# model for each locale in STUB_MODELS; the content linter fails for the
# locales in STUB_LINT_FAIL. uv: stands in for the locale CLI that bin/locale
# starts (`exec uv run ... ots-locale "$@"`); it records the arguments that
# reach the CLI, and the coverage report exits STUB_COVERAGE_STATUS.
cat > "${STUBS}/python3" << 'STUB'
#!/usr/bin/env bash
printf 'python3 [%s] %s\n' "$PWD" "$*" >> "$STUB_CALLS"
case "$1" in
  lib/resolver/resolve.py)
    while [ "$#" -gt 0 ]; do
      [ "$1" = --emit-dir ] && emit_dir="$2"
      shift
    done
    mkdir -p "${emit_dir}/.resolved"
    for locale in ${STUB_MODELS-aa bb ee}; do
      printf '{}\n' > "${emit_dir}/.resolved/${locale}.json"
    done
    exit "${STUB_RESOLVE_STATUS:-0}"
    ;;
  */lint_content.py)
    for locale in ${STUB_LINT_FAIL-}; do
      case "$*" in *"/.resolved/${locale}.json "*) exit 1 ;; esac
    done
    exit 0
    ;;
esac
STUB
cat > "${STUBS}/uv" << 'STUB'
#!/usr/bin/env bash
while [ "$#" -gt 0 ] && [ "$1" != ots-locale ]; do shift; done
[ "$#" -gt 0 ] && shift
printf 'bin/locale [%s] %s\n' "$PWD" "$*" >> "$STUB_CALLS"
exit "${STUB_COVERAGE_STATUS:-0}"
STUB
chmod +x "${STUBS}"/*

# The stand-in for translation-rules. aa, bb, cc and ee are governed (they
# have a register.yaml); dd is not.
git init -q -b main "$RULES"
mkdir -p "${RULES}/lib/resolver"
: > "${RULES}/lib/resolver/resolve.py"
: > "${RULES}/lib/resolver/lint_content.py"
for locale in aa bb cc dd ee; do
  mkdir -p "${RULES}/rules/locales/${locale}"
  : > "${RULES}/rules/locales/${locale}/rules.yaml"
done
for locale in aa bb cc ee; do
  : > "${RULES}/rules/locales/${locale}/register.yaml"
done
git_as "$RULES" add -A
GIT_COMMITTER_DATE='2026-01-02T03:04:05+02:00' git_as "$RULES" commit -q -m release
git_as "$RULES" tag v1.2.3
# The file transport refuses a fetch by commit unless the repository allows it.
git_as "$RULES" config uploadpack.allowAnySHA1InWant true
PINNED="$(git -C "$RULES" rev-parse HEAD)"
OTHER=0123456789abcdef0123456789abcdef01234567

# The stand-in for this checkout. aa, bb and ee are governed locales with
# content, en has content and is not governed, and cc is governed with none.
git init -q -b main "$APP"
mkdir -p "${APP}/.gitlab/ci" "${APP}/tools/ci" "${APP}/docs"
printf 'jobs\n' > "${APP}/.gitlab/ci/frontend.yml"
printf 'command\n' > "${APP}/tools/ci/register-gate.sh"
printf 'docs\n' > "${APP}/docs/readme.md"
printf '.translation-rules/\ngenerated/\n' > "${APP}/.gitignore"
for locale in aa bb ee en; do
  mkdir -p "${APP}/locales/content/${locale}"
  printf '{"k": "v"}\n' > "${APP}/locales/content/${locale}/x.json"
  printf '{"k": "v"}\n' > "${APP}/locales/content/${locale}/y.json"
done
git_as "$APP" add -A
git_as "$APP" commit -q -m base
BASE="$(git -C "$APP" rev-parse HEAD)"

# branch <name> <file>: a branch off the base that changes one file.
branch() {
  git_as "$APP" checkout -q -b "$1" main
  printf 'changed\n' >> "${APP}/$2"
  git_as "$APP" commit -q -am "$1"
}
branch mr-bb locales/content/bb/x.json
branch mr-en locales/content/en/x.json
branch mr-ee locales/content/ee/y.json
branch mr-docs docs/readme.md
branch mr-gate-jobs .gitlab/ci/frontend.yml
branch mr-gate-command tools/ci/register-gate.sh
git_as "$APP" checkout -q -b only-en main
git_as "$APP" rm -q -r locales/content/aa locales/content/bb locales/content/ee
git_as "$APP" commit -q -m only-en
git_as "$APP" checkout -q main

# run <env assignments...> -- <bin/ci arguments...>: bin/ci against the two
# stand-ins, with none of GitLab's variables unless the case sets them. Sets
# OUT (stdout and stderr), RC and CALLED.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u CI_PIPELINE_SOURCE -u CI_MERGE_REQUEST_DIFF_BASE_SHA \
    -u TRANSLATION_RULES_REF -u TRANSLATION_RULES_COMMIT \
    PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" BIN_CI_REGISTER_ROOT="$APP" \
    BIN_CI_RULES_REPO="file://${RULES}" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}
pinned=(TRANSLATION_RULES_REF=v1.2.3 "TRANSLATION_RULES_COMMIT=${PINNED}")
linted() { printf '%s\n' "$CALLED" | sed -nE 's#.*lint_content\.py --resolved .*/\.resolved/([a-z]+)\.json .*#\1#p' | tr '\n' ' '; }

protects "register-gate: usage errors exit 64 and run nothing"
for arguments in '' derive 'derive yaml' 'derive json --fast' 'derive json --lint extra' 'scan full' lint; do
  # shellcheck disable=SC2086 # several words on purpose
  run "${pinned[@]}" -- register-gate $arguments
  assert_eq "register-gate ${arguments:-(no subcommand)} exits 64" 64 "$RC"
  assert_eq "register-gate ${arguments:-(no subcommand)} runs no python" "" "$CALLED"
done

protects "derive refuses a ref or a commit of the wrong shape before it fetches anything"
run TRANSLATION_RULES_COMMIT="$PINNED" -- register-gate derive json
assert_eq "no ref: exit 1" 1 "$RC"
assert_contains "no ref: the variable is named" "TRANSLATION_RULES_REF must be" "$OUT"
run TRANSLATION_RULES_REF=main TRANSLATION_RULES_COMMIT="$PINNED" -- register-gate derive json
assert_eq "a branch name as the ref: exit 1" 1 "$RC"
run TRANSLATION_RULES_REF=$'v1.2.3\nmain' TRANSLATION_RULES_COMMIT="$PINNED" -- register-gate derive json
assert_eq "a ref with a second line: exit 1" 1 "$RC"
run TRANSLATION_RULES_REF=v1.2.3 -- register-gate derive json
assert_eq "no commit: exit 1" 1 "$RC"
assert_contains "no commit: the variable is named" "TRANSLATION_RULES_COMMIT must be" "$OUT"
run TRANSLATION_RULES_REF=v1.2.3 TRANSLATION_RULES_COMMIT=v1.2.3 -- register-gate derive json
assert_eq "a tag as the commit: exit 1" 1 "$RC"
assert_eq "nothing was run for a refused value" "" "$CALLED"
cloned=no
[ -e "${APP}/.translation-rules" ] && cloned=yes
assert_eq "nothing was fetched for a refused value" no "$cloned"

protects "derive stops when the ref is not the pinned commit, before the resolver runs"
run TRANSLATION_RULES_REF=v1.2.3 TRANSLATION_RULES_COMMIT="$OTHER" -- register-gate derive json
assert_eq "the tag is another commit than the pin: exit 1" 1 "$RC"
assert_contains "the message names both commits" \
  "translation-rules v1.2.3 is commit ${PINNED}, and the pinned commit is ${OTHER}" "$OUT"
assert_eq "the resolver did not run" "" "$CALLED"
run TRANSLATION_RULES_REF=v9.9.9 TRANSLATION_RULES_COMMIT="$PINNED" -- register-gate derive json
assert_eq "a tag the repository does not have: exit 1" 1 "$RC"
assert_contains "the failed fetch is named" "cannot fetch v9.9.9" "$OUT"
assert_eq "the resolver did not run without a checkout" "" "$CALLED"

protects "derive json: the resolver's arguments for validate-register (no authority lint)"
run "${pinned[@]}" -- register-gate derive json
assert_eq "derive json exits 0" 0 "$RC"
assert_eq "the resolver runs once, in the clone, for every locale, stamped with the commit and its date in UTC" \
  "python3 [${APP}/.translation-rules] lib/resolver/resolve.py --all --emit=json --emit-dir ${APP}/generated/i18n --source-commit ${PINNED} --generated-at 2026-01-02T01:04:05+00:00" \
  "$CALLED"
assert_contains "the ref and the commit it resolved to are in the log" \
  "derived at translation-rules v1.2.3 -> ${PINNED}" "$OUT"
assert_eq "the clone is at the pinned commit" "$PINNED" "$(git -C "${APP}/.translation-rules" rev-parse HEAD)"

protects "derive md,json --lint: the resolver's arguments for resolved-derive-gate"
run "${pinned[@]}" -- register-gate derive md,json --lint
assert_eq "derive md,json --lint exits 0" 0 "$RC"
assert_contains "the guides are emitted too" " --emit=md,json " "$CALLED"
assert_matches "the authority lint is on" ' --lint$' "$CALLED"
run "${pinned[@]}" STUB_RESOLVE_STATUS=1 -- register-gate derive md,json --lint
assert_eq "a resolver or lint failure fails the command" 1 "$RC"
assert_contains "the failure names the release" "the resolver failed at translation-rules v1.2.3" "$OUT"

protects "derive accepts a commit as the ref"
run TRANSLATION_RULES_REF="$PINNED" TRANSLATION_RULES_COMMIT="$PINNED" -- register-gate derive json
assert_eq "a 40-hex ref that is the pinned commit: exit 0" 0 "$RC"
assert_contains "the resolver is stamped with it" "--source-commit ${PINNED}" "$CALLED"

# Every scan below reads the models of this derive: aa, bb and ee.
run "${pinned[@]}" -- register-gate derive json

protects "scan outside a merge request: every governed locale that has content"
run -- register-gate scan
assert_eq "a clean scan exits 0" 0 "$RC"
assert_eq "aa, bb and ee are linted; cc has no content, dd no register, en no rules" "aa bb ee " "$(linted)"
assert_contains "the scan reports its size and mode" "scanned 3 governed locale(s) (mode: full)" "$OUT"
assert_contains "a governed locale without content is named" "no app content for governed locale cc" "$OUT"
assert_contains "the linter gets the locale's model and each of its files" \
  "python3 [${APP}] ${APP}/.translation-rules/lib/resolver/lint_content.py --resolved ${APP}/generated/i18n/.resolved/aa.json --content-root . locales/content/aa/x.json locales/content/aa/y.json" \
  "$CALLED"
assert_eq "the coverage report runs before each locale's lint" \
  "coverage lint coverage lint coverage lint " \
  "$(printf '%s\n' "$CALLED" | sed -nE -e 's#.*governance register-coverage.*#coverage#p' -e 's#.*lint_content\.py.*#lint#p' | tr '\n' ' ')"
assert_contains "the coverage report reads the same model" \
  "bin/locale [${APP}] governance register-coverage --resolved ${APP}/generated/i18n/.resolved/aa.json" "$CALLED"

protects "scan: a forbidden token fails the scan, and the locales after it are still linted"
run STUB_LINT_FAIL=aa -- register-gate scan
assert_eq "a lint failure in aa: exit 1" 1 "$RC"
assert_contains "the locale is named" "forbidden register token (or scan error) in aa content" "$OUT"
assert_eq "bb and ee are linted after aa failed" "aa bb ee " "$(linted)"
run STUB_COVERAGE_STATUS=1 -- register-gate scan
assert_eq "a failing coverage report does not fail the scan" 0 "$RC"
assert_eq "the lint still runs after a failing coverage report" "aa bb ee " "$(linted)"

protects "scan: a merge request is held to the locales whose content it changes"
git_as "$APP" checkout -q mr-bb
run CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" STUB_LINT_FAIL=aa \
  -- register-gate scan
assert_eq "bb changed, aa has a finding the merge request did not touch: exit 0" 0 "$RC"
assert_eq "only bb is linted" "bb " "$(linted)"
assert_contains "the mode is in the log" "scanned 1 governed locale(s) (mode: changed-only)" "$OUT"
run CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" STUB_LINT_FAIL=bb \
  -- register-gate scan
assert_eq "a finding in the changed locale: exit 1" 1 "$RC"
# The same branch outside a merge request pipeline (a push, the weekly run).
run STUB_LINT_FAIL=aa -- register-gate scan
assert_eq "the same commit in a push pipeline is scanned in full and fails on aa" 1 "$RC"
run CI_PIPELINE_SOURCE=merge_request_event -- register-gate scan
assert_eq "a merge request pipeline without a base commit: exit 1" 1 "$RC"
assert_eq "nothing is linted without a base commit" "" "$(linted)"
# A shallow clone does not have the base commit.
run CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_DIFF_BASE_SHA="$OTHER" -- register-gate scan
assert_eq "a base commit the clone does not have: exit 1" 1 "$RC"
assert_contains "the log says what the job needs" "the job needs the full history" "$OUT"
assert_eq "nothing is linted without the base commit's history" "" "$(linted)"

protects "scan: a merge request that changes no governed locale passes with nothing linted"
for name in mr-en mr-docs; do
  git_as "$APP" checkout -q "$name"
  run CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" STUB_LINT_FAIL='aa bb ee' \
    -- register-gate scan
  assert_eq "${name}: exit 0" 0 "$RC"
  assert_eq "${name}: nothing is linted" "" "$(linted)"
  assert_contains "${name}: the log says so" "no changed governed locale to lint" "$OUT"
done

protects "scan: a merge request that changes the gate's own files is scanned in full"
for name in mr-gate-jobs mr-gate-command; do
  git_as "$APP" checkout -q "$name"
  run CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" -- register-gate scan
  assert_eq "${name}: exit 0" 0 "$RC"
  assert_eq "${name}: every governed locale is linted" "aa bb ee " "$(linted)"
  assert_contains "${name}: the mode is full" "(mode: full)" "$OUT"
done
# The two paths the command watches are the files that define the gate here.
gate_files="$(sed -nE 's/^GATE_FILES=\((.*)\)$/\1/p' "$COMMAND")"
assert_eq "the gate's files are the jobs' file and the command" \
  ".gitlab/ci/frontend.yml tools/ci/register-gate.sh" "$gate_files"
for file in $gate_files; do
  present=no
  [ -f "${REPO_ROOT}/${file}" ] && present=yes
  assert_eq "${file} exists" yes "$present"
done
assert_contains "the jobs' file is the one that pins the release" \
  "    TRANSLATION_RULES_REF: " "$(cat "${REPO_ROOT}/.gitlab/ci/frontend.yml")"

protects "scan: a governed locale with content and no resolved model fails the scan"
git_as "$APP" checkout -q mr-ee
rm "${APP}/generated/i18n/.resolved/ee.json"
run CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE" -- register-gate scan
assert_eq "a merge request that changes ee: exit 1" 1 "$RC"
assert_contains "the missing model is named" "no resolved model for governed locale ee" "$OUT"
assert_not_contains "it is not reported as nothing to enforce" "nothing to enforce" "$OUT"
git_as "$APP" checkout -q main
run -- register-gate scan
assert_eq "a full scan: exit 1" 1 "$RC"
assert_eq "the locales that have a model are still linted" "aa bb " "$(linted)"

protects "scan: a full scan that finds no locale to scan fails; a wrong path must not pass"
git_as "$APP" checkout -q only-en
run -- register-gate scan
assert_eq "no governed locale has content: exit 1" 1 "$RC"
assert_contains "the log says the gate scanned nothing" "the gate scanned nothing" "$OUT"
git_as "$APP" checkout -q main
rm -rf "${APP}/.translation-rules"
run -- register-gate scan
assert_eq "no clone to read the governed locales from: exit 1" 1 "$RC"
assert_contains "the log names the missing step" "run bin/ci register-gate derive json first" "$OUT"

finish

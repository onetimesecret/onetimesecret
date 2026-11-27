#!/usr/bin/env bash
#
# tools/ci/tests/ruby-preview-test.sh
#
# bin/ci ruby-preview against stand-ins: `ruby`, `gem`, `bundle`, `nproc` and
# `docker` stubs on PATH and a stub lane runner through BIN_CI_LANE_RUNNER.
# The pin script is the real one.
#
# WHAT THIS PROTECTS
#
# The preview jobs allow one exit status, 90, and show a warning for it
# (.gitlab/ci/ruby.yml). Which failures become 90 is this command's decision,
# and both directions of a wrong decision are quiet. If a failed pin or a job
# on the wrong Ruby became 90, the nightly would show a warning for a job
# that tested nothing under the preview Ruby. If a failed lane kept its exit
# status 1, a Ruby incompatibility would fail the nightly pipeline, and if an
# error of the lane runner itself (64 to 78: a service that does not answer)
# became 90, a broken job would look like a finding about the preview Ruby.
#
# The order matters for the same reason: the pin and the version check come
# before the first advisory step, and the bundle is installed after the pin,
# because Bundler refuses the unpinned lockfile under another Ruby.
#
# The command rewrites .ruby-version and Gemfile.lock, so every call here
# runs a copy of bin/ci and tools/ci/ in a scratch tree, where those two
# files are copies as well. GITLAB_CI is unset unless a case sets it, because
# this suite itself runs in a GitLab job.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
TREE="${WORK}/tree"
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS" "${TREE}/bin" "${TREE}/tools/ci" "${TREE}/.github/scripts"
cp "${REPO_ROOT}/bin/ci" "${TREE}/bin/ci"
cp "${REPO_ROOT}"/tools/ci/*.sh "${TREE}/tools/ci/"
cp "${REPO_ROOT}/.github/scripts/pin-ruby-version.sh" "${TREE}/.github/scripts/"

printf '%s\n' "$ASSERT_SUITE"

# ruby: answers the version question with STUB_RUBY_VERSION, and records
# what .ruby-version said when it was asked.
cat > "${STUBS}/ruby" << 'STUB'
#!/usr/bin/env bash
printf 'ruby %s (.ruby-version %s)\n' "$*" "$(cat .ruby-version)" >> "$STUB_CALLS"
case "$*" in *RUBY_VERSION*) printf '%s' "${STUB_RUBY_VERSION:-}" ;; esac
STUB
# bundle: `install` exits STUB_INSTALL_STATUS and records .ruby-version;
# `exec rubocop` exits STUB_RUBOCOP_STATUS.
cat > "${STUBS}/bundle" << 'STUB'
#!/usr/bin/env bash
case "$1" in
  install)
    printf 'bundle %s (.ruby-version %s)\n' "$*" "$(cat .ruby-version)" >> "$STUB_CALLS"
    exit "${STUB_INSTALL_STATUS:-0}"
    ;;
esac
printf 'bundle %s\n' "$*" >> "$STUB_CALLS"
case "$*" in 'exec rubocop'*) exit "${STUB_RUBOCOP_STATUS:-0}" ;; esac
exit 0
STUB
cat > "${STUBS}/gem" << 'STUB'
#!/usr/bin/env bash
printf 'gem %s\n' "$*" >> "$STUB_CALLS"
STUB
printf '#!/usr/bin/env bash\necho 2\n' > "${STUBS}/nproc"
# docker: no daemon answers, so a red lane has no service logs to collect.
printf '#!/usr/bin/env bash\nexit 1\n' > "${STUBS}/docker"
# The lane runner: `--list` exits STUB_LIST_STATUS, a lane STUB_LANE_STATUS.
cat > "${STUBS}/lane-runner" << 'STUB'
#!/usr/bin/env bash
printf 'runner %s\n' "$*" >> "$STUB_CALLS"
[ "${1:-}" = --list ] && exit "${STUB_LIST_STATUS:-0}"
exit "${STUB_LANE_STATUS:-0}"
STUB
chmod +x "${STUBS}"/*

# run <env assignments...> -- <bin/ci ruby-preview arguments...>: the scratch
# tree's bin/ci ruby-preview, with unpinned copies of the two pin files and
# the stubs first on PATH. Sets OUT (stdout and stderr), RC and CALLED.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  cp "${REPO_ROOT}/.ruby-version" "${REPO_ROOT}/Gemfile.lock" "${TREE}/"
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u DOCKER_HOST PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" \
    BIN_CI_LANE_RUNNER="${STUBS}/lane-runner" \
    ${assignments[@]+"${assignments[@]}"} bash "${TREE}/bin/ci" ruby-preview "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}
# What the stubs recorded, on one line, to assert an order.
called_in_order() { printf '%s' "$CALLED" | tr '\n' ' '; }
pinned_to() { cat "${TREE}/.ruby-version"; }
lock_ruby() { awk 'p { print $2; exit } $0 == "RUBY VERSION" { p = 1 }' "${TREE}/Gemfile.lock"; }

REPO_RUBY="$(cat "${REPO_ROOT}/.ruby-version")"
REPO_LOCK_SUM="$(cksum < "${REPO_ROOT}/Gemfile.lock")"
PREVIEW=9.8.7
in_job=(GITLAB_CI=true "STUB_RUBY_VERSION=${PREVIEW}")

protects "bin/ci ruby-preview: usage errors exit 64 and pin nothing"
for arguments in '' "$PREVIEW" "${PREVIEW} deploy" "${PREVIEW} rubocop lib" "${PREVIEW} lane" \
  "${PREVIEW} lane unit billing extra"; do
  # shellcheck disable=SC2086 # the words of one command line
  run "${in_job[@]}" -- $arguments
  assert_eq "ruby-preview ${arguments:-(no argument)} exits 64" 64 "$RC"
  assert_eq "ruby-preview ${arguments:-(no argument)} leaves .ruby-version alone" "$REPO_RUBY" "$(pinned_to)"
  assert_eq "ruby-preview ${arguments:-(no argument)} reaches no ruby, gem, bundle or lane" "" "$CALLED"
done
OUT="$(bash "${TREE}/bin/ci" --help)"
assert_contains "bin/ci --help lists ruby-preview" "bin/ci ruby-preview <version> rubocop | lane <lane> [<overlay>]" "$OUT"

protects "outside a GitLab CI job the command pins nothing: a workstation's checkout keeps its Ruby"
run "STUB_RUBY_VERSION=${PREVIEW}" -- "$PREVIEW" rubocop
assert_eq "ruby-preview outside GitLab CI exits 1" 1 "$RC"
assert_contains "it says why" "runs only in a GitLab CI job" "$OUT"
assert_eq "it leaves .ruby-version alone" "$REPO_RUBY" "$(pinned_to)"
assert_eq "it reaches no ruby, gem or bundle" "" "$CALLED"

protects "rubocop under the preview Ruby: pin, version check, install, RuboCop, in that order"
run "${in_job[@]}" GEM_HOME=/usr/local/bundle BUNDLE_APP_CONFIG=/usr/local/bundle -- "$PREVIEW" rubocop
assert_eq "a clean run exits 0" 0 "$RC"
assert_eq ".ruby-version names the preview Ruby" "$PREVIEW" "$(pinned_to)"
assert_eq "the lockfile's RUBY VERSION entry names the preview Ruby" "$PREVIEW" "$(lock_ruby)"
assert_contains "the pin is announced" "Pinned the checkout to Ruby ${PREVIEW} (was ${REPO_RUBY})" "$OUT"
assert_contains "the version check runs after the pin" \
  "ruby -e print RUBY_VERSION (.ruby-version ${PREVIEW})" "$CALLED"
assert_contains "the bundle is installed after the pin" \
  "bundle install --jobs 2 (.ruby-version ${PREVIEW})" "$CALLED"
assert_matches "version check, then the lockfile's Bundler, the install, RuboCop" \
  '^ruby -e print RUBY_VERSION .*gem install bundler -v .*bundle install --jobs 2 .*bundle exec rubocop --config \.rubocop\.yml ' \
  "$(called_in_order)"
assert_contains "RuboCop runs with bin/ci rubocop's options" \
  "bundle exec rubocop --config .rubocop.yml --format progress --format json --out tmp/rubocop_results.json --fail-level warning" "$CALLED"
assert_not_contains "a rubocop run starts no lane" "runner" "$CALLED"

protects "a failed pin fails the job with the pin's status and tests nothing"
run "${in_job[@]}" -- 9.8 rubocop
assert_eq "a version that is not x.y.z exits 1, not 90" 1 "$RC"
assert_contains "the pin script says why" "Not an x.y.z Ruby version: 9.8" "$OUT"
assert_eq "nothing is pinned" "$REPO_RUBY" "$(pinned_to)"
assert_eq "no ruby, gem or bundle runs after a failed pin" "" "$CALLED"
grep -v -x 'RUBY VERSION' "${REPO_ROOT}/Gemfile.lock" > "${WORK}/Gemfile.lock.no-ruby"
: > "$CALLS"
cp "${REPO_ROOT}/.ruby-version" "${TREE}/.ruby-version"
cp "${WORK}/Gemfile.lock.no-ruby" "${TREE}/Gemfile.lock"
OUT="$(env PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" GITLAB_CI=true "STUB_RUBY_VERSION=${PREVIEW}" \
  bash "${TREE}/bin/ci" ruby-preview "$PREVIEW" rubocop 2>&1)"
assert_eq "a lockfile the pin cannot rewrite exits 1, not 90" 1 "$?"
assert_eq "and no install runs against it" "" "$(cat "$CALLS")"

protects "a job whose Ruby is not the requested one fails: its results would be another Ruby's"
run GITLAB_CI=true STUB_RUBY_VERSION=3.4.13 -- "$PREVIEW" lane unit
assert_eq "the wrong Ruby exits 1, not 90" 1 "$RC"
assert_contains "both versions are named" "the job's Ruby is 3.4.13, and the checkout is pinned to ${PREVIEW}" "$OUT"
assert_not_contains "no gem is installed under the wrong Ruby" "gem install" "$CALLED"
assert_not_contains "no bundle command runs under the wrong Ruby" "bundle " "$CALLED"
assert_not_contains "no lane runs under the wrong Ruby" "runner" "$CALLED"
run GITLAB_CI=true STUB_RUBY_VERSION= -- "$PREVIEW" rubocop
assert_eq "a ruby that names no version exits 1, not 90" 1 "$RC"

protects "a lane under the preview Ruby: pin, version check, runner check, install, lane"
run "${in_job[@]}" -- "$PREVIEW" lane full-sqlite billing
assert_eq "a green lane exits 0" 0 "$RC"
assert_matches "version check, runner check, install, then the lane" \
  '^ruby -e print RUBY_VERSION .*runner --list .*bundle install --jobs 2 .*runner full-sqlite ' "$(called_in_order)"
assert_contains "the lane and its overlay reach bin/ci lane's runner call" \
  "runner full-sqlite --capture-logs --log-console off --quiet --overlay billing" "$CALLED"
run "${in_job[@]}" -- "$PREVIEW" lane unit
assert_contains "a lane without an overlay passes none" "runner unit --capture-logs --log-console off --quiet" "$CALLED"
assert_not_contains "a lane without an overlay passes no --overlay" "--overlay" "$CALLED"

protects "a lane runner that does not start in the preview image fails the job"
run "${in_job[@]}" STUB_LIST_STATUS=1 -- "$PREVIEW" lane unit
assert_eq "a failed tests/lanes/run --list exits with its status, not 90" 1 "$RC"
assert_contains "the failed check is named" "tests/lanes/run --list exited 1" "$OUT"
assert_not_contains "no bundle is installed" "bundle install" "$CALLED"
assert_not_contains "no lane runs" "runner unit" "$CALLED"

protects "a failed install, RuboCop run or lane is advisory: exit 90, with the step named"
for status in 1 5 69; do
  run "${in_job[@]}" "STUB_INSTALL_STATUS=${status}" -- "$PREVIEW" rubocop
  assert_eq "an install that exits ${status} becomes 90" 90 "$RC"
  assert_contains "the install is named with its status ${status}" \
    "bundle install failed under Ruby ${PREVIEW} (exit ${status})" "$OUT"
  assert_not_contains "RuboCop does not run after an install that exits ${status}" "bundle exec rubocop" "$CALLED"
done
run "${in_job[@]}" STUB_INSTALL_STATUS=1 -- "$PREVIEW" lane unit
assert_eq "a failed install in a lane job becomes 90" 90 "$RC"
assert_not_contains "the lane does not run after a failed install" "runner unit" "$CALLED"
for status in 1 2 69; do
  run "${in_job[@]}" "STUB_RUBOCOP_STATUS=${status}" -- "$PREVIEW" rubocop
  assert_eq "a RuboCop run that exits ${status} becomes 90" 90 "$RC"
  assert_contains "RuboCop is named with its status ${status}" \
    "rubocop failed under Ruby ${PREVIEW} (exit ${status})" "$OUT"
done
for status in 1 2 63 79 137; do
  run "${in_job[@]}" "STUB_LANE_STATUS=${status}" -- "$PREVIEW" lane unit
  assert_eq "a lane that exits ${status} becomes 90" 90 "$RC"
  assert_contains "the lane is named with its status ${status}" \
    "lane unit failed under Ruby ${PREVIEW} (exit ${status})" "$OUT"
done

protects "the lane runner's own errors (64 to 78) fail the job: they are not findings about the preview Ruby"
for status in 64 69 73 74 78; do
  run "${in_job[@]}" "STUB_LANE_STATUS=${status}" -- "$PREVIEW" lane unit
  assert_eq "a lane that exits ${status} keeps ${status}" "$status" "$RC"
  assert_contains "the lane runner's error ${status} is named" "lane unit exited ${status}, an error of the lane runner itself" "$OUT"
done
run "${in_job[@]}" -- "$PREVIEW" lane ../unit
assert_eq "a lane name bin/ci lane refuses (64) fails the job" 64 "$RC"

protects "the suite pins a scratch tree, never the checkout it runs from"
assert_eq "the checkout's .ruby-version is as it was" "$REPO_RUBY" "$(cat "${REPO_ROOT}/.ruby-version")"
assert_eq "the checkout's Gemfile.lock is as it was" "$REPO_LOCK_SUM" "$(cksum < "${REPO_ROOT}/Gemfile.lock")"

finish

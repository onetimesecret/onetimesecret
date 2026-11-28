#!/usr/bin/env bash
#
# tools/ci/ruby-preview.sh — bin/ci ruby-preview <version> rubocop, and
# bin/ci ruby-preview <version> lane <lane> [<overlay>]: RuboCop or one lane
# under a Ruby other than the repository's, for the nightly preview jobs
# (.gitlab/ci/ruby.yml; .github/workflows/ruby-4-preview.yml on GitHub).
#
# In this order:
#
#   1. .github/scripts/pin-ruby-version.sh <version>: .ruby-version and the
#      lockfile's RUBY VERSION entry name the preview Ruby. Without it
#      Bundler refuses to load the bundle under that Ruby.
#   2. The job's Ruby is <version>. The job's image decides that, and the
#      image and the version are two literals in ruby.yml.
#   3. For a lane: tests/lanes/run --list answers. It fails when the image
#      has no bash new enough for the runner.
#   4. bin/ci prepare bundle: the locked gems, installed under the preview
#      Ruby.
#   5. bin/ci rubocop, or bin/ci lane <lane> [<overlay>].
#
# Exit status. The preview is advisory: what it finds must show and must not
# fail the pipeline. A job cannot be advisory as a whole, because a job
# whose pin failed would then pass without having tested the preview Ruby.
# So:
#
#   - Steps 1 to 3 exit with their own status, and the job fails.
#   - A failure of step 4 or 5 exits 90, the one status the preview jobs
#     allow (allow_failure:exit_codes): the job shows a warning. The line
#     this command prints names the step and its status.
#   - A lane that exits 64 to 78 keeps that status, and the job fails. Those
#     are the lane runner's own errors (tests/lanes/run, "Exit-code
#     convention"), for example 69 for a service that does not answer, and
#     say nothing about the preview Ruby.
#
# 90 is outside the lane runner's range and is not 1, which the pin script,
# the lane runner and a failed test all use.
#
# On GitHub the same three steps are continue-on-error, a failed one leaves
# the job green, and a last step prints a table of step outcomes
# (ruby4-step-outcomes.sh). Here the job's warning state and the line this
# command prints replace the table. The lane runner's own errors are also
# continue-on-error there.
#
# GitLab CI only: the pin rewrites .ruby-version and Gemfile.lock in the
# checkout.
#
# BIN_CI_LANE_RUNNER replaces tests/lanes/run, as in bin/ci lane, for the
# offline suite in tools/ci/tests/ only.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ADVISORY_STATUS=90

usage="usage: bin/ci ruby-preview <version> rubocop | bin/ci ruby-preview <version> lane <lane> [<overlay>]"
[ "$#" -ge 2 ] || ci_usage_error "$usage"
version="$1"
action="$2"
shift 2
case "$action" in
  rubocop) [ "$#" -eq 0 ] || ci_usage_error "$usage" ;;
  lane) [ "$#" -ge 1 ] && [ "$#" -le 2 ] || ci_usage_error "$usage" ;;
  *) ci_usage_error "$usage" ;;
esac
if [ "${GITLAB_CI:-}" != true ]; then
  ci_die "bin/ci ruby-preview rewrites .ruby-version and Gemfile.lock in the checkout, so it runs only in a GitLab CI job (GITLAB_CI=true)"
fi
cd "$CI_REPO_ROOT" || exit 1

# A step whose failure is advisory. The lane runner's own errors are kept
# when <keep> is `runner-errors`.
advisory() { # <label> <keep: runner-errors|none> <command...>
  local label="$1" keep="$2" status=0
  shift 2
  "$@" || status=$?
  [ "$status" -ne 0 ] || return 0
  if [ "$keep" = runner-errors ] && [ "$status" -ge 64 ] && [ "$status" -le 78 ]; then
    printf 'bin/ci ruby-preview: %s exited %s, an error of the lane runner itself (64 to 78). It says nothing about Ruby %s, so the job fails.\n' \
      "$label" "$status" "$version" >&2
    exit "$status"
  fi
  printf 'bin/ci ruby-preview: %s failed under Ruby %s (exit %s). Advisory: exit %s, which the preview jobs allow.\n' \
    "$label" "$version" "$status" "$ADVISORY_STATUS" >&2
  exit "$ADVISORY_STATUS"
}

# 1. The pin. Its failures are x.y.z format, a missing file or a lockfile
#    with no RUBY VERSION entry: a broken job, not a finding.
"${BASH:-bash}" .github/scripts/pin-ruby-version.sh "$version" || exit $?

# 2. The running Ruby.
running="$(ruby -e 'print RUBY_VERSION')" || ci_die "ruby-preview: no ruby answers on PATH"
if [ "$running" != "$version" ]; then
  ci_die "ruby-preview: the job's Ruby is ${running}, and the checkout is pinned to ${version}. The preview image and RUBY_PREVIEW_VERSION in .gitlab/ci/ruby.yml name different versions."
fi
printf 'bin/ci ruby-preview: Ruby %s, checkout pinned to it\n' "$running"

# 3. The lane runner starts under this image.
if [ "$action" = lane ]; then
  runner="${BIN_CI_LANE_RUNNER:-${CI_REPO_ROOT}/tests/lanes/run}"
  "$runner" --list > /dev/null || {
    status=$?
    printf 'bin/ci ruby-preview: tests/lanes/run --list exited %s: the lane runner does not start in this image\n' "$status" >&2
    exit "$status"
  }
fi

# 4 and 5.
advisory "bundle install" none "${BASH:-bash}" "${CI_TOOL_DIR}/prepare.sh" bundle
case "$action" in
  rubocop) advisory "rubocop" none "${BASH:-bash}" "${CI_TOOL_DIR}/rubocop.sh" ;;
  lane) advisory "lane $*" runner-errors "${BASH:-bash}" "${CI_TOOL_DIR}/lane.sh" "$@" ;;
esac
printf 'bin/ci ruby-preview: passed under Ruby %s\n' "$version"

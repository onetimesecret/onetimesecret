#!/usr/bin/env bash
#
# tools/ci/fresh-clone.sh — bin/ci fresh-clone: the documented contributor
# path on a checkout nothing has prepared, the steps of the fresh-clone job in
# .github/workflows/fresh-clone.yml in its order:
#
#   bin/setup                    the documented setup command
#   bin/setup --doctor           zero failures on what it built
#   bin/setup --test             the documented test lane; it starts the test
#                                services itself, from compose.test.yml
#   tests/lanes/run unit         green with no frontend build ever run (TR-01)
#   playwright install-deps      OS packages for the browsers: the one piece
#                                the docs leave to the machine, because
#                                bin/setup never runs apt
#   tests/lanes/run browser      with the browsers bin/setup --test installed
#   pnpm test                    Vitest
#   bin/setup --test             a second run changes nothing it should not
#   git status --porcelain       empty: setup and the suites leave no litter
#
# The first step that fails ends the run with its status. Nothing here
# prepares the checkout for those commands: no dependency install, no config
# seeding, no service start. A step this command needs and the documentation
# does not state is a defect in one of the two.
#
# The time the path took is printed when the run ends, pass or fail. On
# GitHub it goes to the step summary, and a second step charts it against the
# job's history with bin/testsuite-installer ttfhw-chart, which reads the
# GitHub Actions API. That chart has no GitLab port: the trend over past runs
# and its warning when a run is slower than their median are not produced
# here.
#
# The official Ruby image points RubyGems and Bundler at /usr/local/bundle
# through GEM_HOME and BUNDLE_APP_CONFIG, and tests/lanes/run clears both.
# Gems bin/setup installed under them would be missing inside the lane, so
# this command unsets them first, as the other bin/ci commands do. Ruby then
# installs gems where a plain Ruby installation does.
#
# GitLab CI only: bin/setup switches the checkout between dev and test mode,
# installs dependencies and starts containers.
#
# BIN_CI_FRESH_CLONE_ROOT names another directory to run in, for the offline
# suite in tools/ci/tests/ only.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci fresh-clone"
if [ "${GITLAB_CI:-}" != true ]; then
  ci_die "bin/ci fresh-clone runs bin/setup, which switches the checkout between dev and test mode, installs dependencies and starts containers, so it runs only in a GitLab CI job (GITLAB_CI=true)"
fi
cd "${BIN_CI_FRESH_CLONE_ROOT:-$CI_REPO_ROOT}"
unset GEM_HOME BUNDLE_APP_CONFIG

started=$SECONDS
report_duration() {
  local seconds=$((SECONDS - started))
  printf 'bin/ci fresh-clone: the contributor path took %dm %ds\n' "$((seconds / 60))" "$((seconds % 60))"
}
trap report_duration EXIT

section=0
step() { # <title> <command> [<argument>...]
  section=$((section + 1))
  ci_section_start "fresh_clone_${section}" "$1"
  shift
  "$@"
  ci_section_end "fresh_clone_${section}"
}

# Everything bin/setup writes is ignored by git. Lockfiles get no exception:
# bin/setup installs frozen, so a changed lockfile is a failure too.
litter_check() {
  local litter
  litter="$(git status --porcelain)"
  if [ -n "$litter" ]; then
    printf 'bin/ci fresh-clone: the working tree is not clean after setup and the suites\n%s\n--- git diff ---\n' "$litter" >&2
    git --no-pager diff >&2
    return 1
  fi
  printf 'Working tree clean after setup, suites and the second setup run.\n'
}

step "bin/setup (documented contributor setup, first run)" bin/setup
step "bin/setup --doctor (zero failures on a fresh setup)" bin/setup --doctor
step "bin/setup --test (documented test lane)" bin/setup --test
step "Unit lane (TR-01: no build ever run)" tests/lanes/run unit
step "Playwright OS packages (bin/setup never runs apt)" pnpm exec playwright install-deps chromium firefox webkit
step "Browser lane (browsers installed by bin/setup --test)" tests/lanes/run browser
step "Vitest suite" pnpm test
step "bin/setup --test again (idempotency)" bin/setup --test
step "Litter check (clean working tree after setup)" litter_check

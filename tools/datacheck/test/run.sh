#!/usr/bin/env bash
# tools/datacheck/test/run.sh
#
# Runs the datacheck suite with the caller's environment cleared, as
# tests/lanes/run does for the application suites (AGENTS.md, "Running
# tests"). The suite starts its own redis-server and never reads a Redis URL
# from the environment; the scrub makes sure a datastore URL, credential or
# other dev-shell export cannot reach it or the checks it starts.
#
# Kept: PATH, HOME, CI and TMPDIR, the variables that locate a Ruby and its
# gems (rbenv, asdf, chruby, the official Ruby images), and the proxy and CA
# settings a first `bundle install` may need. The locale is pinned to C.UTF-8,
# as tests/lanes/run pins it. Bundler runs against tools/datacheck/Gemfile with
# BUNDLE_FROZEN, as bin/datacheck does, and installs missing locked gems first.
#
# Usage: bin/testsuite datacheck [minitest arguments]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

keep=()
for name in PATH HOME CI TMPDIR \
  GEM_HOME GEM_PATH GEM_ROOT BUNDLE_PATH BUNDLE_APP_CONFIG BUNDLE_USER_HOME \
  RUBY_ROOT RUBY_ENGINE RUBY_VERSION RBENV_ROOT RBENV_VERSION ASDF_DIR ASDF_DATA_DIR \
  http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY SSL_CERT_FILE SSL_CERT_DIR; do
  if [ -n "${!name+x}" ]; then keep+=("${name}=${!name}"); fi
done

if ! command -v bundle > /dev/null 2>&1; then
  printf 'bin/testsuite datacheck needs Ruby and Bundler: https://bundler.io/\n' >&2
  exit 69
fi

# shellcheck disable=SC2016 # expanded by the inner bash, after the scrub
exec env -i "${keep[@]}" LANG=C.UTF-8 LC_ALL=C.UTF-8 \
  BUNDLE_GEMFILE="$ROOT/tools/datacheck/Gemfile" BUNDLE_FROZEN=true \
  bash -c '
    set -euo pipefail
    if ! bundle check > /dev/null 2>&1; then
      BUNDLE_IGNORE_MESSAGES=true bundle install --quiet >&2
    fi
    exec bundle exec ruby "$0" "$@"
  ' "$ROOT/tools/datacheck/test/run.rb" "$@"

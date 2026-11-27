#!/usr/bin/env bash
#
# tools/ci/config-validate.sh — bin/ci config-validate: `bin/ots config
# validate`, which checks etc/defaults/config.defaults.yaml against the JSON
# Schema that `pnpm run schemas:json:generate` writes to generated/schemas/.
# The last step of .github/workflows/validate-config.yml.
#
# bin/ots loads the bundle. The official Ruby image points RubyGems and
# Bundler at /usr/local/bundle through GEM_HOME and BUNDLE_APP_CONFIG, and
# `bin/ci prepare bundle` installs into vendor/bundle and records that in the
# checkout's .bundle/config, which Bundler reads only when BUNDLE_APP_CONFIG
# does not point elsewhere. This command unsets both, as bin/ci rubocop does.
#
# It changes nothing on the machine, so it runs outside a GitLab job too. It
# exits with bin/ots's status.
#
# BIN_CI_OTS replaces bin/ots for the offline suite in tools/ci/tests/ only.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci config-validate"
cd "$CI_REPO_ROOT" || exit 1
unset GEM_HOME BUNDLE_APP_CONFIG

exec "${BIN_CI_OTS:-bin/ots}" config validate

#!/usr/bin/env bash
#
# tools/ci/i18n-audit.sh — bin/ci i18n-audit: the variable audit of the
# i18n-validate job in .github/workflows/ci.yml. It lists the locale strings
# whose interpolation variables differ from the English source.
#
# Report only: the command prints the audit and exits 0 whatever the audit
# found. `validate variables` exits with its discrepancy count, capped at
# 100, so a count is all its status can say; a run that ends in an error
# reads as a count too, as it does on GitHub. The two checks that fail the
# job are its next steps (the content_hash check and the script tests).
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci i18n-audit"
cd "$CI_REPO_ROOT" || exit 1

discrepancies=0
python3 locales/scripts/i18n validate variables --summary || discrepancies=$?
if [ "$discrepancies" -gt 0 ]; then
  printf 'bin/ci i18n-audit: %s variable discrepancies across locales (report only: this does not fail the job)\n' "$discrepancies"
fi
exit 0

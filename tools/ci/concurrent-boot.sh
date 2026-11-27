#!/usr/bin/env bash
#
# tools/ci/concurrent-boot.sh — bin/ci concurrent-boot: five application
# boots at once against one empty auth database, then three more in a row.
# The steps of the migration-tests-concurrent job of
# .github/workflows/migration-tests.yml.
#
# A boot loads the application and calls Auth::Database.ensure_migrations!,
# as a web or worker process does when it starts in full mode. The first
# process to take PostgreSQL's advisory lock migrates; the others must finish
# without an error. This is orchestration and not a lane: it starts processes
# side by side and reads each one's exit status (tests/lanes/README.md,
# rule 4).
#
#   1. CREATE DATABASE onetime_auth_test_concurrent, so that the boots stay
#      out of onetime_auth_test, which the migrations-pg lane uses.
#   2. Five boots in parallel. A boot that exits non-zero fails the command.
#   3. Three boots in a row. A migration that cannot run again fails here.
#   4. The tables and triggers of the database, printed. A failed query or a
#      database with no table fails the command.
#
# Where this differs from the GitHub job:
#   - On GitHub step 2 runs under `bash -e` without pipefail, and each boot
#     is piped through the `sed` that labels its output, so a failed boot's
#     status is lost there. Here it decides.
#   - On GitHub the two queries of step 4 put ORDER BY after an aggregate
#     with no GROUP BY. PostgreSQL rejects both and the step passes. Here the
#     ordering is inside string_agg.
#   - psql runs inside the postgres service's container (docker compose
#     exec), so the job image needs no PostgreSQL client.
#   - The six secrets that the setup-ruby-test-env action exports for steps
#     outside the lane runner are generated here, and not printed.
#   - The findings go to the job log; there is no job summary.
#
# Needs the valkey and postgres services of compose.test.yml (bin/ci services
# up valkey postgres) and the bundle (bin/ci prepare bundle).
#
# GitLab CI only. The boots run outside the lane runner, in the calling
# environment, and migration 007 does not read REDIS_URL: in the GitHub job's
# log it tries Redis on 127.0.0.1:6379, the default port, where a workstation
# has its development datastore.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOOTS=5
REPEATS=3
DATABASE=onetime_auth_test_concurrent

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci concurrent-boot"
if [ "${GITLAB_CI:-}" != true ]; then
  ci_die "bin/ci concurrent-boot runs the auth migrations outside the lane runner, in the calling environment, and one of them connects to Redis on the default port; it runs only in a GitLab CI job (GITLAB_CI=true)"
fi
cd "$CI_REPO_ROOT" || exit 1
unset GEM_HOME BUNDLE_APP_CONFIG

# What one boot runs, from the repository root.
BOOT_SCRIPT='
require "bundler/setup"
require_relative "lib/onetime"
require_relative "apps/web/auth/database"

puts "Starting boot"
Auth::Database.ensure_migrations!
puts "Boot complete"
'

# The job's daemon is gone by after_script, so a failure saves the services'
# state and logs before the command exits.
fail() {
  ci_dump_services
  ci_die "concurrent-boot: $*"
}

psql_in_service() { # <psql arguments...>
  docker compose -f "$COMPOSE_FILE_TEST" exec -T postgres psql -U postgres "$@"
}

# One boot, each line of its output labelled. With pipefail the status is
# the boot's when it fails, not sed's.
boot() { # <label>
  bundle exec ruby -e "$BOOT_SCRIPT" 2>&1 | sed "s/^/[$1] /"
}

# Random, distinct, for this run only.
export_test_secrets() {
  local name value seen=' '
  for name in SESSION_SECRET AUTH_SECRET ARGON2_SECRET FEDERATION_SECRET IDENTIFIER_SECRET SECRET; do
    value="$(openssl rand -hex 32)" || ci_die "openssl rand failed for ${name}"
    [[ "$value" =~ ^[0-9a-f]{64}$ ]] || ci_die "openssl rand gave no 32-byte hex value for ${name}"
    case "$seen" in *" ${value} "*) ci_die "two generated test secrets are equal" ;; esac
    seen+="${value} "
    export "${name}=${value}"
  done
}

export RACK_ENV=test
export AUTHENTICATION_MODE=full
export AUTH_DATABASE_URL="postgresql://postgres:postgres@127.0.0.1:2154/${DATABASE}"
export REDIS_URL='redis://127.0.0.1:2163/0'
export_test_secrets

started=$SECONDS
psql_in_service -c "CREATE DATABASE ${DATABASE}" || fail "could not create the database ${DATABASE}"

ci_section_start concurrent_boot "${BOOTS} boots at once against ${DATABASE}"
pids=()
for ((i = 1; i <= BOOTS; i++)); do
  boot "Instance ${i}" &
  pids+=("$!")
done
failed=()
for ((i = 1; i <= BOOTS; i++)); do
  wait "${pids[i - 1]}" || failed+=("$i")
done
ci_section_end concurrent_boot
if [ "${#failed[@]}" -gt 0 ]; then
  fail "instance(s) ${failed[*]} of ${BOOTS} exited non-zero"
fi
printf 'bin/ci concurrent-boot: all %s instances booted\n' "$BOOTS"

ci_section_start repeated_boot "${REPEATS} boots in a row"
for ((i = 1; i <= REPEATS; i++)); do
  boot "Run ${i}" || fail "run ${i} of ${REPEATS} exited non-zero: the migrations did not run again cleanly"
done
ci_section_end repeated_boot
printf 'bin/ci concurrent-boot: the migrations ran %s more times without an error\n' "$REPEATS"

tables="$(psql_in_service -d "$DATABASE" -At -c \
  "SELECT string_agg(tablename, ', ' ORDER BY tablename) FROM pg_tables WHERE schemaname = 'public'")" ||
  fail "could not list the tables of ${DATABASE}"
triggers="$(psql_in_service -d "$DATABASE" -At -c \
  "SELECT string_agg(DISTINCT trigger_name, ', ' ORDER BY trigger_name) FROM information_schema.triggers WHERE trigger_schema = 'public'")" ||
  fail "could not list the triggers of ${DATABASE}"
printf 'bin/ci concurrent-boot: tables: %s\n' "${tables:-none}"
printf 'bin/ci concurrent-boot: triggers: %s\n' "${triggers:-none}"
[ -n "$tables" ] || fail "${DATABASE} has no table after $((BOOTS + REPEATS)) boots: the migrations did not run against it"

printf 'bin/ci concurrent-boot: passed in %ss\n' "$((SECONDS - started))"

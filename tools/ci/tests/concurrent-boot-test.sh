#!/usr/bin/env bash
#
# tools/ci/tests/concurrent-boot-test.sh
#
# bin/ci concurrent-boot against stand-ins: `docker`, `bundle` and `openssl`
# stubs on PATH. No PostgreSQL, no Ruby.
#
# WHAT THIS PROTECTS
#
# The command's verdict is the exit status of each boot, and each boot's
# output goes through the `sed` that labels it. In the GitHub job that pipe
# runs without pipefail, so a boot that raises still leaves the step green;
# the case here that fails one boot of the five is what keeps this command
# from doing the same. The boots must also be at once: five boots one after
# another all find the schema already migrated except the first, and never
# meet on the advisory lock the job exists to exercise.
#
# The boots run with exactly the environment the GitHub job gives them (the
# scratch database, the test Valkey, the six generated secrets), and the
# scratch database keeps them out of the one the migrations-pg lane uses.
# The table listing fails the command when the database has no table: eight
# boots that exit 0 and leave an empty schema migrated something else.
#
# Every call runs with GITLAB_CI unset unless the case sets it, because this
# suite itself runs in a GitLab job.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# docker: no daemon answers `info`, so a failed run collects no service
# logs. A psql call through compose is recorded and answered by its SQL.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
[ "${1:-}" = info ] && exit 1
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$*" in
  *'CREATE DATABASE'*) exit "${STUB_CREATE_STATUS:-0}" ;;
  *pg_tables*)
    printf '%s\n' "${STUB_TABLES-accounts, schema_info}"
    exit "${STUB_TABLES_STATUS:-0}"
    ;;
  *information_schema.triggers*) printf '%s\n' "${STUB_TRIGGERS-trg_accounts}" ;;
esac
exit 0
STUB
# bundle: one boot. Each call takes the next number, atomically, records its
# arguments and the environment a boot reads, and keeps the script it was
# given. The first STUB_BOOT_BARRIER calls wait until that many have started:
# boots that run one after another never get there, and exit 9. The call
# numbered STUB_BOOT_FAIL_CALL writes to stderr and exits 3.
cat > "${STUBS}/bundle" << 'STUB'
#!/usr/bin/env bash
n=1
until mkdir "${STUB_DIR}/boot.${n}" 2> /dev/null; do n=$((n + 1)); done
printf '%s' "$4" > "${STUB_DIR}/boot.${n}/script"
printf 'bundle %s %s %s RACK_ENV=%s AUTHENTICATION_MODE=%s AUTH_DATABASE_URL=%s REDIS_URL=%s GEM_HOME=%s\n' \
  "$1" "$2" "$3" "${RACK_ENV-unset}" "${AUTHENTICATION_MODE-unset}" "${AUTH_DATABASE_URL-unset}" \
  "${REDIS_URL-unset}" "${GEM_HOME-unset}" >> "$STUB_CALLS"
printf '%s\n' "${SESSION_SECRET-}" "${AUTH_SECRET-}" "${ARGON2_SECRET-}" "${FEDERATION_SECRET-}" \
  "${IDENTIFIER_SECRET-}" "${SECRET-}" > "${STUB_DIR}/boot.${n}/secrets"
barrier="${STUB_BOOT_BARRIER:-0}"
if [ "$n" -le "$barrier" ]; then
  waited=0
  until [ -d "${STUB_DIR}/boot.${barrier}" ]; do
    waited=$((waited + 1))
    [ "$waited" -le 100 ] || exit 9
    sleep 0.05
  done
fi
echo "Starting boot"
if [ "$n" = "${STUB_BOOT_FAIL_CALL:-0}" ]; then
  echo "migration raised" >&2
  exit 3
fi
echo "Boot complete"
STUB
# openssl: a distinct 32-byte hex value per call, or STUB_OPENSSL_VALUE.
cat > "${STUBS}/openssl" << 'STUB'
#!/usr/bin/env bash
if [ -n "${STUB_OPENSSL_VALUE:-}" ]; then
  printf '%s\n' "$STUB_OPENSSL_VALUE"
  exit 0
fi
n=1
until mkdir "${STUB_DIR}/secret.${n}" 2> /dev/null; do n=$((n + 1)); done
printf '%064x\n' "$n"
STUB
chmod +x "${STUBS}"/*

# run <env assignments...> --: bin/ci concurrent-boot with the stubs first on
# PATH and GITLAB_CI unset. Sets OUT (stdout and stderr), RC, CALLED (what
# the stubs recorded) and BOOTED (how many boots started).
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  rm -rf "${WORK}/state"
  mkdir -p "${WORK}/state"
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u DOCKER_HOST PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_DIR="${WORK}/state" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" concurrent-boot "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
  BOOTED="$(find "${WORK}/state" -maxdepth 1 -name 'boot.*' | grep -c '')"
}
count_lines() { printf '%s\n' "$2" | grep -cF -- "$1"; }

DATABASE=onetime_auth_test_concurrent
PSQL="docker compose -f ${REPO_ROOT}/compose.test.yml exec -T postgres psql -U postgres"

protects "bin/ci concurrent-boot: usage, and no boot outside a GitLab CI job"
run GITLAB_CI=true -- now
assert_eq "an argument exits 64" 64 "$RC"
assert_eq "an argument reaches no psql and no boot" "" "$CALLED"
run --
assert_eq "outside GitLab CI it exits 1" 1 "$RC"
assert_contains "it says why" "runs only in a GitLab CI job" "$OUT"
assert_eq "outside GitLab CI it creates no database and boots nothing" "" "$CALLED"
assert_contains "bin/ci --help lists concurrent-boot" "bin/ci concurrent-boot" "$(bash "$BIN_CI" --help)"

protects "five boots at once against the scratch database, then three in a row, with the GitHub job's environment"
run GITLAB_CI=true STUB_BOOT_BARRIER=5 GEM_HOME=/usr/local/bundle BUNDLE_APP_CONFIG=/usr/local/bundle --
assert_eq "a clean run exits 0" 0 "$RC"
assert_eq "the scratch database is created before anything boots" \
  "${PSQL} -c CREATE DATABASE ${DATABASE}" "$(printf '%s\n' "$CALLED" | head -n 1)"
assert_eq "eight boots start: five and three" 8 "$BOOTED"
assert_eq "every boot is a Ruby script through the bundle, against the scratch database and the test Valkey" 8 \
  "$(count_lines "bundle exec ruby -e RACK_ENV=test AUTHENTICATION_MODE=full AUTH_DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:2154/${DATABASE} REDIS_URL=redis://127.0.0.1:2163/0 GEM_HOME=unset" "$CALLED")"
script="$(cat "${WORK}/state/boot.1/script")"
for line in 'require "bundler/setup"' 'require_relative "lib/onetime"' 'require_relative "apps/web/auth/database"' \
  'Auth::Database.ensure_migrations!'; do
  assert_contains "a boot runs: ${line}" "$line" "$script"
done
assert_eq "the three boots in a row run the same script" "$script" "$(cat "${WORK}/state/boot.8/script")"
for i in 1 2 3 4 5; do
  assert_contains "instance ${i}'s output is labelled" "[Instance ${i}] Boot complete" "$OUT"
done
for i in 1 2 3; do
  assert_contains "run ${i}'s output is labelled" "[Run ${i}] Boot complete" "$OUT"
done
assert_contains "the tables are printed" "tables: accounts, schema_info" "$OUT"
assert_contains "the triggers are printed" "triggers: trg_accounts" "$OUT"

protects "a boot outside the lane runner gets the six secrets the GitHub action generates: distinct, and not in the log"
secrets="$(cat "${WORK}/state/boot.1/secrets")"
assert_eq "six secrets, each 32 bytes of hex" 6 "$(printf '%s\n' "$secrets" | grep -cE '^[0-9a-f]{64}$')"
assert_eq "the six are distinct" 6 "$(printf '%s\n' "$secrets" | sort -u | grep -c '')"
assert_eq "every boot gets the same six" "$secrets" "$(cat "${WORK}/state/boot.8/secrets")"
assert_not_contains "no secret is printed" "$(printf '%s\n' "$secrets" | head -n 1)" "$OUT"
run GITLAB_CI=true STUB_OPENSSL_VALUE="$(printf '%064x' 7)" --
assert_eq "two equal secrets exit 1" 1 "$RC"
assert_eq "and nothing boots" 0 "$BOOTED"
run GITLAB_CI=true STUB_OPENSSL_VALUE=short --
assert_eq "a value that is not 32 bytes of hex exits 1" 1 "$RC"

protects "the listing queries run against the scratch database and are ones PostgreSQL accepts"
run GITLAB_CI=true --
assert_contains "the tables come from the scratch database, ordered inside the aggregate" \
  "${PSQL} -d ${DATABASE} -At -c SELECT string_agg(tablename, ', ' ORDER BY tablename) FROM pg_tables WHERE schemaname = 'public'" "$CALLED"
assert_contains "the triggers come from the scratch database, ordered inside the aggregate" \
  "${PSQL} -d ${DATABASE} -At -c SELECT string_agg(DISTINCT trigger_name, ', ' ORDER BY trigger_name) FROM information_schema.triggers WHERE trigger_schema = 'public'" "$CALLED"
# ORDER BY after an aggregate with no GROUP BY is an error in PostgreSQL:
# the GitHub job's two queries end that way, and PostgreSQL rejects them.
assert_eq "no query orders outside its aggregate" "" "$(printf '%s\n' "$CALLED" | grep -E "WHERE .* ORDER BY" || true)"

protects "one boot of the five that exits non-zero fails the command, though its output is piped through sed"
run GITLAB_CI=true STUB_BOOT_BARRIER=5 STUB_BOOT_FAIL_CALL=3 --
assert_eq "a failed instance exits 1" 1 "$RC"
assert_matches "the failed instance is named" 'concurrent-boot: instance\(s\) [1-5] of 5 exited non-zero' "$OUT"
assert_matches "its stderr is in the log, labelled" '\[Instance [1-5]\] migration raised' "$OUT"
assert_eq "the three boots in a row do not start" 5 "$BOOTED"
assert_not_contains "nothing is listed" "pg_tables" "$CALLED"

protects "the five boots are at once: one after another they never meet on the advisory lock"
# With the barrier, a boot waits until five have started. This run has no
# failing call, so a non-zero exit here means the boots were sequential.
run GITLAB_CI=true STUB_BOOT_BARRIER=5 --
assert_eq "five boots are running before the first one finishes" 0 "$RC"

protects "a boot in a row that exits non-zero fails the command"
run GITLAB_CI=true STUB_BOOT_FAIL_CALL=7 --
assert_eq "a failed run exits 1" 1 "$RC"
assert_contains "the failed run is named" "run 2 of 3 exited non-zero" "$OUT"
assert_eq "the run after it does not start" 7 "$BOOTED"

protects "a database that cannot be created, a failed listing or an empty schema fails the command"
run GITLAB_CI=true STUB_CREATE_STATUS=1 --
assert_eq "a failed CREATE DATABASE exits 1" 1 "$RC"
assert_contains "the database is named" "could not create the database ${DATABASE}" "$OUT"
assert_eq "nothing boots without the database" 0 "$BOOTED"
run GITLAB_CI=true STUB_TABLES_STATUS=1 --
assert_eq "a failed table query exits 1" 1 "$RC"
assert_contains "the failed query is named" "could not list the tables of ${DATABASE}" "$OUT"
run GITLAB_CI=true STUB_TABLES= --
assert_eq "a database with no table exits 1" 1 "$RC"
assert_contains "the empty schema is named" "${DATABASE} has no table after 8 boots" "$OUT"
run GITLAB_CI=true STUB_TRIGGERS= --
assert_eq "a database with tables and no trigger passes" 0 "$RC"
assert_contains "no trigger is reported as none" "triggers: none" "$OUT"

finish

#!/usr/bin/env bash
#
# tools/oci/e2e.sh — bin/oci e2e <lane> [<image>]: container e2e. It boots
# the application image with RACK_ENV=production next to a Valkey container
# and runs one Playwright suite against it: the steps of the
# container-e2e-tests job in .github/workflows/e2e.yml, from "Start Redis
# service" to "Collect container logs".
#
#   lane    AUTHENTICATION_MODE   suite       what it covers
#   simple  simple                e2e/all/    credential-free journeys
#   full    full                  e2e/full/   the signed-in workspace, set up
#                                             by e2e/global.setup.ts
#   i18n    simple                e2e/i18n/   locale loading, with
#                                             I18N_ENABLED=true
#
# In order: start Valkey and the application on one Docker network (the
# application reaches Valkey there as `redis`; the GitHub job links the two
# containers), wait up to two minutes for the application, check the home
# page (and the authdb in the full lane), run Playwright, then the flaky
# gate. The flaky gate runs whether Playwright passed or not, and a test
# that passed only on a retry fails the command.
#
# The container logs go to tmp/e2e-container-logs/ on every run, before the
# containers are removed: a GitLab job's daemon is gone by after_script.
#
# When PLAYWRIGHT_JUNIT_OUTPUT_FILE names a file, Playwright's blob report is
# also converted to JUnit there (`playwright merge-reports`). The variable is
# Playwright's own, and a job on any host can set it. A failed conversion
# is reported and does not change the result.
#
# <image> defaults to $OCI_IMAGE_REF (bin/oci pull). Needs docker, curl,
# openssl, jq, and pnpm with the Playwright browser installed.
set -uo pipefail

# shellcheck source=tools/oci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/oci e2e <lane> [<image>] (lanes: simple, full, i18n; the image defaults to \$OCI_IMAGE_REF)"
{ [ "$#" -ge 1 ] && [ "$#" -le 2 ]; } || oci_usage_error "$usage"
LANE="$1"
case "$LANE" in
  simple) AUTH_MODE=simple SUITE=e2e/all/ ;;
  full) AUTH_MODE=full SUITE=e2e/full/ ;;
  i18n) AUTH_MODE=simple SUITE=e2e/i18n/ ;;
  *) oci_usage_error "not a lane: ${LANE}. ${usage}" ;;
esac
image="${2:-${OCI_IMAGE_REF:-}}"
case "$image" in
  '' | -*) oci_usage_error "$usage" ;;
esac

NETWORK=oci-e2e
VALKEY=oci-e2e-valkey
APP=oci-e2e-app
MAILPIT=oci-e2e-mailpit
containers=("$APP" "$VALKEY")
if [ "$LANE" = full ]; then
  containers+=("$MAILPIT")
fi
BASE_URL=http://localhost:3000
LOG_DIR="${OCI_REPO_ROOT}/tmp/e2e-container-logs"
REPORT=e2e/test-results/results.json
BLOB_REPORT=e2e/blob-report

for tool in curl openssl jq pnpm; do
  command -v "$tool" > /dev/null 2>&1 || oci_die "${tool} is not installed"
done
oci_require_docker
docker image inspect "$image" > /dev/null 2>&1 ||
  oci_die "the image ${image} is not in the Docker image store: bin/oci pull, or build it first"
cd "$OCI_REPO_ROOT" || exit 1

finish() {
  local rc=$?
  oci_collect_logs "$LOG_DIR" "$APP" "$VALKEY"
  if [ "$rc" -ne 0 ]; then
    oci_section_start oci_e2e_log "Application log (last 100 lines; all of it in tmp/e2e-container-logs/app.log)"
    tail -n 100 "${LOG_DIR}/app.log" 2> /dev/null || true
    oci_section_end oci_e2e_log
  fi
  oci_remove "$NETWORK" "${containers[@]}"
  exit "$rc"
}

start_app() {
  # Settings every lane shares.
  #
  # SECRET: generated for this container and passed by name, so its value
  # is in no command line.
  # HOST, SSL: the suite reaches the container at http://localhost:3000.
  # SESSION_COOKIE_SECURE=false: under RACK_ENV=production, SSL=false alone
  # leaves the cookie's Secure flag on. Over plain HTTP the session cookie
  # is then never stored and every CSRF-checked POST answers 403.
  # BRAND_PRIMARY_COLOR: the brand-customization spec asserts that the
  # mask-icon color is this value; an unbranded container renders no tag.
  # AUTH_AUTOVERIFY=true: simple-mode signups are verified at once, so
  # e2e/global.setup.ts can register and sign in its account. It has no
  # effect on verification in full mode.
  # Only the full lane reads invitation emails. Deliver them synchronously
  # to the isolated test mailbox on the app's network.
  # AUTHENTICATION_MODE: stated for every lane, so the simple lanes keep
  # testing simple mode if the default changes.
  oci_export_secrets SECRET
  docker_env=(
    -e REDIS_URL=redis://redis:6379/0
    -e SECRET
    -e HOST=localhost:3000
    -e SSL=false
    -e RACK_ENV=production
    -e SESSION_COOKIE_SECURE=false
    -e BRAND_PRIMARY_COLOR='#3B82F6'
    -e AUTH_AUTOVERIFY=true
    -e EMAILER_MODE="$mailer"
    -e AUTHENTICATION_MODE="$AUTH_MODE"
  )

  if [ "$LANE" = full ]; then
    # Full mode mounts Rodauth, whose secret guards
    # (apps/web/auth/config/base.rb) raise at boot under RACK_ENV=production
    # without AUTH_SECRET and ACCOUNT_ID_SECRET.
    # AUTH_DATABASE_URL: SQLite, created and migrated at boot. The relative
    # path resolves against the image's WORKDIR, so the file is
    # /app/data/auth.db and lives as long as the container.
    # AUTH_VERIFY_ACCOUNT_ENABLED=false: accounts are open at signup. With
    # Rodauth's verify_account on, the setup account stays unverified and
    # its sign-in answers 403.
    # CREATE_ACCOUNT_RATE_LIMIT_ENABLED=false: the suite signs up more
    # accounts from one address than the limiter allows per hour.
    # ENABLE_ORGS=true: turns on the workspace switcher that
    # e2e/full/scope-switcher.spec.ts observes.
    oci_export_secrets ACCOUNT_ID_SECRET AUTH_SECRET
    docker_env+=(
      -e SMTP_HOST=mailpit -e SMTP_PORT=1025 -e SMTP_TLS=false
      -e AUTH_DATABASE_URL=sqlite://data/auth.db
      -e ACCOUNT_ID_SECRET
      -e AUTH_SECRET
      -e AUTH_VERIFY_ACCOUNT_ENABLED=false
      -e CREATE_ACCOUNT_RATE_LIMIT_ENABLED=false
      -e ENABLE_ORGS=true
    )
  fi

  # Internationalization is off by default; without it the server offers
  # only `en` and e2e/i18n/ has no other locale to load. The simple lane
  # keeps testing the default.
  if [ "$LANE" = i18n ]; then
    docker_env+=(-e I18N_ENABLED=true)
  fi

  docker run -d --name "$APP" --network "$NETWORK" -p 3000:3000 "${docker_env[@]}" "$image" > /dev/null ||
    oci_die "could not start a container from ${image}"
}

# Up to two minutes: 24 attempts, 5 seconds apart.
wait_for_app() {
  local attempt
  for attempt in $(seq 1 24); do
    if curl -f -s --max-time 5 "${BASE_URL}/health" > /dev/null 2>&1 ||
      curl -f -s --max-time 5 "${BASE_URL}/" > /dev/null 2>&1; then
      printf 'bin/oci e2e: the application answers (attempt %s)\n' "$attempt"
      return 0
    fi
    printf 'Waiting for the application to respond...\n'
    sleep 5
  done
  oci_die "the application did not answer at ${BASE_URL} within two minutes"
}

check_health() {
  local code body
  code="$(oci_http_status "${BASE_URL}/" 10)"
  [ "$code" = 200 ] || oci_die "the home page answered HTTP ${code}, not 200"
  # The page must carry the injected bootstrap state.
  body="$(curl -s --max-time 10 "${BASE_URL}/")"
  case "$body" in
    *__BOOTSTRAP_ME__*) ;;
    *)
      printf 'Content preview: %s...\n' "${body:0:200}" >&2
      oci_die "the home page does not contain __BOOTSTRAP_ME__"
      ;;
  esac
  # The Rodauth migrations run only in full mode, and they create the
  # authdb. Without the file the lane would test simple mode under another
  # name, or /app/data is not writable.
  if [ "$LANE" = full ]; then
    if ! docker exec "$APP" test -f /app/data/auth.db; then
      docker exec "$APP" ls -la /app/data || true
      oci_die "the full lane's authdb is not at /app/data/auth.db"
    fi
    printf 'bin/oci e2e: authdb present at /app/data/auth.db\n'
  fi
  printf 'bin/oci e2e: health checks passed\n'
}

# The suite, with the reporters of e2e/playwright.config.ts's CI branch. No
# --reporter here: on the command line it replaces the whole list, and the
# flaky gate below reads the JSON report.
run_playwright() {
  # The account e2e/global.setup.ts registers for the `full` project. The
  # other lanes' projects do not use it.
  TEST_USER_EMAIL="e2e-$(openssl rand -hex 8)@example.com"
  TEST_USER_PASSWORD="$(openssl rand -base64 24)"
  export TEST_USER_EMAIL TEST_USER_PASSWORD
  export PLAYWRIGHT_BASE_URL="$BASE_URL" CI=true
  # The container's secrets are in this shell's environment, which is how
  # `docker run -e NAME` got them. Playwright and the browsers it starts do
  # not get them: on GitHub they are in another step's environment.
  # The trailing slash matters: a command-line filter matches part of a path.
  env -u SECRET -u ACCOUNT_ID_SECRET -u AUTH_SECRET pnpm test:playwright "$SUITE"
}

junit_report() {
  local output
  [ -n "${PLAYWRIGHT_JUNIT_OUTPUT_FILE:-}" ] || return 0
  if output="$(pnpm exec playwright merge-reports --reporter junit "$BLOB_REPORT" 2>&1)"; then
    printf 'bin/oci e2e: JUnit report in %s\n' "$PLAYWRIGHT_JUNIT_OUTPUT_FILE"
  else
    printf '%s\nbin/oci e2e: no JUnit report: could not convert %s\n' "$output" "$BLOB_REPORT" >&2
  fi
}

# A test that passed only on a retry is a failure here, not a pass.
flaky_gate() {
  local flaky
  if [ ! -f "$REPORT" ]; then
    printf 'Playwright JSON report not found at %s.\n' "$REPORT" >&2
    printf 'The reporter list is broken (see e2e/playwright.config.ts).\n' >&2
    return 1
  fi
  flaky="$(jq -r '.stats.flaky // 0' "$REPORT")" || return 1
  [[ "$flaky" =~ ^[0-9]+$ ]] || {
    printf '%s gives no flaky count (got: %s).\n' "$REPORT" "$flaky" >&2
    return 1
  }
  if [ "$flaky" -gt 0 ]; then
    printf '%s test(s) in the %s lane passed only on retry (flaky outcome).\n' "$flaky" "$LANE" >&2
    printf 'A flaky test fails the lane: fix it, or quarantine it through e2e/QUARANTINE.md.\n' >&2
    printf 'Flaky tests:\n' >&2
    jq -r '.. | objects | select(has("tests")) | select(any(.tests[]?; .status == "flaky"))
           | "  - \(.file):\(.line) › \(.title)"' "$REPORT" >&2
    return 1
  fi
  printf 'bin/oci e2e: no test in the %s lane passed only on retry\n' "$LANE"
}

# Leftovers of an earlier run on the same daemon.
oci_remove "$NETWORK" "${containers[@]}"
trap finish EXIT

oci_section_start oci_e2e_start "Start Valkey and ${image} (${LANE} lane, ${AUTH_MODE} auth mode)"
oci_valkey_up "$NETWORK" "$VALKEY"
mailer='logger'
if [ "$LANE" = full ]; then
  docker run -d --name "$MAILPIT" --network "$NETWORK" --network-alias mailpit -p 127.0.0.1::8025 \
    axllent/mailpit:v1.31.6@sha256:23fe39e81bde596a918000b3135c0f85dc8bb4c9ea6be274b051143f3e300387 > /dev/null ||
    oci_die "could not start Mailpit"
  mailbox="$(docker port "$MAILPIT" 8025/tcp)" || oci_die "could not find the Mailpit HTTP port"
  export MAILPIT_URL="http://${mailbox}"
  mailer='smtp'
fi
start_app
wait_for_app
check_health
oci_section_end oci_e2e_start

printf 'bin/oci e2e: Playwright %s against the %s lane (%s auth mode)\n' "$SUITE" "$LANE" "$AUTH_MODE"
playwright_status=0
run_playwright || playwright_status=$?
printf 'bin/oci e2e: Playwright exit %s\n' "$playwright_status"

junit_report
gate_status=0
flaky_gate || gate_status=1

# The command's status is Playwright's when it failed, and otherwise the
# gate's. The last line is a test and not an `exit`: shellcheck reads the
# EXIT trap as unreachable after an unconditional exit.
[ "$playwright_status" -eq 0 ] || exit "$playwright_status"
[ "$gate_status" -eq 0 ]

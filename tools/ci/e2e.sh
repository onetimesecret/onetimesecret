#!/usr/bin/env bash
#
# tools/ci/e2e.sh — bin/ci e2e <profile>: boot the application on this
# machine and run a browser suite against it. Each profile is the steps of
# one GitHub job, in its order, with its commands and pass conditions:
#
#   full-auth       e2e-full-auth.yml, row `full`. Full auth mode in the
#                   production environment with account verification on:
#                   signup sends a verification email over SMTP to Mailpit,
#                   through RabbitMQ and the email worker.
#   simple-auth     e2e-full-auth.yml, row `simple`. Simple auth mode with
#                   autoverify off: signup sends the welcome email inline.
#   tenant-connect  e2e-tenant-connect.yml. Full auth mode in the test
#                   environment, with the OmniAuth test-mode shim loaded into
#                   the server process only, and a seeded tenant.
#   visual          visual.yml. bin/visual against the committed baselines,
#                   then bin/visual --archive for the rendered set.
#
# What the job provides before this command: the test services the profile
# uses (bin/ci services up), gems and node modules, etc/ seeded from
# etc/defaults, generated/locales and generated/schemas, the built frontend
# in public/web/dist, and jq. The first three profiles also need Playwright's
# Chromium; visual needs a container runtime and no browser on this machine.
#
# One configuration. The server, the worker, the seed script and Playwright
# have to agree on the datastore, the auth database, the secrets and the
# fixture values. On GitHub $GITHUB_ENV does that. Here the settings are
# written once to tmp/e2e-<profile>.env and loaded into this command, and
# every process it starts inherits them. The file has the secrets in it and
# is not an artifact; the log shows the settings without them.
#
# Steps, each a section in the job log:
#
#   env           the env file: bin/ci secrets, then the profile's settings
#   worker-check  full-auth: bin/ots worker --check, which also declares the
#                 queue the first signup publishes to
#   server        bin/ots server in the background, log under tmp/ci/
#   ready         bin/ci wait-http for a page with __BOOTSTRAP_ME__ in it
#   boot-log      tenant-connect: the two log lines the journey depends on
#   seed          tenant-connect: e2e/system/tenant_connect_seed.rb
#   worker        full-auth: the email worker in the background, then its
#                 start line in its log
#   playwright    pnpm test:playwright with the profile's specs and project
#   flaky         bin/ci flaky-gate, after every Playwright run, a failed one
#                 included
#
# A failed step ends the run. The command then prints what the GitHub job
# prints on failure (log tails, the Mailpit mailbox, the RabbitMQ queues) and
# the state and logs of the test services, stops the server and the worker,
# and exits with the failed step's status. A job's Docker daemon is gone by
# after_script, so none of this can wait until then.
#
# Differences from the GitHub jobs:
#
#   - No bin/setup and no frontend build here; the job prepares the checkout.
#   - The server and worker logs are tmp/ci/e2e-<profile>-{server,worker}.log,
#     in the directory the job keeps as an artifact.
#   - LANG is the machine's own UTF-8 locale when it has one, else the
#     workflows' en_US.UTF-8. The Ruby image has C.UTF-8 and no en_US.UTF-8,
#     and a locale that does not exist leaves Ruby reading files as US-ASCII.
#   - The wait for the server ends at once when the server process is gone,
#     and each request has a 10 second limit.
#   - visual: Valkey is the compose.test.yml service on port 2163, where the
#     workflow uses a service container on 6379. No merge request comment.
#   - The test services are left running; the job's container is discarded.
#
# GEM_HOME and BUNDLE_APP_CONFIG are unset, as in bin/ci prepare and bin/ci
# lane: the Ruby image sets both, and with them Bundler does not find the
# gems bin/ci prepare installed.
#
# It starts processes and writes under tmp/ and e2e/; it installs nothing
# and changes no system setting, so it runs outside a GitLab job too. It
# listens on port 7143 and writes to database 0 of the test Valkey.
#
# For the offline suite in tools/ci/tests/ only: BIN_CI_E2E_ROOT is the
# directory to run in, in place of the checkout, and BIN_CI_E2E_POLL_SECONDS
# the pause between readiness checks, in place of 2.
set -uo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/ci e2e <profile> (full-auth, simple-auth, tenant-connect or visual)"
[ "$#" -eq 1 ] || ci_usage_error "$usage"
profile="$1"
case "$profile" in
  full-auth | simple-auth | tenant-connect | visual) ;;
  *) ci_usage_error "not a profile: ${profile}. ${usage}" ;;
esac

ROOT="${BIN_CI_E2E_ROOT:-$CI_REPO_ROOT}"
POLL="${BIN_CI_E2E_POLL_SECONDS:-2}"
cd "$ROOT" || exit 1
unset GEM_HOME BUNDLE_APP_CONFIG
CI_OUT_DIR="${ROOT}/tmp/ci"
mkdir -p tmp/ci || exit 1

ENV_FILE="tmp/e2e-${profile}.env"
SERVER_LOG="tmp/ci/e2e-${profile}-server.log"
WORKER_LOG="tmp/ci/e2e-${profile}-worker.log"
# bin/visual starts its own server and names its own log.
[ "$profile" = visual ] && SERVER_LOG=tmp/visual-server.log
REPORT=e2e/test-results/results.json
# The two lines the worker logs once its classes are resolved and Sneakers
# is about to run. A worker that has not finished booting and a worker that
# died both look like an email that never arrives, 30 seconds into a test.
WORKER_STARTED='Starting [0-9]+ worker|Workers: '
SERVER_PID=''
WORKER_PID=''
ENV_LOADED=false

# ── The env file ─────────────────────────────────────────────────────────

# One setting, quoted for the shell that reads the file back.
put() { # <name> <value>
  printf '%s=%q\n' "$1" "$2" >> "$ENV_FILE"
}

random_hex() {
  local value
  value="$(openssl rand -hex 32)" || return 1
  [ "${#value}" -eq 64 ] || return 1
  printf '%s' "$value"
}

# The machine's UTF-8 locale when LANG names one, else the workflows' value.
utf8_locale() {
  case "${LANG:-}" in
    *.[Uu][Tt][Ff]-8 | *.[Uu][Tt][Ff]8) printf '%s' "$LANG" ;;
    *) printf 'en_US.UTF-8' ;;
  esac
}

# e2e-full-auth.yml, "Provision lane env", for its two rows.
env_auth() { # full|simple
  local mode="$1" port=7143 secret
  # The workflow's own env block: Playwright's Mailpit helper reads
  # MAILPIT_URL.
  put APP_PORT "$port"
  put APP_URL "http://localhost:${port}"
  put MAILPIT_URL http://127.0.0.1:12125
  put E2E_MODE "$mode"

  # Production, not test: etc/defaults/auth.defaults.yaml turns
  # verify_account off under RACK_ENV=test, and the suite would then send no
  # email and pass.
  put RACK_ENV production
  put LANG "$(utf8_locale)"
  put SSL false
  # Plain HTTP in production mode: without this the session cookie is marked
  # Secure, is never written, and every CSRF-checked POST answers 403.
  put SESSION_COOKIE_SECURE false
  put HOST "localhost:${port}"
  # Plain text logs: the worker gate below reads one, and so does whoever
  # opens the artifact.
  put LOG_FORMATTER default

  # Verification is required in both modes. In simple mode autoverify off is
  # the row's subject. Full-mode signup does not read it.
  put AUTHENTICATION_MODE "$mode"
  put AUTH_AUTOVERIFY false
  put AUTH_SIGNUP true
  put AUTH_SIGNIN true
  if [ "$mode" = full ]; then
    put AUTH_VERIFY_ACCOUNT_ENABLED true
    # session-consistency.spec.ts enrols a TOTP key; with this off that
    # scenario skips itself.
    put AUTH_MFA_ENABLED true
    # A sqlite auth database, migrated at boot.
    put AUTH_DATABASE_URL sqlite://tmp/e2e-full-auth.db
    # Full mode in production requires it; bin/ci secrets does not write it.
    secret="$(random_hex)" || return 1
    put ACCOUNT_ID_SECRET "$secret"
  else
    # Exercise a second verification email after the first window.
    put AUTH_VERIFICATION_EMAIL_WINDOW 1
  fi

  put REDIS_URL redis://127.0.0.1:2163/0

  # Mail over SMTP into Mailpit, which terminates no TLS. Unset, SMTP_TLS
  # means STARTTLS.
  put EMAILER_MODE smtp
  put SMTP_HOST 127.0.0.1
  put SMTP_PORT 2125
  put SMTP_TLS false
  put FROM_EMAIL "e2e-${mode}-auth@test.onetimesecret.com"
  put FROM_NAME 'Onetime Secret E2E'

  # Full mode enqueues the email on RabbitMQ and the worker delivers it.
  # No path on the URL: that is the default vhost, the one the broker has.
  if [ "$mode" = full ]; then
    put JOBS_ENABLED true
    put RABBITMQ_URL amqp://guest:guest@127.0.0.1:2156
  else
    put JOBS_ENABLED false
  fi

  # The specs create several accounts from one address per run, and retries
  # repeat that; the default limit is 10 an hour.
  put CREATE_ACCOUNT_RATE_LIMIT_ENABLED false

  put BILLING_ENABLED false
  put DOMAINS_ENABLED false
  put I18N_ENABLED true
  put I18N_DEFAULT_LOCALE en
}

# e2e-tenant-connect.yml, "Provision tenant Connect lane env".
env_tenant() {
  local port=7143 secret
  local tenant=tenant.example.com unverified=unverified.example.com canonical=canonical.example.org
  put APP_PORT "$port"
  put APP_URL "http://127.0.0.1:${port}"
  put TENANT_HOST "$tenant"
  put UNVERIFIED_TENANT_HOST "$unverified"
  put CANONICAL_HOST "$canonical"

  # The boot shim refuses to load outside the test environment.
  put RACK_ENV test
  put LANG "$(utf8_locale)"
  put SSL false
  # The canonical host is on another registrable domain than the tenants, so
  # each tenant host is a custom domain and not a peer of the canonical one.
  put HOST "${canonical}:${port}"
  put DEFAULT_DOMAIN "$canonical"
  put LOG_FORMATTER default

  put AUTHENTICATION_MODE full
  put AUTH_SIGNUP true
  put AUTH_SIGNIN true
  put AUTH_DATABASE_URL sqlite://tmp/e2e-tenant-connect.db
  put DOMAINS_ENABLED true
  # A strategy that checks ownership: the verified tenant is served, the
  # unverified one answers 404.
  put DOMAINS_VALIDATION_STRATEGY caddy_on_demand
  put ORGS_SSO_ENABLED true
  secret="$(random_hex)" || return 1
  put ACCOUNT_ID_SECRET "$secret"

  # The test environment refuses a datastore on any other port.
  put REDIS_URL redis://127.0.0.1:2163/0

  put EMAILER_MODE logger
  put JOBS_ENABLED false
  put BILLING_ENABLED false
  put I18N_ENABLED true
  put I18N_DEFAULT_LOCALE en

  # The armed tuple: read by the boot shim, the seed script and the spec.
  # E2E_TENANT_CONNECT_ARMED is also what makes the tenant-connect project
  # exist in e2e/playwright.config.ts.
  put E2E_TENANT_CONNECT_ARMED 1
  put E2E_TENANT_CONNECT_ORIGIN "http://${tenant}:${port}"
  put E2E_TENANT_CONNECT_PROVIDER oidc
  put E2E_TENANT_CONNECT_UID system-connect-subject
  put E2E_TENANT_CONNECT_IDP_EMAIL victim@example.test
  put E2E_TENANT_CONNECT_ISSUER https://idp.example.test
  put E2E_TENANT_CONNECT_PASSWORD 'TestPassword123!'
  put E2E_TENANT_CONNECT_OWNER_EMAIL owner@example.test
  put E2E_TENANT_CONNECT_SECOND_EMAIL member@example.test
  put E2E_TENANT_CONNECT_UNVERIFIED_ORIGIN "http://${unverified}:${port}"

  rm -f tmp/e2e-tenant-connect.db
}

# visual.yml, "Provision ephemeral visual-lane env". One SECRET for both
# bin/visual passes: they share one Valkey, the first boot records a verifier
# for the SECRET it saw, and a second SECRET would make every reveal answer
# 503.
env_visual() {
  local secret
  # bin/visual expects a shell direnv has loaded.
  put OTS_ENV_LOADED 1
  secret="$(random_hex)" || return 1
  put SECRET "$secret"
  put REDIS_URL redis://127.0.0.1:2163/0
}

# The settings, without the values of secrets and passwords.
print_env() {
  local line name
  while IFS= read -r line; do
    name="${line%%=*}"
    case "$name" in
      *SECRET* | *PASSWORD*) printf '  %s=(not shown)\n' "$name" ;;
      *) printf '  %s\n' "$line" ;;
    esac
  done < "$ENV_FILE"
}

provision() {
  local secrets="${CI_TOOL_DIR}/secrets.sh"
  (umask 077 && : > "$ENV_FILE") || return 1
  case "$profile" in
    full-auth) "${BASH:-bash}" "$secrets" "$ENV_FILE" && env_auth full ;;
    simple-auth) "${BASH:-bash}" "$secrets" "$ENV_FILE" && env_auth simple ;;
    tenant-connect) "${BASH:-bash}" "$secrets" "$ENV_FILE" && env_tenant ;;
    visual) env_visual ;;
  esac || return 1
  printf 'bin/ci e2e %s: settings in %s:\n' "$profile" "$ENV_FILE"
  print_env
  # Chromium is started with --disable-dev-shm-usage (a Playwright default),
  # so this size is for reading a browser crash, not a requirement.
  if [ -d /dev/shm ]; then
    printf 'bin/ci e2e %s: /dev/shm: %s\n' "$profile" "$(df -h /dev/shm 2> /dev/null | awk 'NR == 2 { print $2 }')"
  fi
  if [ "$profile" != visual ] && [ ! -d public/web/dist ]; then
    printf 'bin/ci e2e %s: public/web/dist is missing. The server serves the built frontend: the job takes it from frontend-build, and pnpm run build makes it.\n' "$profile" >&2
    return 1
  fi
}

load_env() {
  set -a
  # shellcheck source=/dev/null
  . "$ENV_FILE"
  set +a
  ENV_LOADED=true
}

# ── The steps ────────────────────────────────────────────────────────────

# --check runs the queue declaration the worker runs and exits: 0 when the
# topology is in place, 3 when RabbitMQ is unreachable, 2 for a
# configuration error. A message published before the queue exists is
# dropped by the broker without an error.
worker_check() {
  bin/ots worker --check --queues=email.message.send
}

boot_server() {
  if [ "$profile" = tenant-connect ]; then
    # The shim is in this process's environment and no other. bundler/setup
    # is named ahead of it, so its `require 'omniauth'` finds the locked gem
    # in every Ruby process that reads RUBYOPT. The first of those is
    # `bundle` itself, which loads the shim before it has set anything up:
    # with the gems in vendor/bundle and no GEM_HOME, the workflow's bare
    # `-r<shim>` fails there with "cannot load such file -- omniauth".
    RUBYOPT='-rbundler/setup -r./e2e/system/tenant_connect_test_boot.rb' \
      bundle exec bin/ots server --port="$APP_PORT" > "$SERVER_LOG" 2>&1 < /dev/null &
  else
    bin/ots server --port="$APP_PORT" > "$SERVER_LOG" 2>&1 < /dev/null &
  fi
  SERVER_PID=$!
  printf 'bin/ci e2e %s: server pid %s, log %s\n' "$profile" "$SERVER_PID" "$SERVER_LOG"
}

# 60 requests 2 seconds apart, as in the workflows.
wait_for_server() {
  "${BASH:-bash}" "${CI_TOOL_DIR}/wait-http.sh" "${APP_URL}/" --contains __BOOTSTRAP_ME__ \
    --attempts 60 --interval "$POLL" --timeout 10 --pid "$SERVER_PID"
}

# Two facts of the boot that the journey depends on, checked before anything
# else runs: the application registered the placeholder tenant OIDC route
# (ORGS_SSO_ENABLED), and the shim loaded into the server and armed OmniAuth
# test mode. Without the second the callback would try to reach the
# fictional issuer.
check_boot_log() {
  local rc=0
  if ! grep -qF "Registering OIDC route 'oidc' for tenant SSO" "$SERVER_LOG"; then
    printf 'bin/ci e2e %s: the placeholder OIDC route did not register (ORGS_SSO_ENABLED?)\n' "$profile" >&2
    rc=1
  fi
  if ! grep -qF '[tenant_connect_test_boot] OmniAuth test mode armed' "$SERVER_LOG"; then
    printf 'bin/ci e2e %s: the boot shim did not load into the server process (RUBYOPT?)\n' "$profile" >&2
    rc=1
  fi
  return "$rc"
}

# Migrates the auth database (the boot initializer skips that in the test
# environment), then seeds the tenant, the accounts and their memberships.
seed_tenant() {
  bundle exec ruby e2e/system/tenant_connect_seed.rb
}

start_worker() {
  bin/ots worker --queues=email.message.send --concurrency=2 > "$WORKER_LOG" 2>&1 < /dev/null &
  WORKER_PID=$!
  printf 'bin/ci e2e %s: worker pid %s, log %s\n' "$profile" "$WORKER_PID" "$WORKER_LOG"
}

# 45 checks 2 seconds apart, as in the workflow. The start line shows that
# the process reached the point before it forks, not that a consumer is
# bound; the queue is declared by then, so a message waits in it.
wait_for_worker() {
  for _ in $(seq 1 45); do
    if grep -Eq "$WORKER_STARTED" "$WORKER_LOG" 2> /dev/null; then
      printf 'Worker running:\n'
      grep -E "$WORKER_STARTED" "$WORKER_LOG" || true
      return 0
    fi
    if ! kill -0 "$WORKER_PID" 2> /dev/null; then
      printf 'bin/ci e2e %s: the worker process exited before it logged a start line\n' "$profile" >&2
      return 1
    fi
    sleep "$POLL"
  done
  printf 'bin/ci e2e %s: the worker logged no start line in 45 checks\n' "$profile" >&2
  return 1
}

# The specs of the full row are a list, not the directory: the other specs
# under e2e/auth/ need an identity provider or billing. PLAYWRIGHT_BASE_URL
# also keeps the config from starting a second server. No --reporter: on the
# command line it replaces the config's list, and with it the JSON report
# the flaky gate reads.
run_playwright() {
  local base="$APP_URL"
  local -a arguments
  case "$profile" in
    full-auth)
      arguments=(
        e2e/auth/signup-redirect-preservation.spec.ts
        e2e/auth/sso-missing-email.spec.ts
        e2e/auth/session-consistency.spec.ts
        e2e/all/auth-hydration.spec.ts
        --project=chromium
      )
      ;;
    simple-auth) arguments=(e2e/auth/simple-mode-email-verification.spec.ts --project=chromium) ;;
    tenant-connect)
      base="$E2E_TENANT_CONNECT_ORIGIN"
      arguments=(--project=tenant-connect)
      ;;
  esac
  PLAYWRIGHT_BASE_URL="$base" CI=true pnpm test:playwright "${arguments[@]}"
}

flaky_gate() {
  "${BASH:-bash}" "${CI_TOOL_DIR}/flaky-gate.sh" "$REPORT"
}

# ── Running them ─────────────────────────────────────────────────────────

# One step: a section in the job log, then its result and duration.
step() { # <id> <title> <command> [<argument>...]
  local id="$1" title="$2" started=$SECONDS rc=0
  shift 2
  ci_section_start "e2e_${id}" "$title"
  "$@" || rc=$?
  ci_section_end "e2e_${id}"
  if [ "$rc" -eq 0 ]; then
    printf 'bin/ci e2e %s: %s: ok after %ss\n' "$profile" "$id" "$((SECONDS - started))"
  else
    printf 'bin/ci e2e %s: %s: FAILED (exit %s) after %ss\n' "$profile" "$id" "$rc" "$((SECONDS - started))" >&2
  fi
  return "$rc"
}

run_suite() {
  local rc=0
  step env "Settings for ${profile}" provision || return
  load_env
  if [ "$profile" = full-auth ]; then
    step worker-check "Validate the worker configuration and declare the queue" worker_check || return
  fi
  step server "Boot the application server" boot_server || return
  step ready "Wait for the server to serve a bootstrapped page" wait_for_server || return
  if [ "$profile" = tenant-connect ]; then
    step boot-log "The tenant OIDC route registered and the shim armed the server" check_boot_log || return
    step seed "Seed the tenant, accounts and memberships" seed_tenant || return
  fi
  if [ "$profile" = full-auth ]; then
    step worker "Start the email worker and wait for its start line" start_and_wait_for_worker || return
  fi
  step playwright "Playwright" run_playwright || rc=$?
  # After every Playwright run: a failed run can also have a flaky test.
  step flaky "Flaky tests (passed only on a retry)" flaky_gate || [ "$rc" -ne 0 ] || rc=1
  return "$rc"
}

start_and_wait_for_worker() {
  start_worker && wait_for_worker
}

# The comparison, then the rendered set. The second pass boots and seeds
# again: the first used up the fixtures that a reveal destroys.
run_visual() {
  step env "Settings for ${profile}" provision || return
  load_env
  step compare "bin/visual: compare against the committed baselines" bin/visual || return
  step archive "bin/visual --archive: render the full set" \
    bin/visual --archive e2e/visual/.artifacts/render || return
}

# ── After a failure ──────────────────────────────────────────────────────

show_tail() { # <id> <file> <lines>
  ci_section_start "e2e_${1}" "${2} (last ${3} lines)"
  if [ -f "$2" ]; then
    tail -n "$3" "$2"
  else
    printf 'no %s\n' "$2"
  fi
  ci_section_end "e2e_${1}"
}

# An email that never arrives has three causes: the server did not enqueue
# it, the worker did not consume it, or the worker's SMTP delivery failed.
# The server log, the worker log, the mailbox and the queue depths together
# tell them apart.
forensics() {
  if [ "$profile" = tenant-connect ] && [ -f "$SERVER_LOG" ]; then
    # The auth events tell a refusal at a gate from a regression in the page.
    ci_section_start e2e_auth_events "${SERVER_LOG} (auth events)"
    grep -E 'omniauth_|tenant_connect_|reauth' "$SERVER_LOG" | tail -n 100
    ci_section_end e2e_auth_events
  fi
  if [ "$profile" = visual ]; then
    show_tail server_log "$SERVER_LOG" 100
  else
    show_tail server_log "$SERVER_LOG" 200
  fi
  [ -f "$WORKER_LOG" ] && show_tail worker_log "$WORKER_LOG" 200
  case "$profile" in
    full-auth | simple-auth)
      ci_compose_select mailpit
      if [ "$ENV_LOADED" = true ]; then
        ci_section_start e2e_mailpit "Mailpit message summaries"
        curl -fsS "${MAILPIT_URL}/api/v1/messages?limit=50" | jq '.' ||
          printf 'Mailpit API unreachable at %s\n' "$MAILPIT_URL"
        ci_section_end e2e_mailpit
      fi
      if [ "$profile" = full-auth ]; then
        ci_section_start e2e_rabbitmq "RabbitMQ queues"
        docker compose "${CI_COMPOSE_ARGS[@]}" exec -T rabbitmq \
          rabbitmqctl list_queues name messages consumers
        ci_section_end e2e_rabbitmq
      fi
      ;;
  esac
  ci_section_start e2e_services "Test services"
  ci_dump_services
  ci_section_end e2e_services
}

# TERM, then KILL when the process is still there after 10 seconds.
stop() { # <pid>
  local pid="$1"
  [ -n "$pid" ] || return 0
  kill "$pid" 2> /dev/null || return 0
  for _ in $(seq 1 50); do
    kill -0 "$pid" 2> /dev/null || break
    sleep 0.2
  done
  kill -9 "$pid" 2> /dev/null
  wait "$pid" 2> /dev/null
  return 0
}

stop_processes() {
  stop "$WORKER_PID"
  stop "$SERVER_PID"
}
trap stop_processes EXIT

# The command's exit status is this function's: the profile's steps, then
# the report of a failure. The server and the worker are stopped on the way
# out.
main() {
  local started=$SECONDS status=0
  if [ "$profile" = visual ]; then
    run_visual || status=$?
  else
    run_suite || status=$?
  fi
  [ "$status" -eq 0 ] || forensics
  printf 'bin/ci e2e %s: exit %s after %ss\n' "$profile" "$status" "$((SECONDS - started))"
  return "$status"
}
main

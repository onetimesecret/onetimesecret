#!/usr/bin/env bash
#
# tools/ci/tests/e2e-test.sh
#
# `bin/ci e2e <profile>` in a scratch directory (BIN_CI_E2E_ROOT), against
# stand-ins: `bin/ots` and `bin/visual` in that directory, and `pnpm`,
# `bundle`, `ruby`, `curl` and `docker` on PATH. openssl and jq are the real
# ones.
#
# WHAT THIS PROTECTS
#
# The command is the steps of three GitHub jobs. Two things can go wrong
# without any job turning red.
#
# The settings can differ from the workflow's. A suite then boots a server
# that sends no email, or runs with verification off, and passes having
# tested nothing. So the env file each profile writes is compared, name by
# name and value by value, with what the workflow's own provisioning step
# writes when it is run here.
#
# A step that decides the verdict can stop running, or stop counting. The
# flaky gate has to run after a failed Playwright run; a missing report has
# to fail; a server that never serves the page, a worker that never starts
# and a boot without the test-mode shim have to end the run before
# Playwright starts, because the failures they cause inside the suite read
# as product bugs. Each of those is a case below.
#
# The commands are checked against the workflow text too: a spec added to
# e2e-full-auth.yml and not to this command would run nowhere once the
# workflow is disabled.
#
# These cases read the workflow files. When a workflow is deleted, its cases
# go with it; the cases on behaviour stay.
#
# The stand-ins are written, and the workflow text is matched, as literal
# shell: a `$` in single quotes here is meant to stay one.
# shellcheck disable=SC2016
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
E2E="${REPO_ROOT}/tools/ci/e2e.sh"
AUTH_WORKFLOW="${REPO_ROOT}/.github/workflows/e2e-full-auth.yml"
TENANT_WORKFLOW="${REPO_ROOT}/.github/workflows/e2e-tenant-connect.yml"
VISUAL_WORKFLOW="${REPO_ROOT}/.github/workflows/visual.yml"
SECRETS_ACTION="${REPO_ROOT}/.github/actions/generate-test-secrets/action.yml"

WORK="$(mktemp -d)"
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
PIDS="${WORK}/pids"
ROOT=""
# A case that fails partway can leave a stand-in server behind.
trap 'xargs kill < "$PIDS" 2> /dev/null; rm -rf "$WORK"' EXIT
mkdir -p "$STUBS"
: > "$PIDS"

printf '%s\n' "$ASSERT_SUITE"

for file in "$AUTH_WORKFLOW" "$TENANT_WORKFLOW" "$VISUAL_WORKFLOW" "$SECRETS_ACTION"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

# ── Stand-ins ────────────────────────────────────────────────────────────
#
# Each logs "<name> <arguments> | <variables it was given>" to $STUB_CALLS.

# bin/ots. `server` and `worker` print their log lines (which bin/ci e2e
# redirects to a file) and then stay until they are stopped, as the real ones
# do. The server marks itself up after its log lines, and the curl stand-in
# answers from then on, so a readiness request never gets ahead of the boot.
# STUB_SERVER=exits and STUB_WORKER=exits end them at once, before that.
OTS_STUB='#!/usr/bin/env bash
printf "ots %s | GEM_HOME=%s BUNDLE_APP_CONFIG=%s RUBYOPT=%s RACK_ENV=%s\n" "$*" \
  "${GEM_HOME-unset}" "${BUNDLE_APP_CONFIG-unset}" "${RUBYOPT-unset}" "${RACK_ENV-unset}" >> "$STUB_CALLS"
case "${1:-} ${2:-}" in
  "worker --check") exit "${STUB_WORKER_CHECK_STATUS:-0}" ;;
  server\ *)
    printf "%s\n" "${STUB_SERVER_LOG-Registering OIDC route '"'oidc'"' for tenant SSO
[tenant_connect_test_boot] OmniAuth test mode armed}"
    [ "${STUB_SERVER:-stays}" = exits ] && exit 1
    echo "$$" >> "$STUB_PIDS"
    : > tmp/stub-server-up
    exec sleep 300
    ;;
  worker\ *)
    printf "%s\n" "${STUB_WORKER_LOG-I, Workers: EmailWorker
I, Starting 2 workers}"
    [ "${STUB_WORKER:-stays}" = exits ] && exit 1
    echo "$$" >> "$STUB_PIDS"
    exec sleep 300
    ;;
esac'

# bin/visual: the comparison exits with STUB_COMPARE_STATUS, the archive
# pass with STUB_ARCHIVE_STATUS.
VISUAL_STUB='#!/usr/bin/env bash
printf "visual %s | OTS_ENV_LOADED=%s REDIS_URL=%s SECRET=%s chars GEM_HOME=%s\n" "$*" \
  "${OTS_ENV_LOADED-unset}" "${REDIS_URL-unset}" "${#SECRET}" "${GEM_HOME-unset}" >> "$STUB_CALLS"
printf "%s\n" "${SECRET-}" >> "$STUB_CALLS.secrets"
echo "server log line" > tmp/visual-server.log
[ "${1:-}" = --archive ] && exit "${STUB_ARCHIVE_STATUS:-0}"
exit "${STUB_COMPARE_STATUS:-0}"'

# pnpm: Playwright. Writes the JSON report with STUB_FLAKY flaky tests,
# unless STUB_REPORT=none, and exits with STUB_PNPM_STATUS.
cat > "${STUBS}/pnpm" << 'STUB'
#!/usr/bin/env bash
printf 'pnpm %s | CI=%s PLAYWRIGHT_BASE_URL=%s MAILPIT_URL=%s\n' "$*" \
  "${CI-unset}" "${PLAYWRIGHT_BASE_URL-unset}" "${MAILPIT_URL-unset}" >> "$STUB_CALLS"
if [ "${STUB_REPORT:-written}" != none ]; then
  mkdir -p e2e/test-results
  printf '{ "suites": [], "stats": { "flaky": %s } }\n' "${STUB_FLAKY:-0}" > e2e/test-results/results.json
fi
exit "${STUB_PNPM_STATUS:-0}"
STUB
# bundle: `bundle exec <command>` runs the command, so that the server
# started through it is the bin/ots stand-in.
cat > "${STUBS}/bundle" << 'STUB'
#!/usr/bin/env bash
printf 'bundle %s | GEM_HOME=%s RUBYOPT=%s\n' "$*" "${GEM_HOME-unset}" "${RUBYOPT-unset}" >> "$STUB_CALLS"
if [ "${1:-}" = exec ]; then
  shift
  exec "$@"
fi
STUB
# ruby: the seed script.
cat > "${STUBS}/ruby" << 'STUB'
#!/usr/bin/env bash
printf 'ruby %s | RUBYOPT=%s RACK_ENV=%s REDIS_URL=%s\n' "$*" \
  "${RUBYOPT-unset}" "${RACK_ENV-unset}" "${REDIS_URL-unset}" >> "$STUB_CALLS"
exit "${STUB_SEED_STATUS:-0}"
STUB
# curl: the readiness request (-o <file>) is refused until the server
# stand-in is up, then gets STUB_PAGE as its body and a 200. Any other
# request (the Mailpit API) gets an empty mailbox.
cat > "${STUBS}/curl" << 'STUB'
#!/usr/bin/env bash
out=""
url=""
while [ "$#" -gt 0 ]; do
  [ "$1" = -o ] && out="$2"
  url="$1"
  shift
done
printf 'curl %s\n' "$url" >> "$STUB_CALLS"
if [ -n "$out" ] && [ ! -e tmp/stub-server-up ]; then
  printf '000'
  exit 7
elif [ -n "$out" ]; then
  printf '%s\n' "${STUB_PAGE-<script data-window="__BOOTSTRAP_ME__">}" > "$out"
  printf '200'
else
  printf '{ "messages": [], "total": 0 }\n'
fi
STUB
# docker: `info` answers, so the service report of a failed run is written.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
[ "${1:-}" = info ] && exit 0
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
STUB
chmod +x "${STUBS}"/*

# A fresh scratch checkout: the two bin/ stand-ins and a built frontend.
new_root() {
  ROOT="${WORK}/root-$1"
  rm -rf "$ROOT"
  mkdir -p "${ROOT}/bin" "${ROOT}/public/web/dist"
  printf '%s\n' "$OTS_STUB" > "${ROOT}/bin/ots"
  printf '%s\n' "$VISUAL_STUB" > "${ROOT}/bin/visual"
  chmod +x "${ROOT}/bin/ots" "${ROOT}/bin/visual"
}

# run <env assignments...> -- <profile>: bin/ci e2e in a fresh scratch
# checkout. Sets OUT (stdout and stderr), RC, CALLED and ENV_FILE. The two
# variables the Ruby image sets are given, to show the command unsets them.
# LANG=C stands for a machine with no UTF-8 locale of its own.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  new_root "$1"
  ENV_FILE="${ROOT}/tmp/e2e-$1.env"
  : > "$CALLS"
  : > "${CALLS}.secrets"
  OUT="$(env -u GITLAB_CI -u DOCKER_HOST -u RUBYOPT -u RACK_ENV -u CI -u PLAYWRIGHT_BASE_URL -u MAILPIT_URL \
    PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_PIDS="$PIDS" \
    BIN_CI_E2E_ROOT="$ROOT" BIN_CI_E2E_POLL_SECONDS=0.02 LANG=C \
    GEM_HOME=/usr/local/bundle BUNDLE_APP_CONFIG=/usr/local/bundle \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" e2e "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

# The lines of CALLED for one stand-in, without the variables.
calls() {
  printf '%s\n' "$CALLED" | awk -v name="$1" '$1 == name { sub(/ \| .*$/, ""); sub(/ +$/, ""); print }'
}
# The stand-ins called, in order, one name per call. Without curl and
# docker: a readiness request can be logged before the server it waits for
# has logged its own start, and docker is the failure report.
order() { printf '%s\n' "$CALLED" | awk '$1 != "curl" && $1 != "docker" { print $1 }' | tr '\n' ' '; }
# How often the readiness URL was requested.
requests() { calls curl | grep -c ":7143/$"; }

# ── Reading the workflows ────────────────────────────────────────────────

# The script of one step of a workflow, by the step's name: the block under
# `run: |`, or the command after `run:`.
workflow_step() { # <workflow> <step name>
  awk -v name="$2" '
    $0 == "      - name: " name { on = 1; next }
    on && /^      - / { exit }
    on && !body && /^        run: \|$/ { body = 1; next }
    on && !body && /^        run: / { sub(/^        run: /, ""); print; exit }
    body && /^$/ { print ""; next }
    body && /^          / { print substr($0, 11); next }
    body { exit }
  ' "$1"
}

# A workflow's top-level `env:` block as NAME=value lines.
workflow_env() { # <workflow>
  awk '
    /^[^ #]/ { on = ($0 == "env:"); next }
    on && /^  [A-Z_0-9]+: / {
      name = $1; sub(/:$/, "", name)
      value = $0; sub(/^  [A-Z_0-9]+: /, "", value); gsub(/^'\''|'\''$/, "", value)
      print name "=" value
    }
  ' "$1"
}

# What a workflow's provisioning step writes to $GITHUB_ENV, run here with
# the workflow's own env block and the variables given.
provisioned_by() { # <workflow> <step name> [<NAME=value>...]
  local workflow="$1" name="$2" dir="${WORK}/github"
  local -a given=()
  shift 2
  rm -rf "$dir"
  mkdir -p "$dir"
  mapfile -t given < <(workflow_env "$workflow")
  (cd "$dir" && env -i PATH="$PATH" GITHUB_ENV="${dir}/github.env" "${given[@]}" "$@" \
    bash -e -o pipefail -c "$(workflow_step "$workflow" "$name")") > /dev/null 2>&1
  cat "${dir}/github.env" 2> /dev/null
}

# The names the generate-test-secrets action exports, as the action writes
# them into $GITHUB_ENV.
# shellcheck disable=SC2016 # the pattern matches the action's lines as written
ACTION_SECRETS="$(sed -nE 's/^ +echo "([A-Z_0-9]+)=\$\{[A-Z_0-9]+\}" >> \$GITHUB_ENV$/\1/p' "$SECRETS_ACTION")"

# The settings of an env file bin/ci e2e wrote, as NAME=value lines: read
# back by a shell, as the command reads them.
settings_of() { # <env file>
  (
    set -a
    # shellcheck source=/dev/null
    . "$1"
    set +a
    cut -d= -f1 "$1" | while read -r name; do printf '%s=%s\n' "$name" "${!name}"; done
  )
}

# Sorted, with each generated secret replaced by its shape, so two sets with
# different random values compare equal and a value of another shape does not.
comparable() { sed -E 's/^([A-Z_0-9]*SECRET[A-Z_0-9]*)=[0-9a-f]{64}$/\1=<64 hex characters>/' | LC_ALL=C sort; }

in_file() { # <file> <text>: yes when the file has the text
  if grep -qF -- "$2" "$1"; then echo yes; else echo no; fi
}

# ── Usage ────────────────────────────────────────────────────────────────

protects "usage errors exit 64 and start nothing"
new_root usage
for arguments in "" "full" "full-auth simple-auth" "--help"; do
  : > "$CALLS"
  # shellcheck disable=SC2086 # the words of one argument list
  OUT="$(env -u GITLAB_CI PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" BIN_CI_E2E_ROOT="$ROOT" \
    bash "$BIN_CI" e2e $arguments 2>&1)"
  assert_eq "bin/ci e2e ${arguments:-(no profile)} exits 64" 64 "$?"
  assert_eq "bin/ci e2e ${arguments:-(no profile)} calls nothing" "" "$(cat "$CALLS")"
done
assert_contains "the profiles are named" "full-auth, simple-auth, tenant-connect or visual" "$OUT"

# ── full-auth ────────────────────────────────────────────────────────────

protects "full-auth: the env file is what e2e-full-auth.yml provisions for its full row"
run -- full-auth
assert_eq "a green full-auth run exits 0" 0 "$RC"
expected="$({
  workflow_env "$AUTH_WORKFLOW"
  printf 'E2E_MODE=full\n'
  printf '%s\n' "$ACTION_SECRETS" | sed 's/$/=<64 hex characters>/'
  provisioned_by "$AUTH_WORKFLOW" "Provision lane env" E2E_MODE=full
} | comparable)"
assert_at_least "settings read from the workflow" 30 "$(printf '%s\n' "$expected" | grep -c '')" "settings"
assert_eq "the workflow's env block, its mode, the six secrets and its provisioning step" \
  "$expected" "$(settings_of "$ENV_FILE" | comparable)"
assert_eq "the row sends mail through the queue" yes "$(in_file "$ENV_FILE" 'JOBS_ENABLED=true')"

protects "full-auth: the steps of the workflow's full row, in its order"
assert_eq "worker check, server, worker, Playwright" "ots ots ots pnpm " "$(order)"
assert_eq "the three bin/ots commands" "\
ots worker --check --queues=email.message.send
ots server --port=7143
ots worker --queues=email.message.send --concurrency=2" "$(calls ots)"
for command in 'run: bin/ots worker --check --queues=email.message.send' \
  'bin/ots server --port="$APP_PORT" >"$SERVER_LOG" 2>&1 &' \
  'bin/ots worker --queues=email.message.send --concurrency=2'; do
  assert_eq "e2e-full-auth.yml runs: ${command}" yes "$(in_file "$AUTH_WORKFLOW" "$command")"
done
assert_eq "the readiness requests go to the workflow's APP_URL" "curl http://localhost:7143/" "$(calls curl | sort -u)"
assert_contains "the server is ready when the page has the bootstrap marker" \
  'with "__BOOTSTRAP_ME__" in the body' "$OUT"
assert_eq "the workflow looks for the same marker" yes \
  "$(in_file "$AUTH_WORKFLOW" "curl -fsS \"\$APP_URL/\" 2>/dev/null | grep -q '__BOOTSTRAP_ME__'")"
assert_contains "60 requests, as the workflow's loop" "up to 60 requests" "$OUT"
assert_eq "the workflow's loop makes 60" yes "$(in_file "$AUTH_WORKFLOW" 'for _ in $(seq 1 60); do')"
assert_eq "the pause between checks is the workflow's 2 seconds" \
  'POLL="${BIN_CI_E2E_POLL_SECONDS:-2}"' "$(grep -F 'POLL=' "$E2E")"

protects "full-auth: Playwright gets the workflow's specs, project and variables"
workflow_pnpm="$(
  rm -rf "${WORK}/github" && mkdir -p "${WORK}/github" && cd "${WORK}/github" &&
    env -i PATH="${STUBS}:${PATH}" STUB_CALLS="${WORK}/github/calls.log" STUB_REPORT=none E2E_MODE=full \
      bash -e -o pipefail -c "$(workflow_step "$AUTH_WORKFLOW" "Run the E2E specs")" > /dev/null 2>&1
  sed 's/ | .*$//' "${WORK}/github/calls.log"
)"
assert_matches "the workflow's step, run here, calls pnpm with four specs" \
  '^pnpm test:playwright( e2e/[a-z/.-]+\.spec\.ts){4} --project=chromium$' "$workflow_pnpm"
assert_eq "the same pnpm command" "$workflow_pnpm" "$(calls pnpm)"
assert_contains "CI is set, the base URL is the server's, and the Mailpit helper has its URL" \
  "| CI=true PLAYWRIGHT_BASE_URL=http://localhost:7143 MAILPIT_URL=http://127.0.0.1:12125" "$CALLED"
assert_eq "the workflow sets the same base URL" yes \
  "$(in_file "$AUTH_WORKFLOW" 'PLAYWRIGHT_BASE_URL: ${{ env.APP_URL }}')"
assert_contains "the flaky gate ran and passed" "no test passed only on a retry (e2e/test-results/results.json)" "$OUT"

protects "the Ruby image's Bundler variables do not reach the application"
assert_not_contains "no bin/ots call saw GEM_HOME or BUNDLE_APP_CONFIG" "/usr/local/bundle" "$CALLED"
assert_contains "the server runs in the production environment, with no RUBYOPT" \
  "ots server --port=7143 | GEM_HOME=unset BUNDLE_APP_CONFIG=unset RUBYOPT=unset RACK_ENV=production" "$CALLED"

protects "the secrets are in the env file and not in the log"
leaked=""
while IFS='=' read -r name value; do
  case "$name" in *SECRET* | *PASSWORD*) ;; *) continue ;; esac
  case "$OUT" in *"$value"*) leaked="${leaked} ${name}" ;; esac
done < <(settings_of "$ENV_FILE")
assert_eq "no secret value is in the output" "" "$leaked"
assert_contains "a secret is listed by name" "  ACCOUNT_ID_SECRET=(not shown)" "$OUT"
assert_contains "a setting that is not a secret is shown" "  AUTHENTICATION_MODE=full" "$OUT"
# shellcheck disable=SC2012 # the mode column of one known file
assert_eq "the env file is readable by its owner only" "-rw-------" \
  "$(ls -l "$ENV_FILE" | awk '{ print substr($1, 1, 10) }')"
assert_eq "the env file is outside tmp/ci/, which a job keeps as an artifact" \
  "${ROOT}/tmp/e2e-full-auth.env" "$ENV_FILE"

protects "the server and the worker are stopped when the command ends, and their logs are kept"
running=""
while read -r pid; do kill -0 "$pid" 2> /dev/null && running="${running} ${pid}"; done < "$PIDS"
assert_eq "no stand-in server or worker is left" "" "$running"
assert_eq "two were started" 2 "$(grep -c '' "$PIDS")"
assert_contains "the server log is under tmp/ci/" "Registering OIDC route" \
  "$(cat "${ROOT}/tmp/ci/e2e-full-auth-server.log")"
assert_contains "the worker log is under tmp/ci/" "Starting 2 workers" \
  "$(cat "${ROOT}/tmp/ci/e2e-full-auth-worker.log")"

protects "full-auth: a step that fails before Playwright ends the run there"
run STUB_WORKER_CHECK_STATUS=3 -- full-auth
assert_eq "an unreachable RabbitMQ (worker --check exits 3) is the command's status" 3 "$RC"
assert_eq "nothing runs after the worker check" "ots " "$(order)"
assert_contains "the failed step is named" "worker-check: FAILED (exit 3)" "$OUT"

run "STUB_PAGE=<html>loading</html>" -- full-auth
assert_eq "a server that never serves the bootstrapped page exits 1" 1 "$RC"
assert_eq "it was asked 60 times" 60 "$(requests)"
assert_eq "no worker and no Playwright" "" "$(calls pnpm)$(calls ots | grep -F 'worker --queues' || true)"
assert_contains "the server log is printed" "tmp/ci/e2e-full-auth-server.log (last 200 lines)" "$OUT"

run STUB_SERVER=exits -- full-auth
assert_eq "a server that exits during boot fails the run" 1 "$RC"
assert_eq "after a few requests, not sixty" true "$([ "$(requests)" -lt 10 ] && echo true || echo false)"
assert_contains "the wait says the server process is gone" "is gone" "$OUT"

run "STUB_WORKER_LOG=I, loading" -- full-auth
assert_eq "a worker that logs no start line exits 1" 1 "$RC"
assert_eq "Playwright does not start" "" "$(calls pnpm)"
assert_contains "the missing start line is reported" "the worker logged no start line in 45 checks" "$OUT"
assert_contains "the worker log is printed" "tmp/ci/e2e-full-auth-worker.log (last 200 lines)" "$OUT"
assert_eq "the workflow gates on the same two lines" yes \
  "$(in_file "$AUTH_WORKFLOW" "grep -Eq 'Starting [0-9]+ worker|Workers: ' \"\$WORKER_LOG\"")"
assert_eq "the gate's pattern" "WORKER_STARTED='Starting [0-9]+ worker|Workers: '" "$(grep -F 'WORKER_STARTED=' "$E2E")"
assert_eq "the workflow checks 45 times" yes "$(in_file "$AUTH_WORKFLOW" 'for _ in $(seq 1 45); do')"

run STUB_WORKER=exits "STUB_WORKER_LOG=boot error" -- full-auth
assert_eq "a worker that exits during boot fails the run" 1 "$RC"
assert_contains "and is reported as gone" "the worker process exited before it logged a start line" "$OUT"

run "STUB_WORKER_LOG=I, Workers: EmailWorker" -- full-auth
assert_eq "either of the two start lines is enough" 0 "$RC"

protects "full-auth: a missing frontend build fails before the server starts"
new_root nodist
rmdir "${ROOT}/public/web/dist"
: > "$CALLS"
OUT="$(env -u GITLAB_CI PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_PIDS="$PIDS" \
  BIN_CI_E2E_ROOT="$ROOT" BIN_CI_E2E_POLL_SECONDS=0.02 bash "$BIN_CI" e2e full-auth 2>&1)"
assert_eq "no public/web/dist exits 1" 1 "$?"
assert_contains "the missing directory is named" "public/web/dist is missing" "$OUT"
assert_eq "no bin/ots call was made" "" "$(grep -c '^ots ' "$CALLS" | grep -v '^0$' || true)"

protects "the flaky gate decides the run, after a green and after a red Playwright run"
run STUB_FLAKY=1 -- full-auth
assert_eq "a green run with a flaky test exits 1" 1 "$RC"
assert_contains "the gate is the step that failed" "flaky: FAILED (exit 1)" "$OUT"
assert_contains "the playwright step itself passed" "playwright: ok" "$OUT"
run STUB_REPORT=none -- full-auth
assert_eq "a green run with no JSON report exits 1" 1 "$RC"
assert_contains "the missing report is named" "no Playwright JSON report at e2e/test-results/results.json" "$OUT"
run STUB_PNPM_STATUS=1 -- full-auth
assert_eq "a red Playwright run exits with Playwright's status" 1 "$RC"
assert_contains "the gate still ran" "flaky: ok" "$OUT"
run STUB_PNPM_STATUS=130 STUB_FLAKY=2 -- full-auth
assert_eq "a red run with flaky tests keeps Playwright's status" 130 "$RC"
assert_contains "and the gate reports the flaky tests too" "2 test(s) passed only on a retry" "$OUT"

protects "full-auth: a failed run prints what the workflow prints, with both compose files"
assert_contains "the Mailpit mailbox is read" "curl http://127.0.0.1:12125/api/v1/messages?limit=50" "$CALLED"
assert_contains "and printed" '"messages": []' "$OUT"
assert_contains "the RabbitMQ queue depths are read" \
  "docker compose -f ${REPO_ROOT}/compose.test.yml -f ${REPO_ROOT}/compose.e2e.yml exec -T rabbitmq rabbitmqctl list_queues name messages consumers" "$CALLED"
assert_eq "the workflow reads the same queues" yes \
  "$(in_file "$AUTH_WORKFLOW" 'rabbitmqctl list_queues name messages consumers || true')"
assert_contains "the service logs are collected from both files" \
  "docker compose -f ${REPO_ROOT}/compose.test.yml -f ${REPO_ROOT}/compose.e2e.yml logs --no-color --timestamps" "$CALLED"
assert_eq "the service report is under the scratch checkout's tmp/ci/" true \
  "$([ -f "${ROOT}/tmp/ci/services.log" ] && echo true || echo false)"

# ── simple-auth ──────────────────────────────────────────────────────────

protects "simple-auth: the env file is what e2e-full-auth.yml provisions for its simple row"
run -- simple-auth
assert_eq "a green simple-auth run exits 0" 0 "$RC"
expected="$({
  workflow_env "$AUTH_WORKFLOW"
  printf 'E2E_MODE=simple\n'
  printf '%s\n' "$ACTION_SECRETS" | sed 's/$/=<64 hex characters>/'
  provisioned_by "$AUTH_WORKFLOW" "Provision lane env" E2E_MODE=simple
} | comparable)"
assert_eq "the workflow's env block, its mode, the six secrets and its provisioning step" \
  "$expected" "$(settings_of "$ENV_FILE" | comparable)"
assert_eq "autoverify is off: with it on the row sends no email" yes "$(in_file "$ENV_FILE" 'AUTH_AUTOVERIFY=false')"
assert_eq "no ACCOUNT_ID_SECRET in simple mode" no "$(in_file "$ENV_FILE" 'ACCOUNT_ID_SECRET')"

protects "simple-auth: no worker, and the row's one spec"
assert_eq "server, Playwright" "ots pnpm " "$(order)"
assert_eq "the server is the only bin/ots command" "ots server --port=7143" "$(calls ots)"
workflow_pnpm="$(
  rm -rf "${WORK}/github" && mkdir -p "${WORK}/github" && cd "${WORK}/github" &&
    env -i PATH="${STUBS}:${PATH}" STUB_CALLS="${WORK}/github/calls.log" STUB_REPORT=none E2E_MODE=simple \
      bash -e -o pipefail -c "$(workflow_step "$AUTH_WORKFLOW" "Run the E2E specs")" > /dev/null 2>&1
  sed 's/ | .*$//' "${WORK}/github/calls.log"
)"
assert_eq "the workflow's step, run here for the simple row" \
  "pnpm test:playwright e2e/auth/simple-mode-email-verification.spec.ts --project=chromium" "$workflow_pnpm"
assert_eq "the same pnpm command" "$workflow_pnpm" "$(calls pnpm)"
run STUB_PNPM_STATUS=1 -- simple-auth
assert_contains "a failed simple run reads the mailbox" "curl http://127.0.0.1:12125/api/v1/messages?limit=50" "$CALLED"
assert_not_contains "and asks no RabbitMQ, which the row does not start" "rabbitmqctl" "$CALLED"

# ── tenant-connect ───────────────────────────────────────────────────────

protects "tenant-connect: the env file is what e2e-tenant-connect.yml provisions"
run -- tenant-connect
assert_eq "a green tenant-connect run exits 0" 0 "$RC"
# SERVER_LOG is in the workflow's env block; here the log is under tmp/ci/
# and the name is not exported.
expected="$({
  workflow_env "$TENANT_WORKFLOW" | grep -v '^SERVER_LOG='
  printf '%s\n' "$ACTION_SECRETS" | sed 's/$/=<64 hex characters>/'
  provisioned_by "$TENANT_WORKFLOW" "Provision tenant Connect lane env"
} | comparable)"
assert_at_least "settings read from the workflow" 35 "$(printf '%s\n' "$expected" | grep -c '')" "settings"
assert_eq "the workflow's env block, the six secrets and its provisioning step" \
  "$expected" "$(settings_of "$ENV_FILE" | comparable)"
assert_eq "the test environment: the boot shim refuses any other" yes "$(in_file "$ENV_FILE" 'RACK_ENV=test')"

protects "tenant-connect: the armed server, the two log lines, the seed, then the tenant-connect project"
assert_eq "server (through bundle exec), seed (through bundle exec), Playwright" \
  "bundle ots bundle ruby pnpm " "$(order)"
# bundler/setup comes first: `bundle` reads RUBYOPT too, and loads the shim
# before it has put the locked gems on the load path.
assert_contains "the shim is loaded into the server through RUBYOPT, after bundler/setup" \
  "ots server --port=7143 | GEM_HOME=unset BUNDLE_APP_CONFIG=unset RUBYOPT=-rbundler/setup -r./e2e/system/tenant_connect_test_boot.rb RACK_ENV=test" "$CALLED"
assert_contains "bundle itself starts with bundler/setup ahead of the shim" \
  "RUBYOPT=-rbundler/setup -r./e2e/system/tenant_connect_test_boot.rb" "$(printf '%s\n' "$CALLED" | grep '^bundle exec bin/ots server')"
assert_eq "the workflow names the same shim" yes \
  "$(in_file "$TENANT_WORKFLOW" 'RUBYOPT: -r./e2e/system/tenant_connect_test_boot.rb')"
assert_eq "the workflow boots through bundle exec" yes \
  "$(in_file "$TENANT_WORKFLOW" 'bundle exec bin/ots server --port="$APP_PORT" >"$SERVER_LOG" 2>&1 &')"
assert_contains "the seed runs without the shim, in the server's environment and datastore" \
  "ruby e2e/system/tenant_connect_seed.rb | RUBYOPT=unset RACK_ENV=test REDIS_URL=redis://127.0.0.1:2163/0" "$CALLED"
assert_eq "the workflow's seed command" "bundle exec ruby e2e/system/tenant_connect_seed.rb" \
  "$(workflow_step "$TENANT_WORKFLOW" "Seed the tenant, accounts and memberships")"
assert_eq "the readiness requests go to the workflow's APP_URL" "curl http://127.0.0.1:7143/" "$(calls curl | sort -u)"
assert_eq "the workflow's Playwright command" "pnpm test:playwright --project=tenant-connect" \
  "$(workflow_step "$TENANT_WORKFLOW" "Run the tenant Connect journey")"
assert_eq "the same pnpm command" "pnpm test:playwright --project=tenant-connect" "$(calls pnpm)"
assert_contains "the base URL is the tenant's origin, which also keeps the config from starting a server" \
  "| CI=true PLAYWRIGHT_BASE_URL=http://tenant.example.com:7143 " "$CALLED"
assert_eq "the workflow sets the same base URL" yes \
  "$(in_file "$TENANT_WORKFLOW" 'PLAYWRIGHT_BASE_URL: ${{ env.E2E_TENANT_CONNECT_ORIGIN }}')"

protects "tenant-connect: a server that did not register the route or load the shim ends the run before the seed"
# The workflow's grep takes a basic regular expression and escapes the
# brackets; bin/ci e2e matches the same text as fixed strings.
assert_eq "the workflow looks for the route line" yes \
  "$(in_file "$TENANT_WORKFLOW" "grep -q \"Registering OIDC route 'oidc' for tenant SSO\" \"\$SERVER_LOG\"")"
assert_eq "bin/ci e2e looks for the same line" yes \
  "$(in_file "$E2E" "grep -qF \"Registering OIDC route 'oidc' for tenant SSO\" \"\$SERVER_LOG\"")"
assert_eq "the workflow looks for the shim's line" yes \
  "$(in_file "$TENANT_WORKFLOW" 'grep -q "\[tenant_connect_test_boot\] OmniAuth test mode armed" "$SERVER_LOG"')"
assert_eq "bin/ci e2e looks for the same line" yes \
  "$(in_file "$E2E" "grep -qF '[tenant_connect_test_boot] OmniAuth test mode armed' \"\$SERVER_LOG\"")"
run "STUB_SERVER_LOG=[tenant_connect_test_boot] OmniAuth test mode armed" -- tenant-connect
assert_eq "no OIDC route line exits 1" 1 "$RC"
assert_contains "the missing route is reported" "the placeholder OIDC route did not register" "$OUT"
assert_eq "neither the seed nor Playwright ran" "bundle ots " "$(order)"
run "STUB_SERVER_LOG=Registering OIDC route 'oidc' for tenant SSO" -- tenant-connect
assert_eq "no armed line exits 1" 1 "$RC"
assert_contains "the missing shim is reported" "the boot shim did not load into the server process" "$OUT"
assert_eq "Playwright did not run against an unarmed server" "" "$(calls pnpm)"
run STUB_SEED_STATUS=7 -- tenant-connect
assert_eq "a failed seed is the command's status" 7 "$RC"
assert_eq "Playwright did not run without the seed" "" "$(calls pnpm)"
assert_contains "a failed run prints the server's auth events" "e2e-tenant-connect-server.log (auth events)" "$OUT"
assert_eq "the workflow prints the same events" yes \
  "$(in_file "$TENANT_WORKFLOW" "grep -E 'omniauth_|tenant_connect_|reauth' \"\$SERVER_LOG\" | tail -n 100 || true")"
assert_eq "bin/ci e2e selects them with the same pattern" 1 \
  "$(grep -cF "grep -E 'omniauth_|tenant_connect_|reauth' \"\$SERVER_LOG\" | tail -n 100" "$E2E")"
run STUB_FLAKY=1 -- tenant-connect
assert_eq "tenant-connect: a flaky test fails the run" 1 "$RC"

# ── visual ───────────────────────────────────────────────────────────────

protects "visual: the env file is what visual.yml provisions, with Valkey on the compose port"
run -- visual
assert_eq "a green visual run exits 0" 0 "$RC"
provisioned="$(provisioned_by "$VISUAL_WORKFLOW" "Provision ephemeral visual-lane env")"
assert_contains "the workflow's Valkey is a service container on 6379" \
  "REDIS_URL=redis://127.0.0.1:6379/0" "$provisioned"
assert_eq "compose.test.yml publishes Valkey on 2163" 1 \
  "$(grep -cF "      - '127.0.0.1:2163:6379'" "${REPO_ROOT}/compose.test.yml")"
assert_eq "the workflow's three settings, with that one port changed" \
  "$(printf '%s\n' "$provisioned" | sed 's|127\.0\.0\.1:6379/0$|127.0.0.1:2163/0|' | comparable)" \
  "$(settings_of "$ENV_FILE" | comparable)"

protects "visual: the comparison, then the rendered set, with one SECRET for both"
assert_eq "bin/visual, then bin/visual --archive" "\
visual
visual --archive e2e/visual/.artifacts/render" "$(calls visual)"
assert_eq "the workflow's comparison command" "bin/visual" "$(workflow_step "$VISUAL_WORKFLOW" "Run visual regression suite")"
assert_eq "the workflow's archive command" "bin/visual --archive e2e/visual/.artifacts/render" \
  "$(workflow_step "$VISUAL_WORKFLOW" "Render archive set")"
assert_contains "bin/visual sees a loaded environment, the compose Valkey and no GEM_HOME" \
  "| OTS_ENV_LOADED=1 REDIS_URL=redis://127.0.0.1:2163/0 SECRET=64 chars GEM_HOME=unset" "$CALLED"
assert_eq "both passes got the same SECRET" 1 "$(sort -u "${CALLS}.secrets" | grep -c '')"
assert_eq "no Playwright on this machine and no flaky gate: the suite runs in bin/visual's container" \
  "" "$(calls pnpm)$(printf '%s' "$OUT" | grep -F 'flaky' || true)"

protects "visual: a failed comparison is the verdict, and no rendered set follows it"
run STUB_COMPARE_STATUS=1 -- visual
assert_eq "a failed comparison exits 1" 1 "$RC"
assert_eq "the archive pass does not run" "visual" "$(calls visual)"
assert_contains "the server log bin/visual wrote is printed" "tmp/visual-server.log (last 100 lines)" "$OUT"
assert_contains "with its content" "server log line" "$OUT"
run STUB_ARCHIVE_STATUS=2 -- visual
assert_eq "a failed archive pass fails the run with its status" 2 "$RC"
assert_contains "the failed step is named" "archive: FAILED (exit 2)" "$OUT"

# ── LANG ─────────────────────────────────────────────────────────────────

protects "LANG is a UTF-8 locale that exists on the machine"
# The Ruby image has C.UTF-8 and no en_US.UTF-8. A locale that does not exist
# leaves Ruby's default external encoding at US-ASCII.
run LANG=C.UTF-8 -- simple-auth
assert_eq "a UTF-8 LANG of the machine is kept" yes "$(in_file "$ENV_FILE" 'LANG=C.UTF-8')"
run LANG=POSIX -- simple-auth
assert_eq "another LANG is replaced by the workflow's" yes "$(in_file "$ENV_FILE" 'LANG=en_US.UTF-8')"

finish

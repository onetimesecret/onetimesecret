#!/usr/bin/env bash
#
# tools/oci/lite.sh — bin/oci lite [<lite image> [<lane>...]]: test the lite
# image (docker/variants/lite.dockerfile) as people run it, in every
# combination of the three settings that change what runs in the container:
#
#   accounts    off, simple, full    AUTH_ENABLED and AUTHENTICATION_MODE. Full
#                                    mode keeps its accounts in SQLite, at
#                                    /app/data/auth.db. No other mode has it.
#   jobs        nojobs, jobs         JOBS_ENABLED. With jobs on, the worker
#                                    takes them from RabbitMQ.
#   datastore   bundled, external    The Valkey in the image, or another one
#                                    named by REDIS_URL. Only an external
#                                    datastore gets the scheduler.
#
# A lane is one combination, <accounts>-<jobs>-<datastore>. The twelve lanes
# run one after the other, all of them even when one fails. Each lane:
#
#   1. waits for /health and creates, reads and burns a secret
#      (bin/testsuite-installer proof-of-life)
#   2. compares the processes that run with the table in docker/s6/README.md
#   3. checks the web app's auth mode, signs up when enabled, and checks the SQLite authdb,
#      which must exist in full mode only and have the new account in it
#   4. sends mail (a queue ping with accounts off and jobs on). With jobs
#      off, mail must arrive directly. With jobs on the message must wait in
#      RabbitMQ while the worker is stopped, and arrive when the worker is
#      back. The application sends mail itself when it cannot publish a job,
#      so a mail that arrives says nothing about the queue.
#   5. requires the processes of step 2 to be the same ones, 15 seconds old or
#      more: s6 starts a service that exits again, and a crash loop is
#      otherwise invisible from outside
#   6. stops the container and requires exit status 0
#
# tools/oci/tests/lite-startup.sh runs first: datastore selection from a
# mounted configuration, and debug logging.
#
# Without <lite image> the image is built from $OCI_IMAGE_REF (bin/oci pull):
# the bake target `lite` on top of the pipeline's own application image. It
# is removed on exit. With lanes, only those run.
#
# Every request is made inside the container, so no host port is needed. The
# logs of each lane are written to tmp/ci/container-lite/.
set -uo pipefail

# shellcheck source=tools/oci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LANES=()
for accounts in off simple full; do
  for jobs in nojobs jobs; do
    for datastore in bundled external; do
      LANES+=("${accounts}-${jobs}-${datastore}")
    done
  done
done

usage="usage: bin/oci lite [<lite image> [<lane>...]] (default: build it from \$OCI_IMAGE_REF; lanes: ${LANES[*]})"
image="${1-}"
if [ "$#" -gt 0 ]; then
  case "$image" in '' | -*) oci_usage_error "$usage" ;; esac
  shift
fi
[ -n "${image}${OCI_IMAGE_REF:-}" ] || oci_usage_error "$usage"
selected=" "
for lane in "$@"; do
  [[ "$lane" != *" "* && " ${LANES[*]} " = *" ${lane} "* ]] ||
    oci_usage_error "not a lane: ${lane}. ${usage}"
  case "$selected" in
    *" ${lane} "*) oci_usage_error "duplicate lane: ${lane}. ${usage}" ;;
  esac
  selected+="${lane} "
done
[ "$#" -eq 0 ] || LANES=("$@")

# Docker assigns container names. Keep only IDs returned by this run, even
# when setup stops halfway through or another checkout uses the same daemon.
NETWORK=
VALKEY=
RABBITMQ=
MAILPIT=
APP=
built_image=
BASE_URL=http://127.0.0.1:3000
QUEUE=email.message.send
DEAD_LETTERS=dlq.email.message
SERVICES=(valkey web scheduler worker)
MIN_UPTIME=15

oci_require_docker
cd "$OCI_REPO_ROOT" || exit 1
mkdir -p "${OCI_OUT_DIR}/container-lite" || exit 1
LOG_DIR="$(mktemp -d "${OCI_OUT_DIR}/container-lite/run-XXXXXXXXXXXX")" || exit 1
run_id="${LOG_DIR##*/}"
printf 'bin/oci lite: logs in %s\n' "$LOG_DIR"

finish() {
  local rc=$? id
  if [ -n "$RABBITMQ" ]; then
    docker logs "$RABBITMQ" > "${LOG_DIR}/rabbitmq.log" 2>&1 || true
  fi
  for id in "$APP" "$VALKEY" "$RABBITMQ" "$MAILPIT"; do
    [ -z "$id" ] || docker rm -f "$id" > /dev/null || true
  done
  [ -z "$NETWORK" ] || docker network rm "$NETWORK" > /dev/null || true
  [ -z "$built_image" ] || docker image rm "$built_image" > /dev/null || true
  exit "$rc"
}
trap finish EXIT

if [ -z "$image" ]; then
  image="oci-lite:${run_id}"
  docker image inspect "$OCI_IMAGE_REF" > /dev/null 2>&1 ||
    oci_die "the image ${OCI_IMAGE_REF} is not in the Docker image store: run bin/oci pull first"
  if [ "${GITLAB_CI:-}" = true ]; then
    # As in bin/oci stage: COPY keeps the modes of GitLab's umask 0000 checkout.
    chmod -R go-w .
  fi
  oci_section_start oci_lite_build "Build ${image} from ${OCI_IMAGE_REF}"
  docker buildx bake -f docker/bake.hcl \
    --set "lite.contexts.main=docker-image://${OCI_IMAGE_REF}" \
    --set "lite.tags=${image}" \
    --set "lite.args.VERSION=ci-test" \
    --set "*.platform=${OCI_PLATFORM:-linux/amd64}" \
    --load lite || oci_die "the build of the lite image failed"
  built_image="$image"
  oci_section_end oci_lite_build
fi
docker image inspect "$image" > /dev/null 2>&1 ||
  oci_die "the image ${image} is not in the Docker image store: pull it or build it first"

fail() {
  printf '  FAIL %s\n' "$*"
  return 1
}

ok() { printf '  ok   %s\n' "$*"; }

# Runs a command until it succeeds: one attempt a second.
wait_for() { # <attempts> <command>...
  local attempts="$1" attempt
  shift
  for attempt in $(seq 1 "$attempts"); do
    "$@" > /dev/null 2>&1 && return 0
    [ "$attempt" -eq "$attempts" ] || sleep 1
  done
  return 1
}

in_app() { docker exec -i "$APP" "$@"; }

healthy() { in_app curl -sf --max-time 5 "${BASE_URL}/health"; }

# Read the web process's effective settings. Both off and simple have no authdb.
check_auth_mode() {
  local actual
  actual="$(in_app ruby -rjson -ropen-uri -e '
    body = URI.open(ARGV.fetch(0), open_timeout: 5, read_timeout: 5, &:read)
    auth = JSON.parse(body).fetch("authentication")
    case auth.fetch("enabled")
    when false then puts "off"
    when true then puts auth.fetch("mode")
    end' "${BASE_URL}/bootstrap/me")" || fail "cannot read authentication from /bootstrap/me" || return
  [ "$actual" = "$accounts" ] || fail "authentication: expected ${accounts}, got ${actual:-unknown}" || return
  ok "authentication is ${actual}"
}

# "<pid> <seconds up> <command line>" of a service's process.
process_of() { # <service>
  # The container's shell expands this script.
  # shellcheck disable=SC2016
  in_app bash -c '
    read -r pid up < <(/command/s6-svstat -o pid,updownfor "/run/service/$1") && [ "$pid" -gt 1 ] || exit 1
    printf "%s %s " "$pid" "$up"
    tr "\0" " " < "/proc/$pid/cmdline"' bash "$1"
}

# The services that run something in this lane, and what each one runs. The
# others must be idle.
expected_command() { # <service>
  case "$1" in
    web) echo puma ;;
    valkey) [ "$datastore" = bundled ] && echo valkey-server ;;
    scheduler) [ "$datastore" = external ] && echo 'bin/ots scheduler' ;;
    worker) [ "$jobs" = jobs ] && echo 'bin/ots worker' ;;
  esac
  return 0
}

runs_expected() { # <service>
  local expected process
  expected="$(expected_command "$1")"
  process="$(process_of "$1")" || return 1
  case "$process" in *"${expected:-s6-pause}"*) printf '%s\n' "$process" ;; *) return 1 ;; esac
}

messages_in() { # <queue>: "<messages> <consumers>"
  docker exec "$RABBITMQ" rabbitmqctl -q --no-table-headers list_queues name messages consumers |
    awk -v queue="$1" '$1 == queue { print $2, $3 }'
}

# The same process as before, up for MIN_UPTIME seconds or more.
steady() { # <service> <pid>
  local pid up
  read -r pid up _ < <(process_of "$1")
  [ "$pid" = "$2" ] && [ "$up" -ge "$MIN_UPTIME" ]
}

queue_is() { [ "$(messages_in "$1")" = "$2" ]; }

# How many messages the mailbox has for an address.
mails_to() { # <address>
  in_app curl -sf --max-time 5 "http://mailpit:8025/api/v1/search?query=to:$1" |
    sed -nE 's/.*"messages_count":([0-9]+).*/\1/p'
}

mailbox_has() { [ "$(mails_to "$1")" = "$2" ]; }

# POST to the authentication API with a session's CSRF token. The body is read
# from stdin and the status is printed.
auth_post() { # <path>
  # The container's shell expands this script.
  # shellcheck disable=SC2016
  in_app bash -c '
    token="$(curl -sf -c /tmp/oci-jar "$1/bootstrap/me" | sed -nE "s/.*\"shrimp\":\"([^\"]+)\".*/\1/p")"
    curl -s -o /tmp/oci-answer -w "%{http_code}" -b /tmp/oci-jar -H "Content-Type: application/json" \
      -H "Accept: application/json" -H "X-CSRF-Token: $token" --data-binary @- "$1$2"' bash "$BASE_URL" "$1"
}

sign_up() { # <address>
  local status
  status="$(printf '{"login":"%s","password":"%s","password-confirm":"%s","agree":true}' \
    "$1" "$ACCOUNT_PASSWORD" "$ACCOUNT_PASSWORD" | auth_post /auth/create-account)"
  [ "$status" = 200 ] || fail "sign-up answers HTTP ${status}"
}

ask_for_reset() { # <address>
  local status
  status="$(printf '{"login":"%s"}' "$1" | auth_post /auth/reset-password-request)"
  [ "$status" = 200 ] || fail "the password reset request answers HTTP ${status}"
}

check_authdb() { # <address>
  if [ "$accounts" != full ]; then
    in_app bash -c '[ ! -e /app/data/auth.db ]' || fail "there is a SQLite authdb outside full mode" || return
    ok "no SQLite authdb"
    return
  fi
  in_app ruby -rsqlite3 -e '
    db = SQLite3::Database.new("/app/data/auth.db", readonly: true)
    exit db.get_first_value("SELECT count(*) FROM accounts WHERE email = ?", [ARGV[0]]) == 1' "$1" ||
    fail "the account is not in the SQLite authdb" || return
  ok "the account is in the SQLite authdb"
}

# The one mail of this lane: the verification mail of a sign-up in full mode, a
# password reset in simple mode. AUTH_AUTOVERIFY verifies a simple mode
# account at sign-up, so that sign-up sends no mail.
send_mail() { # <address>
  if [ "$accounts" = full ]; then sign_up "$1"; else ask_for_reset "$1"; fi
}

# An empty queue alone cannot distinguish a consumed ping from one that
# was never published. Observe the message before allowing consumption.
enqueue_message() { # <address> <original worker pid>
  wait_for 60 queue_is "$QUEUE" '0 1' ||
    fail "no worker reads ${QUEUE} (messages, consumers: $(messages_in "$QUEUE"))" || return
  [ "$(process_of worker | cut -d' ' -f1)" = "$2" ] || fail "worker was started again before the queue test" || return
  in_app /command/s6-svc -wD -T 20000 -d /run/service/worker || fail "the worker does not stop" || return
  wait_for 20 queue_is "$QUEUE" '0 0' || fail "${QUEUE} still has a consumer" || return
  if [ "$accounts" = off ]; then
    in_app /command/with-contenv bin/ots queue ping --queue email > "${lane_dir}/ping.log" 2>&1 ||
      fail "bin/ots queue ping fails (ping.log)" || return
    grep -Fxq 'Published: 1/1' "${lane_dir}/ping.log" || fail "ping publication failed (ping.log)" || return
    wait_for 10 queue_is "$QUEUE" '1 0' || fail "the ping is not in ${QUEUE}" || return
  else
    send_mail "$1" || return
    wait_for 10 queue_is "$QUEUE" '1 0' ||
      fail "the mail is not in ${QUEUE} (messages, consumers: $(messages_in "$QUEUE"))" || return
    mailbox_has "$1" 0 || fail "the mail was sent without the worker" || return
  fi
}

check_delivery() { # <address>
  if [ "$accounts" != off ]; then
    wait_for 60 mailbox_has "$1" 1 || fail "the worker did not send the mail" || return
  fi
  wait_for 60 queue_is "$QUEUE" '0 1' || fail "the worker did not drain ${QUEUE}" || return
  queue_is "$DEAD_LETTERS" '0 0' || fail "${DEAD_LETTERS} is not empty" || return
  ok "the message waits in RabbitMQ and the worker consumes it"
}

check_direct_mail() { # <address>
  [ "$accounts" != off ] || return 0
  send_mail "$1" || return
  wait_for 20 mailbox_has "$1" 1 || fail "the mail did not arrive" || return
  ok "the application sends its mail"
}

run_lane() {
  local -a env
  local service address="${lane}@example.com" first=() i state worker_index

  env=(-e HOST=localhost:3000 -e SSL=false -e SESSION_COOKIE_SECURE=false
    -e EMAILER_MODE=smtp -e SMTP_HOST=mailpit -e SMTP_PORT=1025 -e SMTP_TLS=false
    -e FROM_EMAIL=lite@example.com)
  if [ "$datastore" = external ]; then
    # Each lane has its own SECRET, and the application refuses a datastore
    # that was written with another one.
    docker exec "$VALKEY" valkey-cli flushall > /dev/null || fail "cannot empty the datastore" || return
    oci_export_secrets SECRET
    env+=(-e REDIS_URL=redis://redis:6379/0 -e SECRET)
  fi
  case "$accounts" in
    # Off is the lite image's own default with the bundled datastore.
    off) [ "$datastore" = bundled ] || env+=(-e AUTH_ENABLED=false) ;;
    simple) env+=(-e AUTH_ENABLED=true -e AUTHENTICATION_MODE=simple -e AUTH_AUTOVERIFY=true) ;;
    full)
      oci_export_secrets AUTH_SECRET ACCOUNT_ID_SECRET
      env+=(-e AUTH_ENABLED=true -e AUTHENTICATION_MODE=full
        -e AUTH_DATABASE_URL=sqlite://data/auth.db -e AUTH_SECRET -e ACCOUNT_ID_SECRET)
      ;;
  esac
  [ "$jobs" = nojobs ] || env+=(-e JOBS_ENABLED=true -e RABBITMQ_URL)

  APP="$(docker run -d --network "$NETWORK" "${env[@]}" "$image")" ||
    fail "cannot start the container" || return
  wait_for 90 healthy || fail "/health does not answer within 90 seconds" || return
  check_auth_mode || return
  bash "${OCI_TOOL_DIR}/../../bin/testsuite-installer" proof-of-life --print-script |
    in_app bash -s -- "$BASE_URL" > "${lane_dir}/proof-of-life.log" 2>&1 ||
    fail "$(tail -n 1 "${lane_dir}/proof-of-life.log")" || return
  ok "a secret is created, read once and gone"

  for i in "${!SERVICES[@]}"; do
    service="${SERVICES[$i]}"
    [ "$service" != worker ] || worker_index="$i"
    wait_for 30 runs_expected "$service" ||
      fail "${service} should run $(expected_command "$service" | grep . || echo nothing), but it is: $(process_of "$service")" || return
    first[i]="$(runs_expected "$service" | cut -d' ' -f1)" || fail "lost ${service} during startup" || return
  done
  ok "the services that run are the ones for this lane"

  [ "$accounts" != simple ] || sign_up "$address" || return
  if [ "$jobs" = jobs ]; then
    enqueue_message "$address" "${first[worker_index]}" || return
    # Record the deliberate replacement as soon as s6 reports it up, before
    # waiting for delivery. Every other service keeps its original PID.
    in_app /command/s6-svc -wu -T 20000 -u /run/service/worker || fail "the worker does not start again" || return
    first[worker_index]="$(process_of worker | cut -d' ' -f1)" || fail "cannot read the new worker PID" || return
    check_delivery "$address" || return
  else
    check_direct_mail "$address" || return
  fi
  check_authdb "$address" || return

  for i in "${!SERVICES[@]}"; do
    service="${SERVICES[$i]}"
    wait_for "$((MIN_UPTIME + 5))" steady "$service" "${first[$i]}" ||
      fail "${service} was started again (first process: ${first[$i]:-unknown}, now: $(process_of "$service"))" || return
  done
  ok "no service was started again by itself"

  docker stop --time 40 "$APP" > /dev/null || fail "docker stop fails" || return
  state="$(docker inspect --format '{{.State.ExitCode}}' "$APP")"
  [ "$state" = 0 ] || fail "the container exits with status ${state}" || return
  ok "the container stops with status 0"
}

oci_section_start oci_lite_startup "Datastore selection and debug logging (tools/oci/tests/lite-startup.sh)"
bash "${OCI_TOOL_DIR}/tests/lite-startup.sh" "$image" || oci_die "lite-startup.sh failed"
oci_section_end oci_lite_startup

oci_section_start oci_lite_services "Start Valkey, RabbitMQ and Mailpit"
NETWORK="$(docker network create "oci-lite-${run_id}")" || oci_die "could not create the lite network"
VALKEY="$(docker run -d --network "$NETWORK" --network-alias redis "$OCI_VALKEY_IMAGE")" ||
  oci_die "could not start Valkey (${OCI_VALKEY_IMAGE})"
oci_wait_for_valkey "$VALKEY"
oci_export_secrets RABBITMQ_DEFAULT_PASS ACCOUNT_PASSWORD
ACCOUNT_PASSWORD="Aa1!${ACCOUNT_PASSWORD}"
export RABBITMQ_DEFAULT_USER=lite
export RABBITMQ_URL="amqp://lite:${RABBITMQ_DEFAULT_PASS}@rabbitmq:5672"
RABBITMQ="$(docker run -d --network "$NETWORK" --network-alias rabbitmq \
  -e RABBITMQ_DEFAULT_USER -e RABBITMQ_DEFAULT_PASS "$OCI_RABBITMQ_IMAGE")" ||
  oci_die "could not start RabbitMQ (${OCI_RABBITMQ_IMAGE})"
MAILPIT="$(docker run -d --network "$NETWORK" --network-alias mailpit "$OCI_MAILPIT_IMAGE")" ||
  oci_die "could not start Mailpit (${OCI_MAILPIT_IMAGE})"
# Not with rabbitmq-diagnostics: run as root before the server has made its
# Erlang cookie, it makes one that the server then cannot read.
# shellcheck disable=SC2016
wait_for 60 docker exec "$RABBITMQ" bash -c 'exec 3<> /dev/tcp/127.0.0.1/5672' ||
  oci_die "RabbitMQ did not start"
oci_section_end oci_lite_services

failed=()
for lane in "${LANES[@]}"; do
  IFS=- read -r accounts jobs datastore <<< "$lane"
  lane_dir="${LOG_DIR}/${lane}"
  mkdir -p "$lane_dir"
  started=$SECONDS
  printf '\n%s\n' "$lane"
  result=passed
  if ! run_lane; then
    result=FAILED
    failed+=("$lane")
  fi
  if [ -n "$APP" ]; then
    docker logs "$APP" > "${lane_dir}/app.log" 2>&1 || true
  fi
  if [ "$result" = FAILED ] && [ -n "$APP" ]; then
    printf '  Container state: %s\n' "$(docker inspect --format '{{json .State}}' "$APP" 2>&1 || true)"
    oci_section_start "oci_lite_log_${lane//-/_}" "Container log of ${lane} (last 60 lines; all of it in ${lane_dir}/app.log)"
    tail -n 60 "${lane_dir}/app.log"
    oci_section_end "oci_lite_log_${lane//-/_}"
  fi
  if [ -n "$APP" ]; then
    docker rm -f "$APP" > /dev/null || oci_die "could not remove the ${lane} container"
    APP=
  fi
  printf '  %s in %ss\n' "$result" "$((SECONDS - started))"
done

printf '\n'
[ "${#failed[@]}" -eq 0 ] || oci_die "${#failed[@]} of ${#LANES[@]} lane(s) failed: ${failed[*]}"
printf 'bin/oci lite: %s lane(s) passed\n' "${#LANES[@]}"

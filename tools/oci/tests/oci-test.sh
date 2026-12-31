#!/usr/bin/env bash
#
# tools/oci/tests/oci-test.sh
#
# bin/oci against stand-ins: `docker`, `curl`, `openssl`, `pnpm` and `sleep`
# stubs on PATH, and a scratch directory in place of the checkout
# (BIN_OCI_ROOT). No daemon, no registry, no network.
#
# WHAT THIS PROTECTS
#
# One job builds the application image for a pipeline and the jobs that test
# it pull what that job pushed. Three things make that safe, and nothing else
# fails when one of them goes:
#
#   * the tag is the pipeline's own and consumers pull the digest, so a job
#     cannot test the image of another pipeline that ran at the same time;
#   * a failed build leaves no reference behind, and a consumer stops on an
#     empty or tag-shaped reference instead of pulling something else;
#   * the registry password and the secrets generated for the containers are
#     in no argument list and no line of output.
#
# `smoke` and `e2e` carry the verdicts of two GitHub jobs: ci.yml's
# check-oci-image (the image boots and serves `/`) and e2e.yml's
# container-e2e-tests (the Playwright suite of a lane passes, with no test
# that passed only on a retry). A wait that accepts a redirect, a gate that
# is skipped when Playwright fails, or a lane that boots without its
# settings each turn a red run green.
#
# Every bin/oci call here runs with GITLAB_CI and the CI_REGISTRY variables
# unset unless the case sets them: this suite itself runs in a GitLab job
# (shell-tests), where the real ones are in the environment.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_OCI="${REPO_ROOT}/bin/oci"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
ROOT="${WORK}/root"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

command -v jq > /dev/null 2>&1 || {
  printf 'FAIL: jq not found (the flaky gate reads Playwright'\''s report with it)\n' >&2
  exit 1
}

# docker: every call is recorded. `run` also records, for each variable
# passed by name alone, whether the caller's environment has a value for it.
# A real build is recorded with the mode of a probe directory and file, to
# show what the build context looked like when the build started.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
# One bundled lane. Keep broker state across calls, including a ping that
# reports success to the shell without putting anything on the queue.
if [ -n "${STUB_LITE:-}" ]; then
  cd "$BIN_OCI_ROOT" || exit 1
  case "$*" in
    "run --rm "*)
      case "$*" in
        *"ONETIME_DEBUG=true"*"/scripts/init"*) echo "Cannot resolve redis.uri"; exit 1 ;;
        *" -ec "*) echo "Set SECRET or site.secret"; exit 1 ;;
        *"/app/bin/entrypoint.sh"*) echo "REDIS_URL=<set> VALKEY_URL=<set>" ;;
        *) cat > /dev/null ;;
      esac ;;
    "network create "*) echo network-id ;;
    "run -d "*)
      case "$*" in
        *"--network-alias redis "*) echo valkey-id ;;
        *"--network-alias rabbitmq "*) [ "$STUB_LITE" != partial ] || exit 1; echo rabbit-id ;;
        *"--network-alias mailpit "*) echo mailpit-id ;;
        *) echo app-id ;;
      esac ;;
    "exec "*"/bootstrap/me") echo "${STUB_AUTH:-off}" ;;
    "exec "*"s6-svstat "*)
      case "${!#}" in
        web) echo '10 30 puma' ;;
        valkey) echo '11 30 valkey-server' ;;
        scheduler) echo '12 30 s6-pause' ;;
        worker)
          pid=13
          [ ! -f restarted ] || pid=14
          [ ! -f crashed ] || pid=15
          if [ "$STUB_LITE" = idle-restart ]; then echo "$pid 30 s6-pause"; else echo "$pid 30 bin/ots worker"; fi
          ;;
      esac ;;
    "exec "*"rabbitmqctl "*)
      [ "$STUB_LITE" != early-restart ] || touch crashed
      echo 'dlq.email.message 0 0'
      if [ -f stopped ]; then
        if [ -f queued ]; then echo 'email.message.send 1 0'; else echo 'email.message.send 0 0'; fi
      else
        echo 'email.message.send 0 1'
      fi ;;
    "exec "*"s6-svc "*" -d "*) touch stopped ;;
    "exec "*"s6-svc "*" -u "*) rm -f stopped queued; touch restarted ;;
    "exec "*"queue ping "*)
      if [ "$STUB_LITE" = unpublished ]; then echo 'Published: 0/1'; else echo 'Published: 1/1'; fi
      if [ "$STUB_LITE" != unpublished ] && [ "$STUB_LITE" != lost ]; then touch queued; fi ;;
    "exec "*"/app/data/auth.db"*) case "$STUB_LITE" in restart|idle-restart) touch crashed ;; esac ;;
    "exec "*"bash -s "*) cat > /dev/null ;;
    "inspect "*) echo 0 ;;
  esac
  exit 0
fi
mode() { ls -ld "$1" 2> /dev/null | awk '{ print substr($1, 1, 10) }'; }
case "${1:-} ${2:-}" in
  "info "*)
    [ "${STUB_DOCKER_INFO:-ok}" = ok ]
    exit
    ;;
  "buildx version") exit 0 ;;
  "buildx bake")
    case " $* " in *" --print "*) exit 0 ;; esac
    printf 'context %s %s\n' "$(mode context-probe)" "$(mode context-probe/file)" >> "$STUB_CALLS"
    exit "${STUB_BAKE_STATUS:-0}"
    ;;
  "buildx imagetools")
    printf '%s' "${STUB_DIGEST-}"
    exit "${STUB_IMAGETOOLS_STATUS:-0}"
    ;;
  "login "*)
    printf 'login-stdin-bytes %s\n' "$(wc -c | tr -d ' ')" >> "$STUB_CALLS"
    exit "${STUB_LOGIN_STATUS:-0}"
    ;;
  "pull "*) exit "${STUB_PULL_STATUS:-0}" ;;
  "image inspect") exit "${STUB_IMAGE_STATUS:-0}" ;;
  "port oci-e2e-mailpit") echo '127.0.0.1:32812' ;;
  "run "*)
    case " $* " in *" --network-alias redis "*) exit 0 ;; esac
    while [ "$#" -gt 1 ]; do
      if [ "$1" = -e ] && [ "${2#*=}" = "$2" ]; then
        printf 'run-env %s %s\n' "$2" "$([ -n "${!2:-}" ] && echo set || echo unset)" >> "$STUB_CALLS"
      fi
      shift
    done
    exit "${STUB_RUN_STATUS:-0}"
    ;;
  "exec "*)
    case "$*" in
      *"redis-cli ping") exit "${STUB_PING_STATUS:-0}" ;;
      *"test -f /app/data/auth.db") exit "${STUB_AUTHDB_STATUS:-0}" ;;
    esac
    exit 0
    ;;
  "logs "*) printf 'log line of %s\n' "$2" ;;
  "inspect "*) printf '{"Status":"exited","ExitCode":1}\n' ;;
esac
exit 0
STUB

# curl: STUB_HTTP is the status of each successive call, the last one
# repeated. With -w it prints the status; with -f it succeeds on 2xx; any
# other call prints STUB_BODY.
cat > "${STUBS}/curl" << 'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$STUB_CALLS"
n=$(($(cat "${STUB_WORK}/curl.count" 2> /dev/null || echo 0) + 1))
echo "$n" > "${STUB_WORK}/curl.count"
read -ra statuses <<< "${STUB_HTTP:-200}"
[ "$n" -le "${#statuses[@]}" ] || n="${#statuses[@]}"
status="${statuses[$((n - 1))]}"
case " $* " in
  *" -w "*)
    printf '%s' "$status"
    [ "$status" != 000 ] || exit 7
    ;;
  *" -f "*) [[ "$status" =~ ^2 ]] || exit 22 ;;
  *) printf '%s\n' "${STUB_BODY-<script>window.__BOOTSTRAP_ME__ = {}</script>}" ;;
esac
STUB

# openssl: values the suite can look for in the output. Every call gives a
# new one, unless STUB_OPENSSL_FIXED asks for the same one each time.
cat > "${STUBS}/openssl" << 'STUB'
#!/usr/bin/env bash
n=$(($(cat "${STUB_WORK}/openssl.count" 2> /dev/null || echo 0) + 1))
[ -z "${STUB_OPENSSL_FIXED:-}" ] || n=1
echo "$n" > "${STUB_WORK}/openssl.count"
case "$*" in
  "rand -hex 32") printf 'feed%060d\n' "$n" ;;
  "rand -hex 8") printf 'beef%012d\n' "$n" ;;
  "rand -base64 24") printf 'PaSsWoRd%024d\n' "$n" ;;
  *) exit 1 ;;
esac
STUB

# pnpm: the Playwright run writes STUB_REPORT, when given, where the config's
# JSON reporter does, relative to the directory it was started in.
cat > "${STUBS}/pnpm" << 'STUB'
#!/usr/bin/env bash
printf 'pnpm %s\n' "$*" >> "$STUB_CALLS"
case "${1:-}" in
  test:playwright)
    printf 'playwright-env base=%s ci=%s email=%s password=%s cwd=%s\n' "${PLAYWRIGHT_BASE_URL:-}" \
      "${CI:-}" "${TEST_USER_EMAIL:-}" "${TEST_USER_PASSWORD:+set}" "$PWD" >> "$STUB_CALLS"
    printf 'playwright-mailpit %s\n' "${MAILPIT_URL:-}" >> "$STUB_CALLS"
    printf 'playwright-secrets %s%s%s\n' "${SECRET:+SECRET }" "${ACCOUNT_ID_SECRET:+ACCOUNT_ID_SECRET }" \
      "${AUTH_SECRET:+AUTH_SECRET }" >> "$STUB_CALLS"
    if [ -n "${STUB_REPORT:-}" ]; then
      mkdir -p e2e/test-results
      printf '%s\n' "$STUB_REPORT" > e2e/test-results/results.json
    fi
    exit "${STUB_PLAYWRIGHT_STATUS:-0}"
    ;;
  exec) exit "${STUB_MERGE_STATUS:-0}" ;;
esac
STUB

cat > "${STUBS}/sleep" << 'STUB'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >> "$STUB_CALLS"
STUB
chmod +x "${STUBS}"/*

# run <env assignments...> -- <bin/oci arguments...>: bin/oci with the stubs
# first on PATH, a new scratch checkout, and none of a GitLab job's
# variables. SEED names a function that fills the scratch checkout first.
# Sets OUT (stdout and stderr), RC and CALLED (what the stubs recorded).
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  rm -rf "$ROOT" "${WORK}/curl.count" "${WORK}/openssl.count"
  mkdir -p "$ROOT"
  [ -z "${SEED:-}" ] || "$SEED"
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u DOCKER_HOST -u OCI_IMAGE_REF -u PLAYWRIGHT_JUNIT_OUTPUT_FILE \
    -u CI_REGISTRY -u CI_REGISTRY_IMAGE -u CI_REGISTRY_USER -u CI_REGISTRY_PASSWORD -u CI_PIPELINE_ID \
    PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_WORK="$WORK" BIN_OCI_ROOT="$ROOT" \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_OCI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

calls_of() { printf '%s\n' "$CALLED" | grep -c -- "^$1" || true; }
# The line number of the first recorded call that starts with a prefix.
first_call() { printf '%s\n' "$CALLED" | grep -n -- "^$1" | head -n 1 | cut -d: -f1; }

REGISTRY=registry.example
PROJECT_IMAGE="${REGISTRY}/group/project"
PASSWORD=job-token-that-must-not-be-printed
DIGEST="sha256:$(printf '%064d' 7)"
REF="${PROJECT_IMAGE}/staging@${DIGEST}"
JOB=(CI_REGISTRY="$REGISTRY" CI_REGISTRY_IMAGE="$PROJECT_IMAGE" CI_REGISTRY_USER=gitlab-ci-token
  CI_REGISTRY_PASSWORD="$PASSWORD" CI_PIPELINE_ID=4242)
VALKEY_IMAGE="$(sed -n "s/^OCI_VALKEY_IMAGE='\\(.*\\)'\$/\\1/p" "${REPO_ROOT}/tools/oci/lib.sh")"
DOTENV="${ROOT}/tmp/ci/oci-image.env"
dotenv() { cat "$DOTENV" 2> /dev/null || printf '<no file>'; }

protects "bin/oci dispatch: help, and usage errors exit 64"
run -- --help
assert_eq "--help exits 0" 0 "$RC"
for command in stage pull 'smoke [<image>]' 'e2e <lane> [<image>]' 'lite [<lite image> [<lane>...]]'; do
  assert_contains "--help lists ${command}" "bin/oci ${command}" "$OUT"
done
run --
assert_eq "no command exits 64" 64 "$RC"
run -- publish
assert_eq "an unknown command exits 64" 64 "$RC"
assert_contains "an unknown command is named" "unknown command: publish" "$OUT"
run -- stage now
assert_eq "stage with an argument exits 64" 64 "$RC"
run OCI_IMAGE_REF="$REF" -- pull "$REF"
assert_eq "pull with an argument exits 64" 64 "$RC"
run -- smoke
assert_eq "smoke with no image and no OCI_IMAGE_REF exits 64" 64 "$RC"
run -- smoke one two
assert_eq "smoke with two arguments exits 64" 64 "$RC"
run OCI_IMAGE_REF="$REF" -- e2e
assert_eq "e2e without a lane exits 64" 64 "$RC"
run OCI_IMAGE_REF="$REF" -- e2e billing
assert_eq "e2e with an unknown lane exits 64" 64 "$RC"
assert_contains "the unknown lane is named" "not a lane: billing" "$OUT"
run -- e2e simple
assert_eq "e2e with no image and no OCI_IMAGE_REF exits 64" 64 "$RC"
assert_eq "a usage error reaches no docker, curl or pnpm" "" "$CALLED"
run -- lite
assert_eq "lite with no image and no OCI_IMAGE_REF exits 64" 64 "$RC"
run -- lite lite-test full-jobs-sqlite
assert_eq "lite with an unknown lane exits 64" 64 "$RC"
assert_contains "the unknown lane is named" "not a lane: full-jobs-sqlite" "$OUT"
assert_eq "a usage error of lite reaches no docker" "" "$CALLED"
for accounts in off simple full; do
  for jobs in nojobs jobs; do
    for datastore in bundled external; do
      assert_contains "lite has the lane ${accounts}-${jobs}-${datastore}" " ${accounts}-${jobs}-${datastore}" "${OUT/)/ }"
    done
  done
done

protects "stage: one image per pipeline, under the pipeline's own tag, built as the GitHub test jobs build it"
run "${JOB[@]}" STUB_DIGEST="$DIGEST" -- stage
assert_eq "stage exits 0" 0 "$RC"
assert_contains "the build is the bake target main for linux/amd64, with the development version arguments, pushed under the pipeline's tag" \
  "docker buildx bake -f docker/bake.hcl --set main.tags=${PROJECT_IMAGE}/staging:pipeline-4242 --set main.args.VERSION=ci-test --set main.args.ALLOW_DEV_VERSION=true --set *.platform=linux/amd64 --push main" "$CALLED"
assert_eq "exactly one build is pushed" 1 "$(calls_of 'docker buildx bake .* --push main$')"
assert_contains "the digest is the one the registry reports for the pipeline's tag" \
  "docker buildx imagetools inspect ${PROJECT_IMAGE}/staging:pipeline-4242 --format {{.Manifest.Digest}}" "$CALLED"
assert_eq "the dotenv report is one line: the name and the digest, no tag" "OCI_IMAGE_REF=${REF}" "$(dotenv)"

run "${JOB[@]}" STUB_DIGEST="$DIGEST" OCI_PLATFORM=linux/arm64 -- stage
assert_contains "OCI_PLATFORM names another platform, for a run on a machine of another architecture" \
  "--set *.platform=linux/arm64 --push main" "$CALLED"
run "${JOB[@]}" STUB_DIGEST="$DIGEST" OCI_PLATFORM=linux/amd64,linux/arm64 -- stage
assert_eq "OCI_PLATFORM with more than one platform exits 1" 1 "$RC"
assert_eq "OCI_PLATFORM with more than one platform builds nothing" 0 "$(calls_of 'docker buildx bake')"

protects "stage: the registry password reaches docker on stdin and nowhere else"
run "${JOB[@]}" STUB_DIGEST="$DIGEST" -- stage
assert_contains "the login names the registry and the user, and reads the password from stdin" \
  "docker login --username gitlab-ci-token --password-stdin ${REGISTRY}" "$CALLED"
assert_contains "the whole password is on stdin" "login-stdin-bytes ${#PASSWORD}" "$CALLED"
assert_not_contains "the password is in no argument list" "$PASSWORD" "$CALLED"
assert_not_contains "the password is in no line of output" "$PASSWORD" "$OUT"
login_at="$(first_call 'docker login')"
push_at="$(first_call 'docker buildx bake .* --push')"
ordered=false
[ -n "$login_at" ] && [ -n "$push_at" ] && [ "$login_at" -lt "$push_at" ] && ordered=true
assert_eq "the login comes before the push" true "$ordered"

protects "stage: a failed build leaves no reference for a consumer to pull"
seed_stale_dotenv() {
  mkdir -p "${ROOT}/tmp/ci"
  printf 'OCI_IMAGE_REF=%s/staging@sha256:%064d\n' "$PROJECT_IMAGE" 1 > "$DOTENV"
}
SEED=seed_stale_dotenv run "${JOB[@]}" STUB_DIGEST="$DIGEST" STUB_BAKE_STATUS=1 -- stage
assert_eq "a failed build exits 1" 1 "$RC"
assert_eq "a failed build removes an earlier reference and writes none" "<no file>" "$(dotenv)"
run "${JOB[@]}" STUB_DIGEST="$DIGEST" STUB_IMAGETOOLS_STATUS=1 -- stage
assert_eq "a tag the registry does not serve exits 1" 1 "$RC"
assert_eq "a tag the registry does not serve writes no reference" "<no file>" "$(dotenv)"
for bad in '' latest "sha256:abc" "${DIGEST}0"; do
  run "${JOB[@]}" STUB_DIGEST="$bad" -- stage
  assert_eq "a registry answer that is not a sha256 digest exits 1 (${bad:-empty})" 1 "$RC"
  assert_eq "a registry answer that is not a sha256 digest writes no reference (${bad:-empty})" "<no file>" "$(dotenv)"
done
run "${JOB[@]}" STUB_DIGEST="$DIGEST" STUB_LOGIN_STATUS=1 -- stage
assert_eq "a failed login exits 1" 1 "$RC"
assert_eq "a failed login starts no build" 0 "$(calls_of 'docker buildx bake')"

protects "stage: it runs only with a GitLab job's registry variables and a daemon"
for missing in CI_REGISTRY CI_REGISTRY_IMAGE CI_REGISTRY_USER CI_REGISTRY_PASSWORD CI_PIPELINE_ID; do
  run "${JOB[@]}" STUB_DIGEST="$DIGEST" "${missing}=" -- stage
  assert_eq "stage without ${missing} exits 1" 1 "$RC"
  assert_contains "stage without ${missing} names it" "$missing" "$OUT"
  assert_eq "stage without ${missing} pushes nothing" 0 "$(calls_of 'docker buildx bake .* --push')"
done
run "${JOB[@]}" STUB_DIGEST="$DIGEST" CI_PIPELINE_ID=latest -- stage
assert_eq "a pipeline id that is not a number exits 1" 1 "$RC"
run "${JOB[@]}" STUB_DIGEST="$DIGEST" STUB_DOCKER_INFO=down -- stage
assert_eq "stage without a daemon exits 1" 1 "$RC"
assert_contains "stage without a daemon says so" "no Docker daemon answers" "$OUT"

protects "stage: in a GitLab job the build context has the modes of a umask 022 checkout"
# GitLab fetches the sources with umask 0000. COPY keeps modes, so without
# this the image under test would have world-writable files.
seed_loose_checkout() {
  mkdir -p "${ROOT}/context-probe"
  : > "${ROOT}/context-probe/file"
  chmod 0777 "${ROOT}/context-probe"
  chmod 0666 "${ROOT}/context-probe/file"
}
SEED=seed_loose_checkout run "${JOB[@]}" STUB_DIGEST="$DIGEST" GITLAB_CI=true -- stage
assert_eq "stage in a GitLab job exits 0" 0 "$RC"
assert_contains "group and other write access is gone when the build starts" \
  "context drwxr-xr-x -rw-r--r--" "$CALLED"
SEED=seed_loose_checkout run "${JOB[@]}" STUB_DIGEST="$DIGEST" -- stage
assert_contains "outside a GitLab job the checkout's modes are left as they are" \
  "context drwxrwxrwx -rw-rw-rw-" "$CALLED"

protects "pull: a consumer pulls the digest the build job passed on, or stops"
run "${JOB[@]}" -- pull
assert_eq "pull with no OCI_IMAGE_REF exits 1" 1 "$RC"
assert_contains "pull with no OCI_IMAGE_REF says the report did not arrive" "OCI_IMAGE_REF is empty" "$OUT"
assert_eq "pull with no OCI_IMAGE_REF reaches no docker" "" "$CALLED"
for bad in "${PROJECT_IMAGE}/staging:pipeline-4242" "${PROJECT_IMAGE}/staging" \
  "${PROJECT_IMAGE}/staging@sha256:abc" "${PROJECT_IMAGE}/staging:pipeline-4242@md5:${DIGEST#sha256:}"; do
  run "${JOB[@]}" OCI_IMAGE_REF="$bad" -- pull
  assert_eq "pull refuses a reference without a sha256 digest (${bad##*/})" 1 "$RC"
  assert_eq "pull refuses it before any docker call (${bad##*/})" "" "$CALLED"
done
run "${JOB[@]}" OCI_IMAGE_REF="$REF" -- pull
assert_eq "pull exits 0" 0 "$RC"
assert_contains "pull logs in with the job's credentials" \
  "docker login --username gitlab-ci-token --password-stdin ${REGISTRY}" "$CALLED"
assert_contains "pull pulls the reference as given" "docker pull ${REF}" "$CALLED"
assert_not_contains "pull prints no password" "$PASSWORD" "${OUT}${CALLED}"
run OCI_IMAGE_REF="$REF" -- pull
assert_eq "pull without credentials exits 0" 0 "$RC"
assert_eq "pull without credentials does not log in" 0 "$(calls_of 'docker login')"
assert_contains "pull without credentials still pulls" "docker pull ${REF}" "$CALLED"
run "${JOB[@]}" OCI_IMAGE_REF="$REF" STUB_PULL_STATUS=1 -- pull
assert_eq "a failed pull exits 1" 1 "$RC"
assert_contains "a failed pull says how to get the image back" "run this pipeline's build job again" "$OUT"

protects "smoke: the image boots next to Valkey and serves / (ci.yml check-oci-image)"
run OCI_IMAGE_REF="$REF" -- smoke
assert_eq "smoke exits 0" 0 "$RC"
assert_matches "tools/oci/lib.sh pins Valkey by tag and digest" '^ghcr\.io/valkey-io/valkey:[^@]+@sha256:[0-9a-f]{64}$' "$VALKEY_IMAGE"
assert_contains "Valkey is the pinned image, on the network, under the name redis" \
  "docker run -d --name oci-smoke-valkey --network oci-smoke --network-alias redis ${VALKEY_IMAGE}" "$CALLED"
assert_contains "the container is the image under test with the Valkey URL and the six secrets by name" \
  "docker run -d --name oci-smoke-app --network oci-smoke -p 3000:3000 -e REDIS_URL=redis://redis:6379/0 -e SESSION_SECRET -e AUTH_SECRET -e ARGON2_SECRET -e FEDERATION_SECRET -e IDENTIFIER_SECRET -e SECRET ${REF}" "$CALLED"
for name in SESSION_SECRET AUTH_SECRET ARGON2_SECRET FEDERATION_SECRET IDENTIFIER_SECRET SECRET; do
  assert_contains "${name} has a value in docker's environment" "run-env ${name} set" "$CALLED"
done
assert_not_contains "no secret value is in an argument list" "feed0" "$CALLED"
assert_not_contains "no secret value is in the output" "feed0" "$OUT"
assert_contains "readiness and the endpoint are requests for /" \
  "curl -s -o /dev/null -w %{http_code} --connect-timeout 5 --max-time 5 http://localhost:3000/" "$CALLED"
assert_contains "the endpoint test follows the action's timeouts" \
  "curl -s -o /dev/null -w %{http_code} --connect-timeout 5 --max-time 10 http://localhost:3000/" "$CALLED"
assert_eq "the application log is kept for the job's artifacts" "log line of oci-smoke-app" \
  "$(cat "${ROOT}/tmp/ci/container-validation/app.log" 2> /dev/null)"
assert_eq "the Valkey log is kept for the job's artifacts" "log line of oci-smoke-valkey" \
  "$(cat "${ROOT}/tmp/ci/container-validation/redis.log" 2> /dev/null)"
logs_at="$(first_call 'docker logs oci-smoke-app')"
removed_at="$(printf '%s\n' "$CALLED" | grep -n '^docker rm -f oci-smoke-app oci-smoke-valkey' | tail -n 1 | cut -d: -f1)"
ordered=false
[ -n "$logs_at" ] && [ -n "$removed_at" ] && [ "$logs_at" -lt "$removed_at" ] && ordered=true
assert_eq "the logs are read before the containers are removed" true "$ordered"
run -- smoke onetime-test
assert_contains "smoke takes an image as its argument" "-e SECRET onetime-test" "$CALLED"

protects "smoke: a container that never answers 2xx, or an endpoint that does not, fails"
run OCI_IMAGE_REF="$REF" STUB_HTTP=000 -- smoke
assert_eq "no answer exits 1" 1 "$RC"
assert_eq "no answer is given 30 attempts" 30 "$(calls_of 'curl ')"
assert_eq "the attempts are 2 seconds apart" 30 "$(calls_of 'sleep 2$')"
assert_contains "the failure prints the container's log" "log line of oci-smoke-app" "$OUT"
assert_contains "the failure prints the container's state" '{"Status":"exited","ExitCode":1}' "$OUT"
assert_contains "the state is the State object, which has no environment" \
  "docker inspect --format {{json .State}} oci-smoke-app" "$CALLED"
assert_contains "the containers are removed after a failure" "docker rm -f oci-smoke-app oci-smoke-valkey" "$CALLED"
run OCI_IMAGE_REF="$REF" STUB_HTTP=302 -- smoke
assert_eq "a redirect is not readiness" 1 "$RC"
# The endpoint test would fail on a redirect too, so the exit status alone
# does not show that the wait refused it.
assert_contains "a redirect is waited out like no answer" "in 30 attempts (last: HTTP 302)" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_HTTP='503 503 204 200' -- smoke
assert_eq "a 2xx on the third attempt is readiness" 0 "$RC"
assert_contains "the attempt count is reported" "ready after 3 attempt(s) (HTTP 204)" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_HTTP='200 500' -- smoke
assert_eq "an endpoint that answers 500 exits 1" 1 "$RC"
assert_contains "the failed endpoint is counted" "1 of 1 endpoint(s) did not answer with a 2xx status" "$OUT"

protects "smoke: it starts nothing it cannot test"
run OCI_IMAGE_REF="$REF" STUB_IMAGE_STATUS=1 -- smoke
assert_eq "an image that is not in the store exits 1" 1 "$RC"
assert_eq "an image that is not in the store starts no container" 0 "$(calls_of 'docker run')"
run OCI_IMAGE_REF="$REF" STUB_PING_STATUS=1 -- smoke
assert_eq "a Valkey that never answers PING exits 1" 1 "$RC"
assert_eq "Valkey is given 30 attempts" 30 "$(calls_of 'docker exec oci-smoke-valkey redis-cli ping')"
assert_eq "the application is not started without Valkey" 0 "$(calls_of 'docker run -d --name oci-smoke-app')"
run OCI_IMAGE_REF="$REF" STUB_OPENSSL_FIXED=1 -- smoke
assert_eq "secrets that are not all different exit 1" 1 "$RC"
assert_contains "the reason is given" "the generated secrets are not all different" "$OUT"
assert_eq "the application is not started with them" 0 "$(calls_of 'docker run -d --name oci-smoke-app')"

CLEAN_REPORT='{"stats":{"expected":2,"skipped":0,"unexpected":0,"flaky":0},"suites":[]}'
# The shape Playwright 1.62 writes for a test that failed once and then
# passed: the spec is under a nested suite and its test has status "flaky".
FLAKY_REPORT='{"stats":{"expected":1,"skipped":0,"unexpected":0,"flaky":1},"suites":[{"title":"all/a.spec.js","file":"all/a.spec.js","specs":[],"suites":[{"title":"group","file":"all/a.spec.js","specs":[{"title":"passes","file":"all/a.spec.js","line":5,"ok":true,"tests":[{"status":"expected"}]},{"title":"passes on retry","file":"all/a.spec.js","line":6,"ok":true,"tests":[{"status":"flaky"}]}]}]}]}'
BASE_ENV="-e REDIS_URL=redis://redis:6379/0 -e SECRET -e HOST=localhost:3000 -e SSL=false -e RACK_ENV=production -e SESSION_COOKIE_SECURE=false -e BRAND_PRIMARY_COLOR=#3B82F6 -e AUTH_AUTOVERIFY=true -e EMAILER_MODE=logger"
APP_RUN="docker run -d --name oci-e2e-app --network oci-e2e -p 3000:3000"

protects "e2e: each lane boots the image with its own settings and runs its own suite (e2e.yml container-e2e-tests)"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" -- e2e simple
assert_eq "the simple lane exits 0" 0 "$RC"
assert_contains "Valkey is the pinned image, on the network, under the name redis" \
  "docker run -d --name oci-e2e-valkey --network oci-e2e --network-alias redis ${VALKEY_IMAGE}" "$CALLED"
assert_contains "the simple lane's container" "${APP_RUN} ${BASE_ENV} -e AUTHENTICATION_MODE=simple ${REF}" "$CALLED"
assert_contains "the simple lane runs e2e/all/" "pnpm test:playwright e2e/all/" "$CALLED"
assert_eq "the simple lane does not look for an authdb" 0 "$(calls_of 'docker exec oci-e2e-app test -f')"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" -- e2e full
assert_eq "the full lane exits 0" 0 "$RC"
# The full lane generates all three. They are for the container.
assert_eq "Playwright's environment has none of the container's secrets" "playwright-secrets " \
  "$(printf '%s\n' "$CALLED" | grep '^playwright-secrets')"
assert_contains "only loopback publishes the test mailbox" \
  "docker run -d --name oci-e2e-mailpit --network oci-e2e --network-alias mailpit -p 127.0.0.1::8025" "$CALLED"
assert_contains "Playwright reads the mapped Mailpit port" "playwright-mailpit http://127.0.0.1:32812" "$CALLED"
assert_contains "the full lane's container" \
  "${APP_RUN} ${BASE_ENV/EMAILER_MODE=logger/EMAILER_MODE=smtp} -e AUTHENTICATION_MODE=full -e SMTP_HOST=mailpit -e SMTP_PORT=1025 -e SMTP_TLS=false -e AUTH_DATABASE_URL=sqlite://data/auth.db -e ACCOUNT_ID_SECRET -e AUTH_SECRET -e AUTH_VERIFY_ACCOUNT_ENABLED=false -e CREATE_ACCOUNT_RATE_LIMIT_ENABLED=false -e ENABLE_ORGS=true ${REF}" "$CALLED"
for name in SECRET ACCOUNT_ID_SECRET AUTH_SECRET; do
  assert_contains "the full lane's ${name} has a value in docker's environment" "run-env ${name} set" "$CALLED"
done
assert_contains "the full lane runs e2e/full/" "pnpm test:playwright e2e/full/" "$CALLED"
assert_contains "the full lane requires the authdb the Rodauth migrations create" \
  "docker exec oci-e2e-app test -f /app/data/auth.db" "$CALLED"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" -- e2e i18n
assert_eq "the i18n lane exits 0" 0 "$RC"
assert_contains "the i18n lane's container" \
  "${APP_RUN} ${BASE_ENV} -e AUTHENTICATION_MODE=simple -e I18N_ENABLED=true ${REF}" "$CALLED"
assert_contains "the i18n lane runs e2e/i18n/" "pnpm test:playwright e2e/i18n/" "$CALLED"

protects "e2e: Playwright runs against the container, as CI, with an account of its own"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" -- e2e full
assert_matches "Playwright gets the base URL, CI=true and generated credentials, in the checkout" \
  "^playwright-env base=http://localhost:3000 ci=true email=e2e-beef[0-9]{12}@example\\.com password=set cwd=.*/root\$" \
  "$(printf '%s\n' "$CALLED" | grep '^playwright-env')"
assert_not_contains "no secret value is in an argument list" "feed0" "$CALLED"
assert_not_contains "no secret value or password is in the output" "feed0" "$OUT"
assert_not_contains "the account's password is in no line of output" "PaSsWoRd" "$OUT"
assert_eq "no reporter is named on the command line, which would replace the config's list" 0 \
  "$(calls_of 'pnpm test:playwright .*--reporter')"
for file in app.log redis.log docker-ps.txt; do
  exists=false
  [ -f "${ROOT}/tmp/e2e-container-logs/${file}" ] && exists=true
  assert_eq "a green run keeps ${file} for the job's artifacts" true "$exists"
done
assert_eq "no JUnit conversion unless a file is named" 0 "$(calls_of 'pnpm exec')"

protects "e2e: a test that passed only on a retry fails the lane, whatever Playwright's own status"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$FLAKY_REPORT" -- e2e simple
assert_eq "a flaky test exits 1 although Playwright exited 0" 1 "$RC"
assert_contains "the flaky count is reported" "1 test(s) in the simple lane passed only on retry" "$OUT"
assert_contains "the flaky test is named" "  - all/a.spec.js:6 › passes on retry" "$OUT"
assert_not_contains "a test that passed first time is not listed" "› passes
" "${OUT}
"
run OCI_IMAGE_REF="$REF" -- e2e simple
assert_eq "a missing JSON report exits 1" 1 "$RC"
assert_contains "a missing JSON report is named" "Playwright JSON report not found at e2e/test-results/results.json" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_REPORT='{"stats":' -- e2e simple
assert_eq "a JSON report that does not parse exits 1" 1 "$RC"
run OCI_IMAGE_REF="$REF" STUB_REPORT='{"stats":{"flaky":"many"}}' -- e2e simple
assert_eq "a flaky count that is not a number exits 1" 1 "$RC"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" STUB_PLAYWRIGHT_STATUS=1 -- e2e simple
assert_eq "a failed Playwright run exits 1" 1 "$RC"
assert_contains "the gate still runs after a failed Playwright run" \
  "no test in the simple lane passed only on retry" "$OUT"
assert_contains "a failed run prints the application log" "log line of oci-e2e-app" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$FLAKY_REPORT" STUB_PLAYWRIGHT_STATUS=1 -- e2e simple
assert_contains "flaky tests are listed after a failed Playwright run too" "  - all/a.spec.js:6 › passes on retry" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" STUB_PLAYWRIGHT_STATUS=3 -- e2e simple
assert_eq "Playwright's exit status is the command's" 3 "$RC"

protects "e2e: a container that is not ready, or not the lane it should be, fails before Playwright starts"
run OCI_IMAGE_REF="$REF" STUB_HTTP=000 -- e2e simple
assert_eq "an application that never answers exits 1" 1 "$RC"
assert_eq "it is given 24 attempts, 5 seconds apart" 24 "$(calls_of 'sleep 5$')"
assert_eq "Playwright does not start" 0 "$(calls_of 'pnpm')"
assert_eq "its log is kept" "log line of oci-e2e-app" "$(cat "${ROOT}/tmp/e2e-container-logs/app.log" 2> /dev/null)"
assert_contains "its log is printed" "log line of oci-e2e-app" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_HTTP='503 200 200' -- e2e simple
assert_contains "/ is tried when /health does not answer" \
  "curl -f -s --max-time 5 http://localhost:3000/health
curl -f -s --max-time 5 http://localhost:3000/" "$CALLED"
run OCI_IMAGE_REF="$REF" STUB_HTTP='200 500' -- e2e simple
assert_eq "a home page that is not 200 exits 1" 1 "$RC"
assert_contains "the status is reported" "the home page answered HTTP 500, not 200" "$OUT"
assert_eq "Playwright does not start" 0 "$(calls_of 'pnpm')"
# With a report that would pass the gate, so only the health check can fail.
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" STUB_HTTP='200 204' -- e2e simple
assert_eq "another 2xx is not the home page's 200" 1 "$RC"
assert_contains "the other 2xx is reported" "the home page answered HTTP 204, not 200" "$OUT"
assert_eq "Playwright does not start" 0 "$(calls_of 'pnpm')"
run OCI_IMAGE_REF="$REF" STUB_BODY='<html></html>' -- e2e simple
assert_eq "a home page without the bootstrap state exits 1" 1 "$RC"
assert_contains "the reason is given" "does not contain __BOOTSTRAP_ME__" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_AUTHDB_STATUS=1 -- e2e full
assert_eq "a full lane without its authdb exits 1" 1 "$RC"
assert_contains "the reason is given" "authdb is not at /app/data/auth.db" "$OUT"
assert_eq "Playwright does not start" 0 "$(calls_of 'pnpm')"
run OCI_IMAGE_REF="$REF" STUB_IMAGE_STATUS=1 -- e2e simple
assert_eq "an image that is not in the store exits 1" 1 "$RC"
assert_eq "an image that is not in the store starts no container" 0 "$(calls_of 'docker run')"

protects "e2e: the JUnit report is an extra, written when the environment names a file"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" PLAYWRIGHT_JUNIT_OUTPUT_FILE=e2e/test-results/junit.xml -- e2e simple
assert_eq "the lane exits 0" 0 "$RC"
assert_contains "the blob report is converted with Playwright's own command" \
  "pnpm exec playwright merge-reports --reporter junit e2e/blob-report" "$CALLED"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" STUB_MERGE_STATUS=1 \
  PLAYWRIGHT_JUNIT_OUTPUT_FILE=e2e/test-results/junit.xml -- e2e simple
assert_eq "a failed conversion does not fail a green lane" 0 "$RC"
assert_contains "a failed conversion is reported" "no JUnit report" "$OUT"
run OCI_IMAGE_REF="$REF" STUB_REPORT="$CLEAN_REPORT" STUB_PLAYWRIGHT_STATUS=1 \
  PLAYWRIGHT_JUNIT_OUTPUT_FILE=e2e/test-results/junit.xml -- e2e simple
assert_eq "a red lane stays red" 1 "$RC"
assert_contains "a red lane is converted too" "pnpm exec playwright merge-reports" "$CALLED"

protects "lite: the image under test is built from this pipeline's application image, and nothing starts without it"
# The stand-ins answer for no container, so lite-startup.sh fails here and no
# lane starts. The lanes themselves run in the container-lite job.
SEED=seed_loose_checkout run OCI_IMAGE_REF="$REF" GITLAB_CI=true -- lite
tag="$(printf '%s\n' "$CALLED" | sed -n 's/.*lite.tags=\([^ ]*\) .*/\1/p')"
assert_matches "the build tag belongs to this run" '^oci-lite:run-[[:alnum:]]+$' "$tag"
assert_contains "the build is the bake target lite on the pulled image, loaded and not pushed" \
  "docker buildx bake -f docker/bake.hcl --set lite.contexts.main=docker-image://${REF} --set lite.tags=${tag} --set lite.args.VERSION=ci-test --set *.platform=linux/amd64 --load lite" "$CALLED"
assert_contains "cleanup removes the temporary tag" "docker image rm $tag" "$CALLED"
assert_contains "group and other write access is gone when the build starts" "context drwxr-xr-x -rw-r--r--" "$CALLED"
assert_eq "a failed lite-startup.sh exits 1" 1 "$RC"
assert_contains "it is named" "lite-startup.sh failed" "$OUT"
assert_eq "no lane starts after it" 0 "$(calls_of 'docker run -d')"
run OCI_IMAGE_REF="$REF" STUB_BAKE_STATUS=1 -- lite
assert_eq "a failed build exits 1" 1 "$RC"
assert_eq "a failed build starts no container" 0 "$(calls_of 'docker run')"
run OCI_IMAGE_REF="$REF" STUB_IMAGE_STATUS=1 -- lite
assert_eq "an application image that is not in the store exits 1" 1 "$RC"
assert_eq "nothing is built without it" 0 "$(calls_of 'docker buildx')"
run OCI_IMAGE_REF="$REF" -- lite lite-test off-nojobs-bundled
assert_eq "a given image is not built" 0 "$(calls_of 'docker buildx')"
assert_contains "it is the one that is tested" " lite-test " "$CALLED"

protects "lite: each run owns its resources and every lane has a fresh mailbox"
run -- lite lite-test simple-jobs-bundled off-nojobs-external simple-jobs-bundled
assert_eq "a repeated lane exits 64" 64 "$RC"
assert_eq "duplicates are rejected before Docker starts" "" "$CALLED"
assert_contains "the repeated lane is named" "duplicate lane: simple-jobs-bundled" "$OUT"
run STUB_LITE=partial -- lite lite-test off-jobs-bundled
assert_eq "a failed RabbitMQ start stops the run" 1 "$RC"
assert_eq "only the created Valkey is removed" "docker rm -f valkey-id" "$(printf '%s\n' "$CALLED" | awk '/^docker rm /')"
assert_contains "only the created network is removed" "docker network rm network-id" "$CALLED"
assert_not_contains "no logs from an unowned broker" "docker logs " "$CALLED"

protects "lite: the running app and the broker must demonstrate the selected mode and worker delivery"
run STUB_LITE=ok -- lite lite-test off-jobs-bundled
assert_eq "the deliberate worker restart is allowed" 0 "$RC"
assert_contains "the lane cleans up its own app" "docker rm -f app-id" "$CALLED"
assert_not_contains "a caller-supplied image is left alone" "docker image rm" "$CALLED"
run STUB_LITE=ok STUB_AUTH=simple -- lite lite-test off-jobs-bundled
assert_eq "simple auth in an off lane fails" 1 "$RC"
assert_contains "the auth mismatch is named" "expected off, got simple" "$OUT"
run STUB_LITE=unpublished -- lite lite-test off-jobs-bundled
assert_eq "a zero-exit failed publication fails the lane" 1 "$RC"
assert_contains "the CLI summary is checked" "ping publication failed" "$OUT"
run STUB_LITE=lost -- lite lite-test off-jobs-bundled
assert_eq "a published ping missing from RabbitMQ fails the lane" 1 "$RC"
assert_contains "the missing ping is named" "ping is not in email.message.send" "$OUT"

protects "lite: the worker PID may change only at the requested restart"
run STUB_LITE=early-restart -- lite lite-test off-jobs-bundled
assert_eq "a crash before the planned restart fails" 1 "$RC"
assert_contains "the premature restart is named" "worker was started again before the queue test" "$OUT"
run STUB_LITE=restart -- lite lite-test off-jobs-bundled
assert_eq "a worker crash after delivery fails" 1 "$RC"
assert_contains "the worker restart is named" "worker was started again" "$OUT"
run STUB_LITE=idle-restart -- lite lite-test off-nojobs-bundled
assert_eq "an idle worker restart fails with jobs disabled" 1 "$RC"
assert_contains "the idle worker restart is named" "worker was started again" "$OUT"

finish

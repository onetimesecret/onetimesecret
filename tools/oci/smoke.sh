#!/usr/bin/env bash
#
# tools/oci/smoke.sh — bin/oci smoke [<image>]: container validation. It
# boots the application image next to a Valkey container and requires `/` to
# answer, which is what ci.yml's check-oci-image job asserts with the
# test-docker-container action: the image starts and serves its home page.
#
#   - Valkey and the application share a Docker network, and the application
#     reaches Valkey there as `redis`. The GitHub job publishes a Valkey
#     service on the runner and points the container at host.docker.internal.
#   - The container gets the six secrets of the generate-test-secrets action,
#     generated here, checked to be different from each other, and passed by
#     name. Their values are not printed.
#   - Readiness: `/` answers 2xx within 30 attempts, 2 seconds apart, as the
#     job's inputs to the action say. Then each endpoint in ENDPOINTS must
#     answer 2xx.
#   - On any failure the container's log and its state are printed. The
#     state is `docker inspect`'s State object, not all of it: the full
#     output lists the container's environment, secrets included.
#   - The logs of both containers are written to tmp/ci/container-validation/
#     on every run, and the containers and the network are removed.
#
# <image> defaults to $OCI_IMAGE_REF (bin/oci pull). It must already be in
# the Docker image store.
set -uo pipefail

# shellcheck source=tools/oci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/oci smoke [<image>] (default: \$OCI_IMAGE_REF)"
[ "$#" -le 1 ] || oci_usage_error "$usage"
image="${1:-${OCI_IMAGE_REF:-}}"
case "$image" in
  '' | -*) oci_usage_error "$usage" ;;
esac

NETWORK=oci-smoke
VALKEY=oci-smoke-valkey
APP=oci-smoke-app
PORT=3000
BASE_URL="http://localhost:${PORT}"
ENDPOINTS=(/)
WAIT_ATTEMPTS=30
WAIT_INTERVAL=2
SECRETS=(SESSION_SECRET AUTH_SECRET ARGON2_SECRET FEDERATION_SECRET IDENTIFIER_SECRET SECRET)
LOG_DIR="${OCI_OUT_DIR}/container-validation"

oci_require_docker
docker image inspect "$image" > /dev/null 2>&1 ||
  oci_die "the image ${image} is not in the Docker image store: bin/oci pull, or build it first"

finish() {
  local rc=$?
  oci_collect_logs "$LOG_DIR" "$APP" "$VALKEY"
  if [ "$rc" -ne 0 ]; then
    oci_section_start oci_smoke_log "Container log (last 200 lines; all of it in tmp/ci/container-validation/app.log)"
    tail -n 200 "${LOG_DIR}/app.log" 2> /dev/null || true
    oci_section_end oci_smoke_log
    printf 'Container state: %s\n' "$(docker inspect --format '{{json .State}}' "$APP" 2>&1 || true)"
  fi
  oci_remove "$NETWORK" "$APP" "$VALKEY"
  exit "$rc"
}

# Leftovers of an earlier run on the same daemon.
oci_remove "$NETWORK" "$APP" "$VALKEY"
trap finish EXIT

oci_section_start oci_smoke_start "Start Valkey and ${image}"
oci_valkey_up "$NETWORK" "$VALKEY"
oci_export_secrets "${SECRETS[@]}"
values=()
run_args=(run -d --name "$APP" --network "$NETWORK" -p "${PORT}:${PORT}" -e REDIS_URL=redis://redis:6379/0)
for name in "${SECRETS[@]}"; do
  values+=("${!name}")
  run_args+=(-e "$name")
done
[ "$(printf '%s\n' "${values[@]}" | sort -u | wc -l)" -eq "${#SECRETS[@]}" ] ||
  oci_die "the generated secrets are not all different"
docker "${run_args[@]}" "$image" > /dev/null || oci_die "could not start a container from ${image}"
oci_section_end oci_smoke_start

status=000
ready=false
for attempt in $(seq 1 "$WAIT_ATTEMPTS"); do
  status="$(oci_http_status "${BASE_URL}/" 5)"
  if [[ "$status" =~ ^2[0-9][0-9]$ ]]; then
    ready=true
    break
  fi
  if [ $((attempt % 5)) -eq 0 ] || [ "$status" != 000 ]; then
    printf 'Attempt %s/%s: HTTP %s\n' "$attempt" "$WAIT_ATTEMPTS" "$status"
  fi
  sleep "$WAIT_INTERVAL"
done
[ "$ready" = true ] ||
  oci_die "the container did not answer ${BASE_URL}/ with a 2xx status in ${WAIT_ATTEMPTS} attempts (last: HTTP ${status})"
printf 'bin/oci smoke: ready after %s attempt(s) (HTTP %s)\n' "$attempt" "$status"

failed=0
for endpoint in "${ENDPOINTS[@]}"; do
  url="${BASE_URL}/${endpoint#/}"
  status="$(oci_http_status "$url" 10)"
  if [[ "$status" =~ ^2[0-9][0-9]$ ]]; then
    printf '  ok   %s HTTP %s\n' "$url" "$status"
  else
    printf '  FAIL %s HTTP %s\n' "$url" "$status"
    failed=$((failed + 1))
  fi
done
[ "$failed" -eq 0 ] ||
  oci_die "${failed} of ${#ENDPOINTS[@]} endpoint(s) did not answer with a 2xx status"
printf 'bin/oci smoke: %s endpoint(s) passed\n' "${#ENDPOINTS[@]}"

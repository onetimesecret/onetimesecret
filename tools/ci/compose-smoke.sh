#!/usr/bin/env bash
#
# tools/ci/compose-smoke.sh — bin/ci compose-smoke <simple|full|pinned|docker-run>:
# one job of .github/workflows/compose-smoke.yml. Each brings up a documented
# Docker quick start and checks it with bin/testsuite-installer proof-of-life.
#
#   simple      compose-smoke: `config -q` over every documented combination
#               of compose files, then the simple stack from the published
#               image its compose file pins.
#   full        full-stack-smoke: the application image built from source
#               (bake target `main`) and the Caddy proxy, the full stack, and
#               a request through the proxy.
#   pinned      app-boot-pinned: the app service of the full stack, from the
#               published image the compose file pins.
#   docker-run  docker-run-readme: the `docker run` quick start, with the
#               image tag README.md names.
#
# The docker commands, their flags and their timeouts are the workflow's;
# tools/ci/tests/compose-smoke-test.sh fails when they differ. What is
# different in a GitLab job:
#
#   - The variables compose interpolates are exported by this command. On
#     GitHub they pass from step to step through $GITHUB_ENV.
#   - This command prints the container logs of a failed run and removes the
#     stack on its way out. The job's daemon is gone by after_script.
#   - `simple` in a merge request pipeline, when the pinned image is not
#     published: a release merge request raises the pin before the tag
#     exists. The bring-up and proof-of-life are skipped and the command
#     exits 110. The job allows that one code, so it shows a warning instead
#     of a pass (migration plan §4.5). In every other pipeline an unpublished
#     pin exits 1, and no other failure leaves with 110.
#   - `docker-run` waits for the app to accept a connection before
#     proof-of-life. The published port resets connections until Puma
#     listens, and proof-of-life's curl retries a refused connection, not a
#     reset one. The wait decides nothing: proof-of-life runs after it
#     whether or not the app answered.
#   - A failed `proof-of-life --print-script` fails `full` and `pinned`
#     (pipefail). The workflow's steps run without pipefail.
#
# GitLab CI only: it overwrites the checkout's .env, writes key files beside
# it and, for `full`, edits etc/examples/Caddyfile-example in place.
#
# BIN_CI_SMOKE_ROOT names another directory to work in, for the offline suite
# in tools/ci/tests/ only.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The one exit status .gitlab/ci/smoke.yml allows for the compose-smoke job.
SKIPPED_BRING_UP=110
SIMPLE=docker/compose/docker-compose.simple.yml
FULL=docker/compose/docker-compose.full.yml
MAILPIT=docker/compose/docker-compose.mailpit.yml
APP_URL=http://127.0.0.1:3000
# The application image `full` consumes: the reference the app, worker and
# scheduler services of the full stack resolve to with OTS_IMAGE_TAG set to
# the tag. build_app_image is the only place that provides it.
SOURCE_BUILT_TAG=ci-fullstack
SOURCE_BUILT_IMAGE="onetimesecret/onetimesecret:${SOURCE_BUILT_TAG}"

usage="usage: bin/ci compose-smoke <simple|full|pinned|docker-run>"
[ "$#" -eq 1 ] || ci_usage_error "$usage"
case "$1" in
  simple | full | pinned | docker-run) variant="$1" ;;
  *) ci_usage_error "${usage} (not a stack: $1)" ;;
esac
if [ "${GITLAB_CI:-}" != true ]; then
  ci_die "bin/ci compose-smoke overwrites the checkout's .env, writes key files and edits etc/examples/Caddyfile-example, so it runs only in a GitLab CI job (GITLAB_CI=true)"
fi
cd "${BIN_CI_SMOKE_ROOT:-$CI_REPO_ROOT}"

# The compose file of the variant's stack; `docker-run` has none.
case "$variant" in
  simple) stack="$SIMPLE" ;;
  full | pinned) stack="$FULL" ;;
  docker-run) stack="" ;;
esac
run_image="" # the image `docker-run` starts
skipped=""   # set when the run ends at the skipped bring-up
section=0

# A step of the workflow: one section of the job log.
step() { # <title>
  [ "$section" -eq 0 ] || ci_section_end "compose_smoke_${section}"
  section=$((section + 1))
  ci_section_start "compose_smoke_${section}" "$1"
}

# Prints a command, then runs it. Not for a command that carries a secret.
run() {
  printf '+ %s\n' "$*"
  "$@"
}

# The workflow's "Dump logs on failure" and "Tear down" steps: the logs after
# any failure, the removal after every run.
finish() {
  local status=$?
  trap - EXIT
  [ "$section" -eq 0 ] || ci_section_end "compose_smoke_${section}"
  if [ "$status" -ne 0 ] && [ -z "$skipped" ]; then
    [ "$status" -ne "$SKIPPED_BRING_UP" ] || status=1
    ci_section_start compose_smoke_logs "Container logs of the failed run"
    if [ -n "$stack" ]; then
      docker compose -f "$stack" logs --no-color || true
    fi
    if [ "$variant" = docker-run ]; then
      docker ps -a || true
      docker logs "$(docker ps -aq --filter "ancestor=${run_image}" | head -n1)" || true
    fi
    ci_section_end compose_smoke_logs
  fi
  if [ -n "$stack" ]; then
    ci_section_start compose_smoke_down "Tear down"
    docker compose -f "$stack" down -v || [ "$status" -ne 0 ] || status=1
    ci_section_end compose_smoke_down
  fi
  exit "$status"
}
trap finish EXIT

# Compose interpolates ${SECRET:?} and ${VALKEY_PASSWORD:?} for `config` too,
# from the environment, and the app service reads the checkout's .env as its
# env_file. Throwaway values: the stack is removed when the run ends.
seed_simple_env() {
  local secret valkey_password
  secret="$(openssl rand -hex 32)"
  valkey_password="$(openssl rand -hex 32)"
  export SECRET="$secret" VALKEY_PASSWORD="$valkey_password"
  printf 'SECRET=%s\nVALKEY_PASSWORD=%s\n' "$secret" "$valkey_password" > .env
}

# The same for the full stack, through the script the GitHub jobs call. It
# writes .env itself and the variables to the file named in SEED_ENV_FILE.
seed_compose_env() {
  local env_file
  env_file="$(mktemp "${TMPDIR:-/tmp}/compose-smoke-env.XXXXXX")"
  SEED_ENV_FILE="$env_file" bin/testsuite-installer seed-compose-env
  set -a
  # shellcheck source=/dev/null
  . "$env_file"
  set +a
  rm -f "$env_file"
}

# The full stack's compose file requires RABBITMQ_USER and RABBITMQ_PASS. It
# is only linted here, so these two are set for the four commands alone.
lint_combinations() {
  local -x RABBITMQ_USER=lint RABBITMQ_PASS=lint
  run docker compose config -q
  run docker compose -f "$SIMPLE" config -q
  run docker compose -f "$FULL" config -q
  run docker compose -f "$SIMPLE" -f "$MAILPIT" config -q
}

# Returns when the image the simple stack pins is published. Only a missing
# manifest counts as unpublished: any other answer (a rate limit, a network
# error) fails, so that a registry fault never skips the bring-up.
require_published_pin() {
  local tag image out
  tag="$(grep -oE 'OTS_IMAGE_TAG:-v[0-9]+\.[0-9]+\.[0-9]+' "$SIMPLE" | head -n1 | cut -d- -f2 || true)"
  [ -n "$tag" ] || ci_die "no \${OTS_IMAGE_TAG:-vX.Y.Z} default found in ${SIMPLE}"
  image="onetimesecret/onetimesecret:${tag}"
  if out="$(docker manifest inspect "$image" 2>&1 > /dev/null)"; then
    printf 'Pinned image is published: %s\n' "$image"
    return 0
  fi
  if ! grep -q 'no such manifest' <<< "$out"; then
    ci_die "could not query ${image}: ${out}"
  fi
  if [ "${CI_PIPELINE_SOURCE:-}" != merge_request_event ]; then
    ci_die "${image} is not published; the pin on this branch names a missing tag"
  fi
  skipped=1
  printf 'bin/ci compose-smoke: %s is not published yet. Bring-up and proof-of-life skipped; exit %s marks the job with a warning.\n' \
    "$image" "$SKIPPED_BRING_UP" >&2
  exit "$SKIPPED_BRING_UP"
}

# From source, with the bake file releases use. The job's daemon has the
# docker build driver, so the image is in its image store without --load.
#
# The bake file builds linux/amd64 unless PLATFORMS names another platform.
# The stack runs on this daemon, so the image is built for the daemon's own:
# linux/amd64 on the hosted runners, as on GitHub, and no emulated build or
# stack where the job runs on an arm64 machine.
build_app_image() {
  local platform
  platform="$(docker version --format '{{.Server.Os}}/{{.Server.Arch}}')"
  PLATFORMS="$platform" run docker buildx bake -f docker/bake.hcl main \
    --set '*.args.ALLOW_DEV_VERSION=true' \
    --set "main.tags=${SOURCE_BUILT_IMAGE}"
}

# The documented Caddyfile names the ACME issuer, and DOMAIN=localhost can
# never get a public certificate. In the checkout's copy only, the
# `tls { ... }` block of the site becomes `tls internal`, so Caddy serves a
# self-signed certificate at once. The block is matched by brace depth.
swap_caddy_tls_issuer() {
  local caddyfile=etc/examples/Caddyfile-example
  awk '
    BEGIN { skipping = 0; depth = 0; done = 0 }
    !done && /^\ttls \{$/ {
      print "\ttls internal"
      depth = 1; skipping = 1; done = 1
      next
    }
    skipping {
      line = $0
      o = gsub(/\{/, "{", line)
      c = gsub(/\}/, "}", line)
      depth += o - c
      if (depth <= 0) skipping = 0
      next
    }
    { print }
  ' "$caddyfile" > "${caddyfile}.tmp"
  mv "${caddyfile}.tmp" "$caddyfile"
  if ! grep -q $'^\ttls internal$' "$caddyfile" || grep -q 'issuer acme' "$caddyfile"; then
    ci_die "could not swap Caddy's tls issuer for the internal one: the tls {} block of ${caddyfile} has another shape; update the awk pattern in tools/ci/compose-smoke.sh"
  fi
}

# The app service publishes no host port, so proof-of-life runs inside its
# container, from stdin.
proof_of_life_in_app() { # [<docker compose exec option>...]
  bin/testsuite-installer proof-of-life --print-script |
    docker compose -f "$FULL" exec -T "$@" app bash -s -- "$APP_URL"
}

# Caddy serves {$DOMAIN}:443 with its internal CA and proxies to app:3000.
ingress_through_caddy() {
  local code
  code="$(curl --silent --insecure --output /dev/null \
    --retry 5 --retry-connrefused --retry-delay 2 --max-time 20 \
    --write-out '%{http_code}' https://localhost/api/v2/status)" || true
  [ "$code" = 200 ] ||
    ci_die "GET https://localhost/api/v2/status through Caddy returned ${code:-no status} (want 200)"
  printf 'Caddy ingress OK (200)\n'
}

wait_for_listener() { # <url>
  local attempt
  for attempt in $(seq 1 60); do
    if curl --silent --output /dev/null --max-time 5 "$1"; then
      printf 'bin/ci compose-smoke: %s answered after %s attempt(s)\n' "$1" "$attempt"
      return 0
    fi
    sleep 1
  done
  printf 'bin/ci compose-smoke: %s gave no answer in 60 attempts\n' "$1" >&2
}

simple() {
  step "Seed SECRET and VALKEY_PASSWORD (interpolation) and .env (env_file target)"
  seed_simple_env
  step "Lint all documented compose combinations (config -q)"
  lint_combinations
  step "Is the pinned image published?"
  require_published_pin
  step "Bring up the simple stack (--wait on the app healthcheck)"
  run docker compose -f "$SIMPLE" up -d --wait --wait-timeout 180 --quiet-pull --renew-anon-volumes
  step "Proof of life, with the first-account step"
  POL_CREATE_ACCOUNT=1 POL_EXEC="docker compose -f ${SIMPLE} exec -T app" \
    bin/testsuite-installer proof-of-life "$APP_URL"
}

full() {
  step "Seed throwaway secrets (compose interpolation and .env)"
  seed_compose_env
  step "Build the app image from source (bake main)"
  build_app_image
  step "Build the Caddy proxy (compose build)"
  run docker compose -f "$FULL" build proxy
  step "Swap Caddy's TLS issuer for its internal CA"
  swap_caddy_tls_issuer
  step "Bring up the full stack (--wait on the healthchecks)"
  OTS_IMAGE_TAG="$SOURCE_BUILT_TAG" run docker compose -f "$FULL" up -d --wait --wait-timeout 300 --quiet-pull
  step "Proof of life inside the app container, with the first-account step"
  proof_of_life_in_app -e POL_CREATE_ACCOUNT=1
  step "Ingress through Caddy (https://localhost)"
  ingress_through_caddy
}

pinned() {
  step "Seed throwaway secrets (compose interpolation and .env)"
  seed_compose_env
  # No OTS_IMAGE_TAG: compose pulls the published image its file pins. The
  # app service and what it depends on, not the proxy.
  step "Bring up the app from the pinned published image (--wait)"
  run docker compose -f "$FULL" up -d --wait --wait-timeout 300 --quiet-pull app
  step "Proof of life inside the app container"
  proof_of_life_in_app
}

docker_run() {
  step "Resolve the image tag README.md documents"
  run_image="$(grep -oE 'onetimesecret/onetimesecret:v[0-9]+\.[0-9]+\.[0-9]+' README.md | head -n1 || true)"
  [ -n "$run_image" ] ||
    ci_die "could not find a pinned onetimesecret/onetimesecret:vX.Y.Z tag in README.md"
  printf 'Testing documented image: %s\n' "$run_image"
  step "Start Redis (README step 1)"
  run docker network create onetime
  openssl rand -hex 32 > .ots_redis_password
  chmod 600 .ots_redis_password
  docker run -d --name onetime-redis --network onetime redis:trixie \
    redis-server --requirepass "$(cat .ots_redis_password)"
  step "Generate the persistent secret key (README step 2)"
  openssl rand -hex 32 > .ots_secret
  chmod 600 .ots_secret
  step "Run the app container (README step 3)"
  docker run -p 127.0.0.1:3000:3000 -d \
    --network onetime \
    -e REDIS_URL="redis://:$(cat .ots_redis_password)@onetime-redis:6379/0" \
    -e SECRET="$(cat .ots_secret)" \
    -e HOST=localhost:3000 \
    -e AUTH_REQUIRED=false \
    -e SSL=false \
    "$run_image"
  step "Proof of life"
  wait_for_listener "${APP_URL}/api/v2/status"
  bin/testsuite-installer proof-of-life "$APP_URL"
}

case "$variant" in
  simple) simple ;;
  full) full ;;
  pinned) pinned ;;
  docker-run) docker_run ;;
esac

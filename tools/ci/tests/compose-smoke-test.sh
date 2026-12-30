#!/usr/bin/env bash
#
# tools/ci/tests/compose-smoke-test.sh
#
# bin/ci compose-smoke against stand-ins: `docker`, `curl`, `openssl` and
# `sleep` stubs on PATH, and a scratch directory (BIN_CI_SMOKE_ROOT) with a
# stub bin/testsuite-installer and copies of the three files the command
# reads or edits: the simple stack's compose file, README.md and the example
# Caddyfile.
#
# WHAT THIS PROTECTS
#
# The four variants match the jobs of .github/workflows/compose-smoke.yml.
# A docker command dropped here, or one that lost a flag (a timeout, the service
# name), leaves a job that brings up less than the documented quick start and
# passes. So every docker command of a GitHub job that has no shell expansion
# in it must be a command the matching variant runs, and the commands with
# expansions are compared one by one below.
#
# A development build must reach proof-of-life even before publication.
# On main, a missing image or registry error must still fail the job.
#
# Every call here sets BIN_CI_SMOKE_ROOT. Without it the command would
# overwrite this checkout's .env and edit its Caddyfile example.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORKFLOW="${REPO_ROOT}/.github/workflows/compose-smoke.yml"
SIMPLE=docker/compose/docker-compose.simple.yml
FULL=docker/compose/docker-compose.full.yml
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
ROOT="${WORK}/root"
CALLS="${WORK}/calls.log"
ENVLOG="${WORK}/env.log"
COUNT="${WORK}/openssl.count"
# The command's TMPDIR, where it keeps the file it reads the seeded variables
# from.
SCRATCH="${WORK}/tmp"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# docker: every call is recorded, and in the second log with the variables
# the command is meant to scope. `manifest inspect` answers as STUB_MANIFEST
# says; `exec -T` records what it was sent on stdin; `version` prints
# STUB_DOCKER_PLATFORM; a call that contains STUB_DOCKER_FAIL exits with
# STUB_DOCKER_FAIL_STATUS.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
args="$*"
printf 'docker %s\n' "$args" >> "$STUB_CALLS"
printf 'docker %s :: OTS_IMAGE_TAG=%s RABBITMQ_USER=%s SECRET=%s VALKEY_PASSWORD=%s AUTH_SECRET=%s PLATFORMS=%s\n' \
  "$args" "${OTS_IMAGE_TAG-unset}" "${RABBITMQ_USER-unset}" "${SECRET-unset}" \
  "${VALKEY_PASSWORD-unset}" "${AUTH_SECRET-unset}" "${PLATFORMS-unset}" >> "$STUB_ENV"
case "$args" in
  'manifest inspect '*)
    case "${STUB_MANIFEST:-published}" in
      published) printf '{"schemaVersion": 2}\n' ;;
      missing)
        printf 'no such manifest: docker.io/%s\n' "$3" >&2
        exit 1
        ;;
      *)
        printf 'toomanyrequests: You have reached your unauthenticated pull rate limit.\n' >&2
        exit 1
        ;;
    esac
    ;;
  *' exec -T '*) printf 'stdin %s\n' "$(cat)" >> "$STUB_ENV" ;;
  'version --format '*) printf '%s\n' "${STUB_DOCKER_PLATFORM:-linux/amd64}" ;;
  'ps -aq '*) printf 'c0ffee\n' ;;
esac
if [ -n "${STUB_DOCKER_FAIL:-}" ]; then
  case "$args" in
    *"$STUB_DOCKER_FAIL"*) exit "${STUB_DOCKER_FAIL_STATUS:-1}" ;;
  esac
fi
exit 0
STUB
# curl: the ingress request prints STUB_CURL_CODE as its status code; the
# wait for a listener (no --write-out) exits with STUB_WAIT_STATUS.
cat > "${STUBS}/curl" << 'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$STUB_CALLS"
case " $* " in
  *' --write-out '*)
    printf '%s' "${STUB_CURL_CODE:-200}"
    exit "${STUB_CURL_STATUS:-0}"
    ;;
esac
exit "${STUB_WAIT_STATUS:-0}"
STUB
# openssl: hex1, hex2, ... so that two generated values differ.
cat > "${STUBS}/openssl" << 'STUB'
#!/usr/bin/env bash
n=$(($(cat "$STUB_COUNT" 2> /dev/null || printf 0) + 1))
printf '%s\n' "$n" > "$STUB_COUNT"
printf 'hex%s\n' "$n"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "${STUBS}/sleep"
# bin/testsuite-installer, copied into the scratch root. seed-compose-env
# writes what the real script writes: the variables to SEED_ENV_FILE and a
# .env beside the compose files. `proof-of-life --print-script` is the left
# side of a pipe into `docker compose exec`, and the two start together, so
# it is recorded in the second log to keep the order of the first one fixed.
cat > "${STUBS}/testsuite-installer" << 'STUB'
#!/usr/bin/env bash
if [ "$*" = 'proof-of-life --print-script' ]; then
  printf 'installer %s\n' "$*" >> "$STUB_ENV"
  printf 'echo the proof-of-life script\n'
  exit "${STUB_PRINT_STATUS:-0}"
fi
printf 'installer %s\n' "$*" >> "$STUB_CALLS"
case "${1:-}" in
  seed-compose-env)
    printf 'SECRET=seeded-secret\nAUTH_SECRET=seeded-auth\nACCOUNT_ID_SECRET=seeded-account\nVALKEY_PASSWORD=seeded-valkey\nRABBITMQ_USER=ots\nRABBITMQ_PASS=seeded-rabbit\n' >> "$SEED_ENV_FILE"
    printf 'SECRET=seeded-secret\n' > .env
    ;;
  proof-of-life)
    printf 'proof-of-life POL_CREATE_ACCOUNT=%s POL_EXEC=%s\n' \
      "${POL_CREATE_ACCOUNT-unset}" "${POL_EXEC-unset}" >> "$STUB_ENV"
    exit "${STUB_POL_STATUS:-0}"
    ;;
esac
STUB
chmod +x "${STUBS}"/*

# A scratch root as a job finds the checkout: no .env, no key files, the
# Caddyfile example as committed.
fresh_root() {
  rm -rf "$ROOT"
  mkdir -p "${ROOT}/bin" "${ROOT}/docker/compose" "${ROOT}/etc/examples"
  cp "${REPO_ROOT}/${SIMPLE}" "${ROOT}/docker/compose/"
  cp "${REPO_ROOT}/README.md" "${ROOT}/"
  cp "${REPO_ROOT}/etc/examples/Caddyfile-example" "${ROOT}/etc/examples/"
  cp "${STUBS}/testsuite-installer" "${ROOT}/bin/testsuite-installer"
}

# run <env assignments...> -- <bin/ci compose-smoke arguments...>, in a fresh
# scratch root, as a GitLab job (GITLAB_CI=true) unless an assignment says
# otherwise. ROOT_SETUP, when set, names a function that changes the fresh
# root before the command runs. Sets OUT (stdout and stderr), RC, CALLED and
# ENVS (the two logs).
ROOT_SETUP=""
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  fresh_root
  [ -z "$ROOT_SETUP" ] || "$ROOT_SETUP"
  rm -rf "$SCRATCH"
  mkdir -p "$SCRATCH"
  : > "$CALLS"
  : > "$ENVLOG"
  rm -f "$COUNT"
  OUT="$(env -u CI_PIPELINE_SOURCE -u CI_COMMIT_BRANCH -u SECRET -u VALKEY_PASSWORD -u AUTH_SECRET \
    -u RABBITMQ_USER -u RABBITMQ_PASS -u OTS_IMAGE_TAG -u POL_CREATE_ACCOUNT -u POL_EXEC \
    -u SEED_ENV_FILE -u GITHUB_ENV -u DOCKER_HOST \
    PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_ENV="$ENVLOG" STUB_COUNT="$COUNT" \
    TMPDIR="$SCRATCH" BIN_CI_SMOKE_ROOT="$ROOT" GITLAB_CI=true \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" compose-smoke "$@" 2>&1 < /dev/null)"
  RC=$?
  CALLED="$(cat "$CALLS")"
  ENVS="$(cat "$ENVLOG")"
}

# One job of the workflow as one line of text: continuation lines joined,
# quotes dropped, runs of spaces collapsed.
github_job() { # <job>
  awk -v job="$1" '
    /^  [a-z0-9-]+:$/ { on = ($0 == "  " job ":") }
    on
  ' "$WORKFLOW" | awk '
    {
      line = pending $0
      if (line ~ /\\$/) { sub(/\\$/, "", line); pending = line " "; next }
      pending = ""
      print line
    }
  ' | tr -d "\"'" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}

# The docker commands of one job, one per line, as the stub records them.
# Left out: a command with a shell expansion in it, which the stub records
# with the value in place.
github_docker_commands() { # <job>
  github_job "$1" | tr '|' '\n' | sed -E 's/^ +//; s/ +$//; s/^run: //' | grep '^docker ' | grep -v '\$'
}

count() { printf '%s' "$1" | grep -c ''; }

# Fails for each docker command of the GitHub job that is not among the calls
# of the variant's runs.
assert_runs_github_commands() { # <job> <variant> <minimum> <recorded calls>
  local job="$1" variant="$2" minimum="$3" recorded="$4" commands command found
  commands="$(github_docker_commands "$job")"
  assert_at_least "${job}: docker commands read from the workflow" "$minimum" "$(count "$commands")" "commands"
  while IFS= read -r command; do
    [ -n "$command" ] || continue
    found=missing
    grep -Fxq -- "$command" <<< "$recorded" && found=runs
    assert_eq "${variant} runs the workflow's: ${command}" runs "$found"
  done <<< "$commands"
}

PINNED_TAG="$(sed -nE 's/.*OTS_IMAGE_TAG:-(v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' "${REPO_ROOT}/${SIMPLE}" | head -n 1)"
README_IMAGE="$(sed -nE 's/.*(onetimesecret\/onetimesecret:v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' "${REPO_ROOT}/README.md" | head -n 1)"
assert_matches "the simple stack's compose file pins a release tag" '^v[0-9]+\.[0-9]+\.[0-9]+$' "$PINNED_TAG"
assert_matches "README.md names a release image" '^onetimesecret/onetimesecret:v[0-9.]+$' "$README_IMAGE"

protects "the release workflow checks stable images after publication at the publisher's commit"
release_job="$(awk '/^  verify-published:$/ { on=1; next } /^  [a-z-]+:$/ { on=0 } on' \
  "${REPO_ROOT}/.github/workflows/github-release.yml")"
assert_contains "requires an image tag push" "github.event.workflow_run.event == 'push'" "$release_job"
assert_contains "requires publication to succeed" "github.event.workflow_run.conclusion == 'success'" "$release_job"
assert_contains "excludes prereleases" "!contains(github.event.workflow_run.head_branch, '-')" "$release_job"
assert_contains "runs the reusable workflow" "uses: ./.github/workflows/compose-smoke.yml" "$release_job"
for job in compose-smoke app-boot-pinned docker-run-readme; do
  # shellcheck disable=SC2016 # GitHub expression
  assert_contains "$job uses the published commit" 'ref: ${{ github.event.workflow_run.head_sha }}' "$(github_job "$job")"
done
pin_step="$(awk '/^        id: pin$/ { pin=1 } pin && /^        run: / { body=1; next }
  body && /^          / { sub(/^          /, ""); print; next } body { exit }' "$WORKFLOW")"
check_release_pin() {
  (cd "${2:-$REPO_ROOT}" && PATH="${STUBS}:$PATH" STUB_CALLS="$CALLS" STUB_ENV="$ENVLOG" \
    GITHUB_OUTPUT="$WORK/pin-output" EVENT_NAME=workflow_run RELEASE_TAG="$1" bash -e -c "$pin_step")
}
check_release_pin "$PINNED_TAG" > /dev/null
assert_eq "the published tag matches the quick starts" 0 "$?"
check_release_pin v999.999.999 > /dev/null
assert_eq "an older published default cannot pass the release check" 1 "$?"
legacy="$WORK/legacy"
mkdir -p "$legacy/scripts" "$legacy/docker/compose"
cp "$REPO_ROOT/$SIMPLE" "$legacy/$SIMPLE"
printf 'exit 0\n' > "$legacy/scripts/check-version-pins.sh"
check_release_pin "$PINNED_TAG" "$legacy" > /dev/null
assert_eq "a release checkout without bin/lint still verifies the pin" 0 "$?"
printf 'exit 1\n' > "$legacy/scripts/check-version-pins.sh"
check_release_pin "$PINNED_TAG" "$legacy" > /dev/null
assert_eq "the release branch's own pin check must pass" 1 "$?"

protects "bin/ci compose-smoke: usage errors exit 64, and it changes no checkout outside a GitLab CI job"
run -- simple extra
assert_eq "two arguments exit 64" 64 "$RC"
run --
assert_eq "no argument exits 64" 64 "$RC"
run -- staging
assert_eq "an unknown stack exits 64" 64 "$RC"
assert_contains "the unknown stack is named" "not a stack: staging" "$OUT"
assert_eq "a usage error reaches no docker" "" "$CALLED"
run GITLAB_CI= -- simple
assert_eq "outside GitLab CI exits 1" 1 "$RC"
assert_contains "the refusal says why" "runs only in a GitLab CI job" "$OUT"
assert_eq "the refusal reaches no docker" "" "$CALLED"
refused=untouched
[ -e "${ROOT}/.env" ] && refused=written
assert_eq "the refusal writes no .env" untouched "$refused"

protects "simple: the lint of every combination, the pin check, the bring-up, proof-of-life with the first account, the teardown"
run CI_COMMIT_BRANCH=main CI_PIPELINE_SOURCE=schedule -- simple
simple_ok="$CALLED"
assert_eq "simple with a published pin exits 0" 0 "$RC"
assert_eq "simple runs these commands in this order" "\
docker compose config -q
docker compose -f ${SIMPLE} config -q
docker compose -f ${FULL} config -q
docker compose -f ${SIMPLE} -f docker/compose/docker-compose.mailpit.yml config -q
docker manifest inspect onetimesecret/onetimesecret:${PINNED_TAG}
docker compose -f ${SIMPLE} up -d --wait --wait-timeout 180 --quiet-pull --renew-anon-volumes
installer proof-of-life http://127.0.0.1:3000
docker compose -f ${SIMPLE} down -v" "$CALLED"
assert_eq ".env has the two generated values, for the app's env_file" \
  $'SECRET=hex1\nVALKEY_PASSWORD=hex2' "$(cat "${ROOT}/.env")"
assert_contains "compose interpolates the same two values, and the lint has its RabbitMQ stand-ins" \
  "docker compose -f ${FULL} config -q :: OTS_IMAGE_TAG=unset RABBITMQ_USER=lint SECRET=hex1 VALKEY_PASSWORD=hex2" "$ENVS"
assert_contains "the RabbitMQ stand-ins end with the lint" \
  "docker compose -f ${SIMPLE} up -d --wait --wait-timeout 180 --quiet-pull --renew-anon-volumes :: OTS_IMAGE_TAG=unset RABBITMQ_USER=unset" "$ENVS"
assert_contains "proof-of-life creates the first account through the app container" \
  "proof-of-life POL_CREATE_ACCOUNT=1 POL_EXEC=docker compose -f ${SIMPLE} exec -T app" "$ENVS"
assert_contains "the workflow sets the same POL_EXEC" \
  "POL_EXEC: docker compose -f ${SIMPLE} exec -T app" "$(github_job compose-smoke)"
assert_not_contains "a green run prints no container logs" "logs --no-color" "$CALLED"

protects "develop and merge requests boot the source image even when the release tag is absent"
for branch in develop ''; do
  source=schedule
  [ -n "$branch" ] || source=merge_request_event
  run CI_COMMIT_BRANCH="$branch" CI_PIPELINE_SOURCE="$source" STUB_MANIFEST=missing -- simple
  assert_eq "$source reaches the end of the simple quick start" 0 "$RC"
  assert_not_contains "$source never queries the published tag" "manifest inspect" "$CALLED"
  assert_contains "$source builds the app locally" "--set main.tags=onetimesecret/onetimesecret:ci-fullstack" "$CALLED"
  assert_contains "$source boots the built image" \
    "docker compose -f ${SIMPLE} up -d --wait --wait-timeout 180 --quiet-pull --renew-anon-volumes :: OTS_IMAGE_TAG=ci-fullstack" "$ENVS"
  assert_contains "$source runs proof-of-life" "installer proof-of-life" "$CALLED"
done
run CI_COMMIT_BRANCH=develop STUB_DOCKER_FAIL='buildx bake' -- simple
assert_eq "a failed build fails the job" 1 "$RC"
assert_not_contains "a failed build never falls back to a published image" " up -d" "$CALLED"

protects "main requires a published pin and a working registry"
run CI_COMMIT_BRANCH=main CI_PIPELINE_SOURCE=schedule STUB_MANIFEST=missing -- simple
assert_eq "a missing release fails the main schedule" 1 "$RC"
assert_not_contains "a missing release starts no stack" " up -d" "$CALLED"
run CI_COMMIT_BRANCH=main STUB_MANIFEST=ratelimit -- simple
assert_eq "a registry error fails the job" 1 "$RC"
assert_contains "the registry's answer is printed" "toomanyrequests" "$OUT"
assert_not_contains "a registry error starts no stack" " up -d" "$CALLED"
unpin_simple() {
  sed 's/OTS_IMAGE_TAG:-v[0-9.]*/OTS_IMAGE_TAG:-latest/' "${REPO_ROOT}/${SIMPLE}" > "${ROOT}/${SIMPLE}"
}
ROOT_SETUP=unpin_simple
run CI_COMMIT_BRANCH=main -- simple
ROOT_SETUP=""
assert_eq "a compose file with no release tag as its default exits 1" 1 "$RC"
assert_contains "the missing default is named" "default found in ${SIMPLE}" "$OUT"
assert_not_contains "a compose file with no release tag is not started" " up -d" "$CALLED"

protects "simple: a failed step prints the container logs, removes the stack and fails the command"
run CI_PIPELINE_SOURCE=schedule STUB_DOCKER_FAIL=' up -d' -- simple
simple_failed="$CALLED"
assert_eq "a failed bring-up exits with its status" 1 "$RC"
assert_not_contains "a failed bring-up runs no proof-of-life" "proof-of-life" "$CALLED"
assert_matches "a failed bring-up prints the logs, then removes the stack" \
  "logs --no-color docker compose -f ${SIMPLE} down -v\$" "$(printf '%s' "$CALLED" | tr '\n' ' ' | sed 's/ $//')"
run CI_PIPELINE_SOURCE=schedule STUB_POL_STATUS=1 -- simple
assert_eq "a failed proof-of-life exits 1" 1 "$RC"
assert_contains "a failed proof-of-life prints the logs" "docker compose -f ${SIMPLE} logs --no-color" "$CALLED"
assert_contains "a failed proof-of-life removes the stack" "docker compose -f ${SIMPLE} down -v" "$CALLED"
run CI_PIPELINE_SOURCE=schedule STUB_DOCKER_FAIL=' config -q' -- simple
assert_eq "a compose file that does not lint exits 1" 1 "$RC"
assert_not_contains "a compose file that does not lint is not queried or started" "manifest inspect" "$CALLED"
run CI_PIPELINE_SOURCE=schedule STUB_DOCKER_FAIL=' down -v' -- simple
assert_eq "a failed teardown fails a run that was green" 1 "$RC"
assert_runs_github_commands compose-smoke simple 7 "$(printf '%s\n%s\n' "$simple_ok" "$simple_failed")"

protects "full: the image from source, the proxy, the stack with that image, proof-of-life with the first account, the request through Caddy"
run -- full
full_ok="$CALLED"
assert_eq "full exits 0" 0 "$RC"
assert_eq "full runs these commands in this order" "\
installer seed-compose-env
docker version --format {{.Server.Os}}/{{.Server.Arch}}
docker buildx bake -f docker/bake.hcl main --set *.args.ALLOW_DEV_VERSION=true --set main.tags=onetimesecret/onetimesecret:ci-fullstack
docker compose -f ${FULL} build proxy
docker compose -f ${FULL} up -d --wait --wait-timeout 300 --quiet-pull
docker compose -f ${FULL} exec -T -e POL_CREATE_ACCOUNT=1 app bash -s -- http://127.0.0.1:3000
curl --silent --insecure --output /dev/null --retry 5 --retry-connrefused --retry-delay 2 --max-time 20 --write-out %{http_code} https://localhost/api/v2/status
docker compose -f ${FULL} down -v" "$CALLED"
assert_contains "the stack starts with the image the job built" \
  "docker compose -f ${FULL} up -d --wait --wait-timeout 300 --quiet-pull :: OTS_IMAGE_TAG=ci-fullstack RABBITMQ_USER=ots SECRET=seeded-secret VALKEY_PASSWORD=seeded-valkey AUTH_SECRET=seeded-auth" "$ENVS"
assert_contains "the image tag is set for the bring-up alone, as in the workflow" \
  "docker compose -f ${FULL} down -v :: OTS_IMAGE_TAG=unset" "$ENVS"
assert_contains "on an amd64 daemon the image is built for the platform the workflow builds" \
  "--set main.tags=onetimesecret/onetimesecret:ci-fullstack :: OTS_IMAGE_TAG=unset RABBITMQ_USER=ots SECRET=seeded-secret VALKEY_PASSWORD=seeded-valkey AUTH_SECRET=seeded-auth PLATFORMS=linux/amd64" "$ENVS"
assert_contains "the bake file's own default is that platform" 'default = "linux/amd64"' \
  "$(grep -A1 '^variable "PLATFORMS"' "${REPO_ROOT}/docker/bake.hcl")"
assert_contains "the platform is set for the image build alone" \
  "docker compose -f ${FULL} build proxy :: OTS_IMAGE_TAG=unset RABBITMQ_USER=ots SECRET=seeded-secret VALKEY_PASSWORD=seeded-valkey AUTH_SECRET=seeded-auth PLATFORMS=unset" "$ENVS"
assert_contains "the workflow sets the same tag for its bring-up" "OTS_IMAGE_TAG: ci-fullstack" "$(github_job full-stack-smoke)"
assert_contains "the proxy is built with the seeded variables" \
  "docker compose -f ${FULL} build proxy :: OTS_IMAGE_TAG=unset RABBITMQ_USER=ots SECRET=seeded-secret" "$ENVS"
assert_contains "the script comes from the public command" "installer proof-of-life --print-script" "$ENVS"
assert_contains "the app container receives the proof-of-life script on stdin" "stdin echo the proof-of-life script" "$ENVS"
assert_contains "the workflow makes the same request through Caddy" \
  "$(printf '%s\n' "$CALLED" | grep '^curl ')" "$(github_job full-stack-smoke)"
assert_eq "the file the seeded variables were read from is removed" "" "$(ls -A "$SCRATCH")"

protects "full: the Caddyfile example gets Caddy's internal issuer, in the checkout's copy, and nothing else in it changes"
caddyfile="${ROOT}/etc/examples/Caddyfile-example"
assert_eq "the site's tls directive is the internal issuer" $'\ttls internal' "$(grep $'^\ttls' "$caddyfile")"
assert_not_contains "the ACME issuer is gone" "issuer acme" "$(cat "$caddyfile")"
assert_contains "the committed example has the block the swap replaces" "issuer acme" \
  "$(cat "${REPO_ROOT}/etc/examples/Caddyfile-example")"
assert_eq "every line outside the tls block is unchanged" \
  "$(sed $'/^\ttls {$/,/^\t}$/d' "${REPO_ROOT}/etc/examples/Caddyfile-example")" \
  "$(grep -v $'^\ttls internal$' "$caddyfile")"
reshape_tls_block() {
  sed $'s/^\ttls {$/\ttls  {/' "${REPO_ROOT}/etc/examples/Caddyfile-example" > "${ROOT}/etc/examples/Caddyfile-example"
}
ROOT_SETUP=reshape_tls_block
run -- full
ROOT_SETUP=""
assert_eq "a tls block of another shape exits 1" 1 "$RC"
assert_contains "the failure says where to update the pattern" "update the awk pattern in tools/ci/compose-smoke.sh" "$OUT"
assert_not_contains "a Caddyfile that was not swapped starts no stack" " up -d" "$CALLED"

protects "full: a failed step, a wrong status through Caddy and a failed script print fail the command, with logs and teardown"
run STUB_CURL_CODE=502 -- full
full_failed="$CALLED"
assert_eq "a 502 through Caddy exits 1" 1 "$RC"
assert_contains "the status Caddy returned is printed" "through Caddy returned 502 (want 200)" "$OUT"
assert_contains "a failed ingress check prints the logs" "docker compose -f ${FULL} logs --no-color" "$CALLED"
assert_contains "a failed ingress check removes the stack" "docker compose -f ${FULL} down -v" "$CALLED"
run STUB_CURL_STATUS=35 STUB_CURL_CODE=000 -- full
assert_eq "a request Caddy never answered exits 1" 1 "$RC"
assert_contains "the missing answer is reported as a status" "through Caddy returned 000 (want 200)" "$OUT"
run STUB_DOCKER_FAIL=' exec -T ' -- full
assert_eq "a failed proof-of-life in the container exits 1" 1 "$RC"
assert_not_contains "a failed proof-of-life makes no request through Caddy" "curl " "$CALLED"
run STUB_PRINT_STATUS=1 -- full
assert_eq "a proof-of-life script that could not be printed exits 1" 1 "$RC"
run STUB_DOCKER_FAIL='buildx bake' -- full
assert_eq "a failed image build exits 1" 1 "$RC"
assert_not_contains "a failed image build starts no stack" " up -d" "$CALLED"
run STUB_DOCKER_PLATFORM=linux/arm64 -- full
assert_contains "on an arm64 daemon the image is built for arm64" \
  "--set main.tags=onetimesecret/onetimesecret:ci-fullstack :: OTS_IMAGE_TAG=unset RABBITMQ_USER=ots SECRET=seeded-secret VALKEY_PASSWORD=seeded-valkey AUTH_SECRET=seeded-auth PLATFORMS=linux/arm64" "$ENVS"
assert_runs_github_commands full-stack-smoke full 6 "$(printf '%s\n%s\n' "$full_ok" "$full_failed")"

protects "pinned: the app service from the published image the compose file pins, and proof-of-life without the account step"
run -- pinned
pinned_ok="$CALLED"
assert_eq "pinned exits 0" 0 "$RC"
assert_eq "pinned runs these commands in this order" "\
installer seed-compose-env
docker compose -f ${FULL} up -d --wait --wait-timeout 300 --quiet-pull app
docker compose -f ${FULL} exec -T app bash -s -- http://127.0.0.1:3000
docker compose -f ${FULL} down -v" "$CALLED"
assert_contains "compose resolves the pinned default: no image tag is set" \
  "docker compose -f ${FULL} up -d --wait --wait-timeout 300 --quiet-pull app :: OTS_IMAGE_TAG=unset RABBITMQ_USER=ots SECRET=seeded-secret" "$ENVS"
assert_contains "pinned sends the app container the proof-of-life script too" "stdin echo the proof-of-life script" "$ENVS"
assert_not_contains "pinned builds nothing" " build" "$CALLED"
assert_not_contains "pinned builds no image" "buildx" "$CALLED"
run STUB_DOCKER_FAIL=' up -d' -- pinned
assert_eq "a failed boot of the pinned image exits 1" 1 "$RC"
assert_runs_github_commands app-boot-pinned pinned 4 "$(printf '%s\n%s\n' "$pinned_ok" "$CALLED")"

protects "docker-run: the README's two containers with the image it names, key files a user would keep private, proof-of-life against the published port"
run -- docker-run
run_ok="$CALLED"
assert_eq "docker-run exits 0" 0 "$RC"
assert_eq "docker-run runs these commands in this order" "\
docker network create onetime
docker run -d --name onetime-redis --network onetime redis:trixie redis-server --requirepass hex1
docker run -p 127.0.0.1:3000:3000 -d --network onetime -e REDIS_URL=redis://:hex1@onetime-redis:6379/0 -e SECRET=hex2 -e HOST=localhost:3000 -e AUTH_REQUIRED=false -e SSL=false ${README_IMAGE}
curl --silent --output /dev/null --max-time 5 http://127.0.0.1:3000/api/v2/status
installer proof-of-life http://127.0.0.1:3000" "$CALLED"
# The two commands with expansions, against the workflow's text.
workflow_run="$(github_job docker-run-readme)"
# shellcheck disable=SC2016 # the workflow's own expansions, matched as written
{
  assert_contains "the workflow starts Redis the same way" \
    'docker run -d --name onetime-redis --network onetime redis:trixie redis-server --requirepass $(cat .ots_redis_password)' "$workflow_run"
  assert_contains "the workflow starts the app the same way" \
    'docker run -p 127.0.0.1:3000:3000 -d --network onetime -e REDIS_URL=redis://:$(cat .ots_redis_password)@onetime-redis:6379/0 -e SECRET=$(cat .ots_secret) -e HOST=localhost:3000 -e AUTH_REQUIRED=false -e SSL=false $OTS_IMAGE' "$workflow_run"
}
assert_eq "the key files hold the generated values" "hex1 hex2" \
  "$(cat "${ROOT}/.ots_redis_password") $(cat "${ROOT}/.ots_secret")"
# shellcheck disable=SC2012 # the mode column of two known files
assert_eq "the key files are private" "-rw------- -rw-------" \
  "$(ls -l "${ROOT}/.ots_redis_password" "${ROOT}/.ots_secret" | awk '{ printf "%s%s", sep, substr($1, 1, 10); sep = " " }')"
assert_contains "docker-run gives proof-of-life no account step" "proof-of-life POL_CREATE_ACCOUNT=unset POL_EXEC=unset" "$ENVS"

protects "docker-run: the wait for a listener decides nothing, and a failed proof-of-life prints the container's state and log"
run STUB_WAIT_STATUS=56 -- docker-run
assert_eq "an app that never answered the wait still gets its proof-of-life, whose status decides" 0 "$RC"
assert_contains "the wait reports that it gave up" "gave no answer in 60 attempts" "$OUT"
assert_line_count "the wait asks 60 times" 60 "curl --silent --output /dev/null --max-time 5" "$CALLED"
run STUB_POL_STATUS=1 -- docker-run
assert_eq "a failed proof-of-life exits 1" 1 "$RC"
assert_matches "a failed proof-of-life lists the containers, finds the app's and prints its log" \
  "docker ps -a docker ps -aq --filter ancestor=${README_IMAGE} docker logs c0ffee\$" \
  "$(printf '%s' "$CALLED" | tr '\n' ' ' | sed 's/ $//')"
assert_runs_github_commands docker-run-readme docker-run 2 "$(printf '%s\n%s\n' "$run_ok" "$CALLED")"
run STUB_DOCKER_FAIL='network create' -- docker-run
assert_eq "a failed README step exits 1" 1 "$RC"
assert_not_contains "a failed README step starts no container" "docker run" "$CALLED"
untag_readme() {
  grep -v 'onetimesecret/onetimesecret:v' "${REPO_ROOT}/README.md" > "${ROOT}/README.md"
}
ROOT_SETUP=untag_readme
run -- docker-run
ROOT_SETUP=""
assert_eq "a README that names no release image exits 1" 1 "$RC"
assert_contains "the missing image is named" "could not find a pinned onetimesecret/onetimesecret:vX.Y.Z tag in README.md" "$OUT"
assert_not_contains "a README that names no release image starts nothing" "docker run" "$CALLED"

finish

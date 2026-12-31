#!/usr/bin/env bash
#
# tools/ci/tests/services-test.sh
#
# Which compose files `bin/ci services up` reads, against a `docker` stub on
# PATH.
#
# WHAT THIS PROTECTS
#
# Mailpit is defined in compose.e2e.yml, not in compose.test.yml. A browser
# suite that asks for it needs both files in one compose call, the call
# e2e-full-auth.yml makes. With compose.test.yml alone compose answers that
# there is no such service and the job stops before it tests anything. A
# lane job asks for none of the second file's services and must keep the
# single file: that is the call tests/lanes/run makes, and the two must
# address the same project the same way. When a bring-up fails, the state and
# logs that are printed must come from the same files, or the service that
# failed is the one missing from the report.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
TEST_FILE="${REPO_ROOT}/compose.test.yml"
E2E_FILE="${REPO_ROOT}/compose.e2e.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# docker: `info` answers; `compose ... up` exits with STUB_UP_STATUS; every
# call but `info` is logged.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
[ "${1:-}" = info ] && exit 0
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
[ -z "${OTS_TEST_VALKEY_IMAGE:-}" ] || printf 'image given: %s\n' "$OTS_TEST_VALKEY_IMAGE" >> "$STUB_CALLS"
case " $* " in *" valkey-cli "*) printf 'redis_version:7.2.4\r\nvalkey_version:%s\r\n' "${STUB_VALKEY:-}" ;; esac
case " $* " in *" up "*) exit "${STUB_UP_STATUS:-0}" ;; esac
exit 0
STUB
chmod +x "${STUBS}/docker"

# run <env assignments...> -- <bin/ci arguments...>: sets OUT, RC and CALLED.
# BIN_CI_OUT_DIR keeps the service log of a failed bring-up out of the
# checkout this suite runs from.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI -u DOCKER_HOST PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" \
    BIN_CI_OUT_DIR="${WORK}/out" ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

protects "the service names this suite uses are in the files it expects"
# If Mailpit moved into compose.test.yml, or valkey into compose.e2e.yml, the
# cases below would test nothing.
services_of() { awk '/^[^ #]/ { on = ($0 == "services:") } on && /^  [a-z0-9_-]+:/ { sub(/^  /, ""); sub(/:.*/, ""); print }' "$1"; }
assert_eq "compose.e2e.yml defines mailpit and nothing else" "mailpit" "$(services_of "$E2E_FILE")"
assert_eq "compose.test.yml defines the lane services" "valkey
postgres
rabbitmq" "$(services_of "$TEST_FILE")"

protects "a call for compose.test.yml's services reads that file alone"
run -- services up valkey rabbitmq
assert_eq "services up valkey rabbitmq exits 0" 0 "$RC"
assert_eq "one file for the bring-up and for the state it prints" "\
docker compose -f ${TEST_FILE} up --wait -d valkey rabbitmq
docker compose -f ${TEST_FILE} ps" "$CALLED"

protects "a call that names a compose.e2e.yml service reads both files"
run -- services up valkey mailpit rabbitmq
assert_eq "services up valkey mailpit rabbitmq exits 0" 0 "$RC"
assert_eq "both files, compose.test.yml first, for the bring-up and for the state" "\
docker compose -f ${TEST_FILE} -f ${E2E_FILE} up --wait -d valkey mailpit rabbitmq
docker compose -f ${TEST_FILE} -f ${E2E_FILE} ps" "$CALLED"
run -- services up mailpit
assert_contains "mailpit alone still reads compose.test.yml first" \
  "docker compose -f ${TEST_FILE} -f ${E2E_FILE} up --wait -d mailpit" "$CALLED"

protects "a name that only looks like a compose.e2e.yml service does not add the file"
run -- services up mailpit-ui
assert_contains "mailpit-ui is not mailpit" \
  "docker compose -f ${TEST_FILE} up --wait -d mailpit-ui" "$CALLED"

protects "VALKEY_LINE starts that line of docker/valkey-versions.conf, and only a server that reports its version passes"
image="$(bash "$BIN_CI" valkey-image 9.2)"
assert_matches "bin/ci valkey-image prints a Debian image by digest" \
  '^ghcr\.io/valkey-io/valkey:9\.2\.[0-9]+-trixie@sha256:[0-9a-f]{64}$' "$image"
version="${image#*:}"
version="${version%%-*}"
run VALKEY_LINE=9.2 STUB_VALKEY="$version" -- services up valkey
assert_eq "the listed version passes" 0 "$RC"
assert_contains "compose gets the image of the line" "image given: ${image}" "$CALLED"
assert_eq "the version and the image are kept" "valkey_version=${version}
image=${image}" "$(cat "${WORK}/out/valkey-version.txt")"
run VALKEY_LINE=9.2 STUB_VALKEY=8.1.3 -- services up valkey
assert_eq "another version exits 1" 1 "$RC"
assert_contains "the failure names both versions" "Valkey 8.1.3 runs, and VALKEY_LINE=9.2 names ${version}" "$OUT"
run VALKEY_LINE=7.7 -- services up valkey
assert_eq "a line that is not in the list exits 1" 1 "$RC"
assert_eq "and starts nothing" "" "$CALLED"

protects "a failed bring-up reports the services of the same files"
run STUB_UP_STATUS=1 -- services up valkey mailpit
assert_eq "a failed bring-up exits 1" 1 "$RC"
assert_contains "the failure names the services" "compose did not bring up: valkey mailpit" "$OUT"
assert_contains "the state comes from both files" \
  "docker compose -f ${TEST_FILE} -f ${E2E_FILE} ps -a" "$CALLED"
assert_contains "the logs come from both files" \
  "docker compose -f ${TEST_FILE} -f ${E2E_FILE} logs --no-color --timestamps" "$CALLED"
run STUB_UP_STATUS=1 -- services up valkey
assert_contains "without a compose.e2e.yml service the logs come from compose.test.yml" \
  "docker compose -f ${TEST_FILE} logs --no-color --timestamps" "$CALLED"
assert_not_contains "and compose.e2e.yml is not read" "$E2E_FILE" "$CALLED"

finish

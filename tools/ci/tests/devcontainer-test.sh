#!/usr/bin/env bash
#
# tools/ci/tests/devcontainer-test.sh
#
# bin/ci devcontainer against stand-ins for everything it calls: `id`,
# `curl`, `sha256sum`, `npm`, `groupadd`, `useradd`, `usermod`, `stat`,
# `chown`, `setpriv`, `docker` and `devcontainer` stubs on PATH.
#
# WHAT THIS PROTECTS
#
# The devcontainer job passes when the documented test lane passes inside a
# devcontainer built the way an editor builds it. Three things decide whether
# it tests that:
#
#   - build, up and exec, in that order, each failing the job. `up` is where
#     postCreateCommand, bin/setup, runs.
#   - The lane's commands are the runCmd of the workflow's devcontainers/ci
#     step, under `set -e`: the redis-server on the test port, bin/setup
#     --test with LANES_NO_AUTOSTART=1, and the fast RSpec suite.
#   - The CLI runs as a user that is not root. Called by root, the CLI
#     leaves the container user's id alone, and that user then works in a
#     checkout it does not own.
#
# The CLI is a tarball from the npm registry. It is installed only after its
# checksum matches the one in the command.
#
# Every mutating command is a stub here: the real ones would create a user
# and change the owner of this checkout.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
COMMAND="${REPO_ROOT}/tools/ci/devcontainer.sh"
WORKFLOW="${REPO_ROOT}/.github/workflows/devcontainer-ci.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
ENVLOG="${WORK}/env.log"
SCRATCH="${WORK}/tmp"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# One recorder behind most stubs. A newline inside an argument is recorded as
# \n, so that a call is one line. The call that contains STUB_FAIL exits with
# STUB_FAIL_STATUS.
cat > "${STUBS}/recorder" << 'STUB'
#!/usr/bin/env bash
line="$STUB_NAME"
for arg in "$@"; do
  line="${line} ${arg//$'\n'/\\n}"
done
printf '%s\n' "$line" >> "$STUB_CALLS"
case "$STUB_NAME" in
  devcontainer | docker)
    printf '%s :: as=%s HOME=%s DOCKER_BUILDKIT=%s COMPOSE_DOCKER_CLI_BUILD=%s\n' "$line" \
      "${STUB_AS-root}" "${HOME-unset}" "${DOCKER_BUILDKIT-unset}" "${COMPOSE_DOCKER_CLI_BUILD-unset}" >> "$STUB_ENV"
    ;;
esac
if [ -n "${STUB_FAIL:-}" ]; then
  case "$line" in
    *"$STUB_FAIL"*) exit "${STUB_FAIL_STATUS:-1}" ;;
  esac
fi
case "$line" in
  'id -u') printf '%s\n' "${STUB_UID:-0}" ;;
  'stat -c %G '*) printf 'docker\n' ;;
  'devcontainer --version') printf '0.0.0-stub\n' ;;
  'sha256sum -c -') printf 'checked: %s\n' "$(cat)" >> "$STUB_ENV" ;;
esac
exit 0
STUB
for name in id npm groupadd useradd usermod stat chown docker devcontainer sha256sum; do
  printf '#!/usr/bin/env bash\nSTUB_NAME=%s exec bash %q "$@"\n' "$name" "${STUBS}/recorder" > "${STUBS}/${name}"
done
# curl: writes the file it is asked for.
cat > "${STUBS}/curl" << 'STUB'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$STUB_CALLS"
while [ "$#" -gt 0 ]; do
  [ "$1" = -o ] && printf 'tarball\n' > "$2"
  shift
done
STUB
# setpriv: records the user it switches to, marks what it runs, and runs it.
cat > "${STUBS}/setpriv" << 'STUB'
#!/usr/bin/env bash
options=""
while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
  options="${options} $1"
  shift
done
shift
printf 'setpriv%s\n' "$options" >> "$STUB_CALLS"
STUB_AS="${options# }" exec "$@"
STUB
chmod +x "${STUBS}"/*

run() { # <env assignments...> -- <bin/ci devcontainer arguments...>
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  rm -rf "$SCRATCH"
  mkdir -p "$SCRATCH"
  : > "$CALLS"
  : > "$ENVLOG"
  OUT="$(env -u DOCKER_BUILDKIT -u COMPOSE_DOCKER_CLI_BUILD -u DOCKER_HOST \
    PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_ENV="$ENVLOG" TMPDIR="$SCRATCH" GITLAB_CI=true \
    ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" devcontainer "$@" 2>&1 < /dev/null)"
  RC=$?
  # The directory the tarball is downloaded to has a new name each run.
  CALLED="$(sed -E "s|${SCRATCH}/[^/ ]+|<tmp>|g" "$CALLS")"
  ENVS="$(sed -E "s|${SCRATCH}/[^/ ]+|<tmp>|g" "$ENVLOG")"
}

only() { # <sed-expression> <file>: the one value it extracts, or nothing
  local values
  values="$(sed -nE "$1" "$2")"
  [ "$(printf '%s' "$values" | grep -c '')" -eq 1 ] && printf '%s' "$values"
}
CLI_VERSION="$(only 's/^CLI_VERSION=(.+)$/\1/p' "$COMMAND")"
CLI_SHA256="$(only 's/^CLI_SHA256=(.+)$/\1/p' "$COMMAND")"
# The runCmd block of the workflow's devcontainers/ci step, lines joined
# with \n as the recorder writes them.
github_run_cmd() {
  awk '
    /^          runCmd: \|$/ { on = 1; next }
    on && /^            / { sub(/^            /, ""); printf "%s%s", sep, $0; sep = "\\n"; next }
    on { exit }
  ' "$WORKFLOW"
}
AS_USER="setpriv --reuid devcontainer-ci --regid devcontainer-ci --init-groups"
USER_ENV="as=--reuid devcontainer-ci --regid devcontainer-ci --init-groups HOME=/home/devcontainer-ci DOCKER_BUILDKIT=1 COMPOSE_DOCKER_CLI_BUILD=1"

protects "bin/ci devcontainer: usage errors exit 64, and it changes nothing outside a GitLab CI job or without root"
run -- now
assert_eq "an argument exits 64" 64 "$RC"
assert_eq "a usage error runs nothing" "" "$CALLED"
run GITLAB_CI= --
assert_eq "outside GitLab CI exits 1" 1 "$RC"
assert_contains "the refusal says why" "runs only in a GitLab CI job" "$OUT"
assert_eq "the refusal runs nothing" "" "$CALLED"
run STUB_UID=1000 --
assert_eq "a user other than root exits 1" 1 "$RC"
assert_contains "the refusal names root" "needs root" "$OUT"
assert_eq "without root nothing but the id check runs" "id -u" "$CALLED"

protects "one CLI version, installed after its checksum matched"
assert_matches "the CLI version is one release of the 0.x line the action installs" '^0\.[0-9]+\.[0-9]+$' "$CLI_VERSION"
assert_matches "the checksum is a SHA-256" '^[0-9a-f]{64}$' "$CLI_SHA256"
run --
assert_eq "a green run exits 0" 0 "$RC"
assert_eq "the tarball is downloaded, checked, then installed" "\
curl -fsSL https://registry.npmjs.org/@devcontainers/cli/-/cli-${CLI_VERSION}.tgz -o <tmp>/cli.tgz
sha256sum -c -
npm install -g --silent <tmp>/cli.tgz
devcontainer --version" "$(printf '%s\n' "$CALLED" | sed -n '2,5p')"
assert_contains "the checksum checked is the command's, for the downloaded file" \
  "checked: ${CLI_SHA256}  <tmp>/cli.tgz" "$ENVS"
assert_eq "the downloaded tarball is removed" "" "$(ls -A "$SCRATCH")"
run STUB_FAIL='sha256sum -c -' --
assert_eq "a tarball with another checksum fails the command" 1 "$RC"
assert_not_contains "a tarball with another checksum is not installed" "npm install" "$CALLED"
assert_not_contains "a tarball with another checksum runs no CLI" "devcontainer --version" "$CALLED"
assert_not_contains "a tarball with another checksum creates no user" "useradd" "$CALLED"

protects "the CLI runs as a user with GitHub's runner id, which owns the checkout and reaches the daemon"
run --
assert_eq "the user is created, joins the socket's group and gets the checkout" "\
groupadd --gid 1001 devcontainer-ci
useradd --uid 1001 --gid 1001 --create-home --shell /bin/bash devcontainer-ci
stat -c %G /var/run/docker.sock
usermod --append --groups docker devcontainer-ci
chown -R devcontainer-ci:devcontainer-ci ${REPO_ROOT}
${AS_USER}
docker info" "$(printf '%s\n' "$CALLED" | sed -n '6,12p')"
assert_contains "the daemon is asked as that user" "docker info :: ${USER_ENV}" "$ENVS"
run STUB_FAIL='docker info' --
assert_eq "a user that cannot reach the daemon fails the command" 1 "$RC"
assert_contains "the failure names the user and the socket" \
  "devcontainer-ci cannot reach the Docker daemon at /var/run/docker.sock" "$OUT"
assert_not_contains "nothing is built without the daemon" "devcontainer build" "$CALLED"

protects "build, up, then the workflow's test lane, each as that user and each failing the job"
run --
assert_eq "the three CLI commands, in order" "\
${AS_USER}
devcontainer build --workspace-folder ${REPO_ROOT}
${AS_USER}
devcontainer up --workspace-folder ${REPO_ROOT}
${AS_USER}
devcontainer exec --workspace-folder ${REPO_ROOT} bash -c set -e\\n$(github_run_cmd)" \
  "$(printf '%s\n' "$CALLED" | sed -n '13,$p')"
assert_eq "the workflow's lane: the test datastore, the test setup, the fast suite" \
  "redis-server --port 2163 --bind 127.0.0.1 --daemonize yes --save '' --appendonly no\\nLANES_NO_AUTOSTART=1 bin/setup --test\\npnpm run test:rspec:fast" \
  "$(github_run_cmd)"
for subcommand in build up exec; do
  assert_contains "devcontainer ${subcommand} runs as the user, with the action's build variables" \
    "devcontainer ${subcommand} --workspace-folder ${REPO_ROOT}" \
    "$(printf '%s\n' "$ENVS" | grep -F ":: ${USER_ENV}")"
done
run STUB_FAIL='devcontainer build' --
assert_eq "a failed build fails the command" 1 "$RC"
assert_not_contains "a failed build starts no container" "devcontainer up" "$CALLED"
run STUB_FAIL='devcontainer up' STUB_FAIL_STATUS=2 --
assert_eq "a failed up (a failed bin/setup) fails the command with its status" 2 "$RC"
assert_not_contains "a failed up runs no lane" "devcontainer exec" "$CALLED"
run STUB_FAIL='devcontainer exec' STUB_FAIL_STATUS=3 --
assert_eq "a failed lane fails the command with its status" 3 "$RC"

finish

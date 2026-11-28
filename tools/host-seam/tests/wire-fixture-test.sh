#!/usr/bin/env bash
#
# tools/host-seam/tests/wire-fixture-test.sh
#
# bin/host-seam wire-fixture against stand-ins: `docker` and `python3` stubs
# on PATH. No daemon, no Caddy, no network.
#
# WHAT THIS PROTECTS
#
# The host-proxy-wire CI job is one command, and its verdict is the exit
# status of proxy-wire.py, whose output is piped into the evidence file. A
# pipe that hides that status would leave the job green when Caddy passes a
# poisoned forwarded-host header upstream. The Caddy under test must be the
# pinned image, addressed by its digest in every docker call: a call by tag
# alone would run whatever that tag names on the day. And the three evidence
# files are what the job keeps as artifacts.
#
# The command writes under tmp/ of the tree it is in, so the suite runs a
# copy of it in a scratch tree.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
TREE="${WORK}/tree"
STUBS="${WORK}/stubs"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS" "${TREE}/bin" "${TREE}/tools/host-seam"
cp "${REPO_ROOT}/bin/host-seam" "${TREE}/bin/host-seam"
cp "${REPO_ROOT}/tools/host-seam/host-seam.sh" "${REPO_ROOT}/tools/host-seam/wire-fixture.sh" \
  "${REPO_ROOT}/tools/host-seam/proxy-wire.py" "${TREE}/tools/host-seam/"
OUT_DIR="${TREE}/tmp/host-proxy-wire"

printf '%s\n' "$ASSERT_SUITE"

# docker: records every call. `pull` exits STUB_PULL_STATUS, `create` prints
# a container id, and `cp` writes a stand-in caddy that reports a version.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$STUB_CALLS"
case "$1" in
  pull) exit "${STUB_PULL_STATUS:-0}" ;;
  image) printf '["caddy@sha256:feed"]\n' ;;
  create) printf 'c0ffee\n' ;;
  cp)
    printf '#!/usr/bin/env bash\necho "v0.0.0-stub h1:stand-in"\n' > "$3"
    ;;
esac
exit 0
STUB
# python3: records its arguments, prints two result lines, and exits
# STUB_CHECK_STATUS.
cat > "${STUBS}/python3" << 'STUB'
#!/usr/bin/env bash
printf 'python3 %s\n' "$*" >> "$STUB_CALLS"
printf '%s\n' '{"case": "control", "verdict": "PASS"}' '{"case": "all-carriers", "verdict": "PASS"}'
exit "${STUB_CHECK_STATUS:-0}"
STUB
chmod +x "${STUBS}"/*

# run <env assignments...> -- <arguments...>: the scratch tree's
# bin/host-seam wire-fixture with the stubs first on PATH. Sets OUT (stdout
# and stderr), RC and CALLED.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  rm -rf "${TREE}/tmp"
  : > "$CALLS"
  OUT="$(env PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" ${assignments[@]+"${assignments[@]}"} \
    bash "${TREE}/bin/host-seam" wire-fixture "$@" 2>&1)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

image="$(sed -n "s/^CADDY_IMAGE='\\(.*\\)'\$/\\1/p" "${REPO_ROOT}/tools/host-seam/wire-fixture.sh")"
digest="${image##*@}"

protects "the Caddy under test is one image: a release tag for the reader and a digest that decides"
assert_matches "CADDY_IMAGE is caddy:<x.y.z>@sha256:<digest>" '^caddy:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$' "$image"

protects "bin/host-seam wire-fixture: dispatch and arguments"
assert_contains "bin/host-seam --help lists wire-fixture" "bin/host-seam wire-fixture" \
  "$(bash "${TREE}/bin/host-seam" --help)"
run -- --help
assert_eq "--help exits 0" 0 "$RC"
assert_eq "--help pulls and runs nothing" "" "$CALLED"
run -- staging
assert_eq "an argument exits 2" 2 "$RC"
assert_eq "an argument pulls and runs nothing" "" "$CALLED"

protects "the binary comes out of the pinned image, addressed by digest in every docker call"
run --
assert_eq "a passing check exits 0" 0 "$RC"
assert_eq "the pull names the pinned image, first" "docker pull ${image}" "$(printf '%s\n' "$CALLED" | head -n 1)"
assert_contains "the digest file is read from the image by digest" \
  "docker image inspect caddy@${digest} --format {{json .RepoDigests}}" "$CALLED"
assert_contains "the container is created from the image by digest" "docker create caddy@${digest}" "$CALLED"
# cp and rm name the container, not the image.
assert_eq "every docker call that names the image carries the digest" "" \
  "$(printf '%s\n' "$CALLED" | grep '^docker ' | grep -vE '^docker (cp|rm) ' | grep -vF "@${digest}" || true)"
assert_contains "the binary is copied out of that container" \
  "docker cp c0ffee:/usr/bin/caddy ${OUT_DIR}/caddy" "$CALLED"
assert_contains "the container is removed" "docker rm -f c0ffee" "$CALLED"

protects "the check is proxy-wire.py's fixture mode with that binary, and the job's three evidence files exist"
assert_contains "proxy-wire.py runs the fixture with the copied binary" \
  "python3 ${TREE}/tools/host-seam/proxy-wire.py fixture --caddy ${OUT_DIR}/caddy" "$CALLED"
assert_eq "results.jsonl is the check's output" \
  '{"case": "control", "verdict": "PASS"}
{"case": "all-carriers", "verdict": "PASS"}' "$(cat "${OUT_DIR}/results.jsonl")"
assert_contains "the results are in the log as well" '{"case": "all-carriers", "verdict": "PASS"}' "$OUT"
assert_eq "version.txt is what the binary reports" "v0.0.0-stub h1:stand-in" "$(cat "${OUT_DIR}/version.txt")"
assert_eq "image-digest.json is the image's repository digests" '["caddy@sha256:feed"]' \
  "$(cat "${OUT_DIR}/image-digest.json")"

protects "the check's exit status is the command's, through the pipe into results.jsonl"
run STUB_CHECK_STATUS=1 --
assert_eq "a failed case (1) exits 1" 1 "$RC"
assert_eq "a failed run keeps its results" 2 "$(grep -c '' "${OUT_DIR}/results.jsonl")"
run STUB_CHECK_STATUS=2 --
assert_eq "an inconclusive run (2) exits 2" 2 "$RC"

protects "an image that cannot be pulled fails the command before anything runs"
run STUB_PULL_STATUS=1 --
assert_eq "a failed pull exits non-zero" 1 "$RC"
assert_not_contains "no container is created" "docker create" "$CALLED"
assert_not_contains "the check does not run" "python3" "$CALLED"

finish

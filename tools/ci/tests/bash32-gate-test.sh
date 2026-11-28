#!/usr/bin/env bash
#
# tools/ci/tests/bash32-gate-test.sh
#
# bin/ci bash32-gate against a `docker` stub that records the image, the
# mount and the scripts it is given, and runs the script meant for the
# container with a stand-in `bash`.
#
# WHAT THIS PROTECTS
#
# The gate is the bash-32-gate job of .github/workflows/installer.yml: the
# setup entry points and the install harness must parse under the bash that
# macOS ships. It tests what it is given. An image of a newer bash parses
# everything and passes, and a script left out of the list is never parsed,
# so the image and the list must be the workflow's. Inside the container the
# first script that does not parse has to fail the command.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
WORKFLOW="${REPO_ROOT}/.github/workflows/installer.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
INNER="${WORK}/inner"
CALLS="${WORK}/calls.log"
mkdir -p "$STUBS" "$INNER"

printf '%s\n' "$ASSERT_SUITE"

# docker: records the options, the image and each script, then runs the
# container's script with the stand-in bash below first on PATH.
cat > "${STUBS}/docker" << 'STUB'
#!/usr/bin/env bash
[ "${1:-}" = run ] || { printf 'unexpected docker %s\n' "$*" >> "$STUB_CALLS"; exit 2; }
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --rm | -i) printf 'option %s\n' "$1" >> "$STUB_CALLS"; shift ;;
    -v | -w) printf 'option %s %s\n' "$1" "$2" >> "$STUB_CALLS"; shift 2 ;;
    *) break ;;
  esac
done
printf 'image %s\n' "$1" >> "$STUB_CALLS"
shift
if [ "$1" != sh ] || [ "$2" != -c ]; then
  printf 'unexpected command %s\n' "$*" >> "$STUB_CALLS"
  exit 2
fi
script="$3"
shift 4
printf 'script %s\n' "$@" >> "$STUB_CALLS"
PATH="${STUB_INNER}:${PATH}" sh -c "$script" sh "$@"
STUB
# bash, as the container's script calls it: `bash -n <script>` fails for
# STUB_UNPARSEABLE.
cat > "${INNER}/bash" << 'STUB'
#!/bin/sh
printf 'bash %s\n' "$*" >> "$STUB_CALLS"
[ "$2" != "${STUB_UNPARSEABLE:-}" ]
STUB
chmod +x "${STUBS}/docker" "${INNER}/bash"

run() { # <env assignments...> -- <bin/ci bash32-gate arguments...>
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$CALLS"
  OUT="$(env -u GITLAB_CI PATH="${STUBS}:${PATH}" STUB_CALLS="$CALLS" STUB_INNER="$INNER" \
    ${assignments[@]+"${assignments[@]}"} "$BASH" "$BIN_CI" bash32-gate "$@" 2>&1 < /dev/null)"
  RC=$?
  CALLED="$(cat "$CALLS")"
}

# The image of the workflow's `docker run`, and the scripts of its loop.
github_image() {
  # shellcheck disable=SC2016 # $PWD is the workflow's text, matched as written
  sed -nE 's|^ *docker run --rm -i -v "\$PWD:/src" -w /src ([^ ]+) sh -c .*|\1|p' "$WORKFLOW"
}
github_scripts() {
  awk '
    /for f in / { on = 1 }
    on {
      line = $0
      sub(/^ *for f in /, "", line)
      sub(/; do$/, "", line)
      sub(/\\$/, "", line)
      n = split(line, names, " ")
      for (i = 1; i <= n; i++) print names[i]
    }
    on && /; do$/ { exit }
  ' "$WORKFLOW"
}

protects "bin/ci bash32-gate: the workflow's image, the checkout mounted, the workflow's scripts"
run -- now
assert_eq "an argument exits 64" 64 "$RC"
assert_eq "a usage error starts no container" "" "$CALLED"
run --
assert_eq "scripts that all parse exit 0" 0 "$RC"
assert_contains "the run is reported" "all scripts parse under bash 3.2" "$OUT"
image="$(github_image)"
assert_eq "the workflow parses under bash 3.2" "bash:3.2" "$image"
assert_eq "the gate uses the workflow's image" "image ${image}" "$(printf '%s\n' "$CALLED" | grep '^image ')"
assert_eq "the container gets the checkout at /src and works there" "\
option --rm
option -i
option -v ${REPO_ROOT}:/src
option -w /src" "$(printf '%s\n' "$CALLED" | grep '^option ')"
scripts="$(github_scripts)"
assert_at_least "scripts read from the workflow" 10 "$(printf '%s' "$scripts" | grep -c '')" "scripts"
assert_eq "the gate is given the workflow's scripts, in its order" "$scripts" \
  "$(printf '%s\n' "$CALLED" | sed -n 's/^script //p')"
assert_eq "each of them is parsed, with bash -n" "$(printf '%s\n' "$scripts" | sed 's/^/bash -n /')" \
  "$(printf '%s\n' "$CALLED" | grep '^bash ')"
while IFS= read -r script; do
  exists=missing
  [ -f "${REPO_ROOT}/${script}" ] && exists=present
  assert_eq "${script} is a file in the checkout" present "$exists"
done <<< "$scripts"

protects "the first script that does not parse fails the gate"
run STUB_UNPARSEABLE=tools/setup/lib.sh --
assert_eq "a script that does not parse fails the command" 1 "$RC"
assert_eq "nothing is parsed after it" "bash -n tools/setup/lib.sh" "$(printf '%s\n' "$CALLED" | grep '^bash ' | tail -n 1)"
assert_not_contains "a failed gate does not report success" "all scripts parse" "$OUT"

finish

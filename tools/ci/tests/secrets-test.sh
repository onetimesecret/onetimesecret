#!/usr/bin/env bash
#
# tools/ci/tests/secrets-test.sh
#
# `bin/ci secrets <env file>`, with the real openssl and with an `openssl`
# stub on PATH for the generator's failures.
#
# WHAT THIS PROTECTS
#
# The application refuses to boot in production mode without SECRET, and in
# full auth mode without AUTH_SECRET, so a name missing from the file fails a
# browser suite at boot. A name the GitHub generate-test-secrets action
# exports and this command does not would leave the two hosts booting
# different configurations. The values must stay out of the job log: that is
# the one thing this command does differently from the action, and a job log
# is public where an env file inside the job is not. Six equal values, or
# empty ones, would still boot: the checks on length and on difference are
# what turn a broken generator into a failure.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
ACTION="${REPO_ROOT}/.github/actions/generate-test-secrets/action.yml"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUBS="${WORK}/stubs"
mkdir -p "$STUBS"

printf '%s\n' "$ASSERT_SUITE"

# run <env assignments...> -- <bin/ci arguments...>: sets OUT and RC.
run() {
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  OUT="$(env -u GITLAB_CI ${assignments[@]+"${assignments[@]}"} bash "$BIN_CI" "$@" 2>&1)"
  RC=$?
}

protects "usage errors exit 64 and write nothing"
run -- secrets
assert_eq "secrets without a file exits 64" 64 "$RC"
run -- secrets "${WORK}/a.env" "${WORK}/b.env"
assert_eq "secrets with two files exits 64" 64 "$RC"
run -- secrets --print
assert_eq "secrets refuses a flag as the file" 64 "$RC"
exists() { [ -e "$1" ] && echo true || echo false; }
assert_eq "no file was written" "false false" "$(exists "${WORK}/a.env") $(exists "${WORK}/b.env")"

protects "the file gets the names the GitHub action exports, each a different 64-character hex value"
file="${WORK}/dir/e2e.env"
run -- secrets "$file"
assert_eq "secrets exits 0" 0 "$RC"
# The action's export lines: `echo "NAME=${NAME}" >> $GITHUB_ENV`.
# shellcheck disable=SC2016 # the pattern matches those lines as written
action_names="$(sed -nE 's/^ +echo "([A-Z_0-9]+)=\$\{[A-Z_0-9]+\}" >> \$GITHUB_ENV$/\1/p' "$ACTION")"
assert_at_least "export lines found in the action" 6 "$(printf '%s' "$action_names" | grep -c '')" "names"
assert_eq "the names in the file are the action's, in its order" "$action_names" "$(cut -d= -f1 "$file")"
assert_eq "every value is 64 lowercase hex characters" "" "$(grep -Ev '^[A-Z0-9_]+=[0-9a-f]{64}$' "$file" || true)"
assert_eq "the six values differ" 6 "$(cut -d= -f2 "$file" | sort -u | grep -c '')"

protects "the values stay out of the output"
leaked=""
while IFS='=' read -r name value; do
  case "$OUT" in *"$value"*) leaked="${leaked} ${name}" ;; esac
done < "$file"
assert_eq "no value is in what the command printed" "" "$leaked"
assert_contains "the names are printed" "SESSION_SECRET AUTH_SECRET ARGON2_SECRET FEDERATION_SECRET IDENTIFIER_SECRET SECRET" "$OUT"
# shellcheck disable=SC2012 # the mode column of one known file
assert_eq "the file is readable by its owner only" "-rw-------" "$(ls -l "$file" | awk '{ print substr($1, 1, 10) }')"

protects "a second call appends: one env file for one job, written by more than one command"
printf 'RACK_ENV=production\n' > "${WORK}/append.env"
run -- secrets "${WORK}/append.env"
assert_eq "the line that was there is kept, and six follow" "RACK_ENV
SESSION_SECRET
AUTH_SECRET
ARGON2_SECRET
FEDERATION_SECRET
IDENTIFIER_SECRET
SECRET" "$(cut -d= -f1 "${WORK}/append.env")"

protects "a generator that fails, or repeats itself, fails the command and writes nothing"
printf '#!/usr/bin/env bash\nexit 1\n' > "${STUBS}/openssl"
chmod +x "${STUBS}/openssl"
run PATH="${STUBS}:${PATH}" -- secrets "${WORK}/failed.env"
assert_eq "a failing openssl exits 1" 1 "$RC"
assert_eq "a failing openssl leaves no file" false "$(exists "${WORK}/failed.env")"
printf '#!/usr/bin/env bash\necho abc\n' > "${STUBS}/openssl"
run PATH="${STUBS}:${PATH}" -- secrets "${WORK}/short.env"
assert_eq "a short value exits 1" 1 "$RC"
assert_contains "a short value is reported by its length" "gave 3 characters for SESSION_SECRET, not 64" "$OUT"
printf '#!/usr/bin/env bash\nprintf "%%064d\\n" 0\n' > "${STUBS}/openssl"
run PATH="${STUBS}:${PATH}" -- secrets "${WORK}/same.env"
assert_eq "six equal values exit 1" 1 "$RC"
assert_contains "six equal values are reported" "not all different" "$OUT"
assert_eq "six equal values leave no file" false "$(exists "${WORK}/same.env")"

finish

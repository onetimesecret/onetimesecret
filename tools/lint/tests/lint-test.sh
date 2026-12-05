#!/usr/bin/env bash
#
# tools/lint/tests/lint-test.sh
#
# bin/lint's command surface, and the checks run against scratch checkouts.
# The checks also run over the real tree in CI (shell-lint, drift-guards,
# hygiene); this suite does not repeat those runs.
#
# WHAT THIS PROTECTS
#
#   * bin/lint names every command and refuses an unknown one with 64, so a
#     mistyped CI step fails instead of passing.
#   * Each check reads the checkout it belongs to. The scripts moved from
#     scripts/ to tools/lint/, one directory deeper; a root resolved one
#     level off reads the wrong tree and does not crash.
#   * The compatibility wrappers in scripts/ pass arguments, output and exit
#     codes through.
#   * bin/lint adr says it needs Ruby when there is none.
#
# adr-lint: ignore-file (the fixtures below cite ADRs that do not exist)
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_LINT="${REPO_ROOT}/bin/lint"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

printf '%s\n' "$ASSERT_SUITE"

# A checkout with nothing in it but bin/lint, tools/lint/ and the wrappers.
scratch() { # <name>
  local root="${WORK}/$1"
  mkdir -p "${root}/bin" "${root}/tools" "${root}/scripts"
  cp "$BIN_LINT" "${root}/bin/lint"
  cp -R "${REPO_ROOT}/tools/lint" "${root}/tools/lint"
  cp "${REPO_ROOT}/scripts/check-shell-lint.sh" "${REPO_ROOT}/scripts/check-version-pins.sh" \
    "${REPO_ROOT}/scripts/adr-lint.rb" "${root}/scripts/"
  printf '%s' "$root"
}

# --- command surface ----------------------------------------------------------

protects "bin/lint lists its commands and refuses anything else"
out="$("$BIN_LINT" --help)"
assert_eq "bin/lint --help exits 0" 0 "$?"
for command in shell install-shell-tools version-pins ci-secrets adr; do
  assert_contains "bin/lint --help names ${command}" "  bin/lint ${command}" "$out"
done
out="$("$BIN_LINT" no-such-check 2>&1)"
assert_eq "an unknown command exits 64" 64 "$?"
assert_contains "an unknown command is named" "bin/lint: unknown command: no-such-check" "$out"
"$BIN_LINT" > /dev/null 2>&1
assert_eq "no command exits 64" 64 "$?"

protects "each command starts a script of the package"
for script in shell.sh install-shell-tools.sh version-pins.sh ci-secrets.sh adr.rb; do
  present=no
  [ -f "${REPO_ROOT}/tools/lint/${script}" ] && present=yes
  assert_eq "tools/lint/${script} is in the package" yes "$present"
  assert_contains "tools/lint/lint.sh starts ${script}" "\"\${HERE}/${script}\"" \
    "$(cat "${REPO_ROOT}/tools/lint/lint.sh")"
done

# --- shell --------------------------------------------------------------------

protects "bin/lint shell rejects an unknown option before it looks for its tools"
out="$("$BIN_LINT" shell --bogus 2>&1)"
assert_eq "bin/lint shell --bogus exits 64" 64 "$?"
assert_eq "bin/lint shell --bogus names the option" "unknown arg: --bogus" "$out"
out="$("${REPO_ROOT}/scripts/check-shell-lint.sh" --bogus 2>&1)"
assert_eq "scripts/check-shell-lint.sh passes the exit code through" 64 "$?"
assert_eq "scripts/check-shell-lint.sh passes the output through" "unknown arg: --bogus" "$out"
out="$("${REPO_ROOT}/scripts/check-shell-lint.sh" --help)"
assert_contains "scripts/check-shell-lint.sh --help is bin/lint shell --help" \
  "bin/lint shell --update   # re-record the baselines" "$out"

# --- version-pins -------------------------------------------------------------

protects "bin/lint version-pins reads the checkout bin/lint is in"
# One pin file of two at the root: a check that read tools/ would miss both.
root="$(scratch pins)"
printf '24\n' > "${root}/.node-version"
out="$("${root}/bin/lint" version-pins 2>&1)"
assert_eq "version-pins in a checkout without .ruby-version exits 1" 1 "$?"
assert_eq "version-pins finds .node-version and names .ruby-version" "FAIL: .ruby-version not found" "$out"
# build-and-publish-oci-images.yml on main runs the old path in the branch it
# builds, so the wrapper must reach the same checkout and the same verdict.
wrapped="$(bash "${root}/scripts/check-version-pins.sh" 2>&1)"
assert_eq "scripts/check-version-pins.sh passes the exit code through" 1 "$?"
assert_eq "scripts/check-version-pins.sh passes the output through" "$out" "$wrapped"

# --- ci-secrets ---------------------------------------------------------------

protects "bin/lint ci-secrets fails on a secret no workflow header names, and reads the package's ignore list"
root="$(scratch secrets)"
mkdir -p "${root}/.github/workflows"
cat > "${root}/.github/workflows/documented.yml" << 'YAML'
# Secrets:
#   DOCUMENTED_SECRET   what it is for
on: push
jobs:
  x:
    runs-on: ubuntu-24.04
    steps:
      - run: echo "${{ secrets.DOCUMENTED_SECRET }} ${{ secrets.GITHUB_TOKEN }}"
YAML
out="$("${root}/bin/lint" ci-secrets 2>&1)"
assert_eq "documented and ignored secrets pass" 0 "$?"
assert_contains "the pass counts what it read" "(2 consumed, 2 ignored)" "$out"
cat > "${root}/.github/workflows/undocumented.yml" << 'YAML'
on: push
jobs:
  x:
    runs-on: ubuntu-24.04
    steps:
      - run: echo "${{ secrets.UNDOCUMENTED_SECRET }}"
YAML
out="$("${root}/bin/lint" ci-secrets 2>&1)"
assert_eq "an undocumented secret fails" 1 "$?"
assert_contains "the failure names the workflow and the secret" \
  "  .github/workflows/undocumented.yml: UNDOCUMENTED_SECRET" "$out"
assert_contains "the failure names the ignore list" \
  "or add it to tools/lint/ci-secrets-ignore.txt with a reason." "$out"

# --- adr ----------------------------------------------------------------------

protects "bin/lint adr says it needs Ruby when there is none"
# A PATH with the one tool the shim and the dispatcher run before Ruby.
mkdir -p "${WORK}/no-ruby"
ln -s "$(command -v dirname)" "${WORK}/no-ruby/dirname"
out="$(PATH="${WORK}/no-ruby" "$BASH" "$BIN_LINT" adr 2>&1)"
assert_eq "bin/lint adr without Ruby exits 69" 69 "$?"
assert_contains "bin/lint adr without Ruby says so" "bin/lint adr needs Ruby, which is not on PATH." "$out"

if command -v ruby > /dev/null 2>&1; then
  protects "bin/lint adr and scripts/adr-lint.rb fail on a broken ADR reference"
  adr_root="${WORK}/adr"
  mkdir -p "${adr_root}/docs/adr"
  printf '# ADR-001: Example\n\n## Decision {#decision}\n' > "${adr_root}/docs/adr/adr-001-example.md"
  printf 'See ADR-001#decision.\n' > "${adr_root}/good.md"
  printf 'See ADR-002.\nSee ADR-001#decison.\n' > "${adr_root}/bad.md"
  out="$(cd "$adr_root" && "$BIN_LINT" adr good.md 2>&1)"
  assert_eq "a resolving reference passes" 0 "$?"
  assert_eq "the pass counts the references" "adr-lint: 1 reference(s) across 1 ADR(s) — all resolve" "$out"
  out="$(cd "$adr_root" && "$BIN_LINT" adr bad.md 2>&1)"
  assert_eq "a broken reference fails" 1 "$?"
  assert_contains "a missing ADR is named" "bad.md:1: ADR-002 does not exist" "$out"
  assert_contains "a missing anchor gets the nearest one" \
    "bad.md:2: ADR-001#decison not found in docs/adr/adr-001-example.md (closest declared anchor: #decision)" "$out"
  wrapped="$(cd "$adr_root" && "${REPO_ROOT}/scripts/adr-lint.rb" bad.md 2>&1)"
  assert_eq "scripts/adr-lint.rb passes the exit code through" 1 "$?"
  assert_eq "scripts/adr-lint.rb passes the output through" "$out" "$wrapped"
else
  printf '  skip bin/lint adr against fixtures: no Ruby on PATH\n'
fi

finish

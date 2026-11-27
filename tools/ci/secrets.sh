#!/usr/bin/env bash
#
# tools/ci/secrets.sh — bin/ci secrets <env file>: random secrets for a job
# that boots the application outside the lane runner, appended to an env file
# as NAME=value lines. The names and the generator are those of the GitHub
# generate-test-secrets action: SESSION_SECRET, AUTH_SECRET, ARGON2_SECRET,
# FEDERATION_SECRET, IDENTIFIER_SECRET and SECRET, each `openssl rand -hex 32`,
# all different.
#
# The values go to the file and nowhere else. The action prints them to the
# job log; this command prints the names. The file is created readable by its
# owner only. Keep it out of a job's artifacts.
#
# A lane job has no use for this: tests/lanes/run clears these variables and
# supplies the fixed dummies of tests/lanes/base.env.
#
# It changes nothing but that file, so it runs outside a GitLab job too.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/ci secrets <env file>"
[ "$#" -eq 1 ] || ci_usage_error "$usage"
file="$1"
case "$file" in '' | -*) ci_usage_error "$usage" ;; esac

names=(SESSION_SECRET AUTH_SECRET ARGON2_SECRET FEDERATION_SECRET IDENTIFIER_SECRET SECRET)
values=()
for name in "${names[@]}"; do
  value="$(openssl rand -hex 32)" || ci_die "openssl rand -hex 32 failed for ${name}"
  [ "${#value}" -eq 64 ] || ci_die "openssl rand -hex 32 gave ${#value} characters for ${name}, not 64"
  values+=("$value")
done
distinct="$(printf '%s\n' "${values[@]}" | sort -u | grep -c '')"
[ "$distinct" -eq "${#names[@]}" ] || ci_die "the generated secrets are not all different"

umask 077
mkdir -p "$(dirname "$file")"
for i in "${!names[@]}"; do
  printf '%s=%s\n' "${names[$i]}" "${values[$i]}"
done >> "$file"
printf 'bin/ci secrets: %s written to %s (values not shown)\n' "${names[*]}" "$file"

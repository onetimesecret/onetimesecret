#!/usr/bin/env bash
#
# tools/ci/services.sh — bin/ci services up <service>...: start test services
# from compose.test.yml, the file that defines their images and 127.0.0.1
# ports for every lane run (tests/lanes/README.md). Same command as the
# GitHub jobs' "Start test services" step.
#
# A service that compose.e2e.yml defines (Mailpit, for the browser suites
# that read a delivered email) adds that file to the call, as
# e2e-full-auth.yml does. A call that names none of them reads
# compose.test.yml alone.
#
# VALKEY_LINE, when set, names a line of docker/valkey-versions.conf, and
# Valkey runs on that image instead of the pin in compose.test.yml. The
# server must then report the version that the list has. That version and the
# image go into tmp/ci/valkey-version.txt, which the lane jobs keep.
#
# In a GitLab CI job it first sets vm.overcommit_memory=1 for Valkey, as the
# setup-ruby-test-env action does on GitHub. A failed bring-up prints the
# services' state and logs before it exits.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage="usage: bin/ci services up <service>... (names from compose.test.yml and compose.e2e.yml)"
case "${1:-}" in
  up) shift ;;
  *) ci_usage_error "$usage" ;;
esac
[ "$#" -gt 0 ] || ci_usage_error "$usage"

if [ "${GITLAB_CI:-}" = true ]; then
  sysctl -w vm.overcommit_memory=1 ||
    printf 'bin/ci services up: could not set vm.overcommit_memory=1\n' >&2
fi

if [ -n "${VALKEY_LINE:-}" ]; then
  OTS_TEST_VALKEY_IMAGE="$(ci_valkey_image "$VALKEY_LINE")"
  [ -n "$OTS_TEST_VALKEY_IMAGE" ] || ci_die "docker/valkey-versions.conf has no line ${VALKEY_LINE}"
  export OTS_TEST_VALKEY_IMAGE
fi

ci_compose_select "$@"
ci_section_start services_up "Start test services: $*"
started=$SECONDS
if ! docker compose "${CI_COMPOSE_ARGS[@]}" up --wait -d "$@"; then
  ci_dump_services
  ci_die "compose did not bring up: $*"
fi
docker compose "${CI_COMPOSE_ARGS[@]}" ps
if [ -n "${VALKEY_LINE:-}" ]; then
  # redis_version is 7.2.4 on every Valkey. valkey_version is the real one.
  running="$(docker compose "${CI_COMPOSE_ARGS[@]}" exec -T valkey valkey-cli info server |
    tr -d '\r' | sed -n 's/^valkey_version://p')"
  mkdir -p "$CI_OUT_DIR"
  printf 'valkey_version=%s\nimage=%s\n' "$running" "$OTS_TEST_VALKEY_IMAGE" | tee "${CI_OUT_DIR}/valkey-version.txt"
  wanted="${OTS_TEST_VALKEY_IMAGE#*:}"
  [ "$running" = "${wanted%%-*}" ] ||
    ci_die "Valkey ${running:-(no version)} runs, and VALKEY_LINE=${VALKEY_LINE} names ${wanted%%-*}"
fi
ci_section_end services_up
printf 'bin/ci services up: %s ready in %ss\n' "$*" "$((SECONDS - started))"

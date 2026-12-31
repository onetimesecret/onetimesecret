# shellcheck shell=bash
#
# tools/ci/lib.sh — helpers shared by the bin/ci commands. Sourced.

CI_TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CI_REPO_ROOT="$(cd "${CI_TOOL_DIR}/../.." && pwd)"
# What a job keeps as artifacts besides the lane's own files: the daemon's
# log and the service logs of a failed run. BIN_CI_OUT_DIR names another
# directory, for the offline suites in tools/ci/tests/ only.
CI_OUT_DIR="${BIN_CI_OUT_DIR:-${CI_REPO_ROOT}/tmp/ci}"
COMPOSE_FILE_TEST="${CI_REPO_ROOT}/compose.test.yml"
# Services that only the browser suites use (Mailpit). The file's header says
# why they are kept out of compose.test.yml.
COMPOSE_FILE_E2E="${CI_REPO_ROOT}/compose.e2e.yml"
# The compose files of the services a command works with: compose.test.yml,
# and compose.e2e.yml once ci_compose_select has seen a service that file
# defines. ci_dump_services reads the same list.
CI_COMPOSE_ARGS=(-f "$COMPOSE_FILE_TEST")

ci_die() {
  printf 'bin/ci: %s\n' "$*" >&2
  exit 1
}

ci_usage_error() {
  printf 'bin/ci: %s\n' "$*" >&2
  exit 64
}

# toolchain, prepare and the daemon start change the machine they run on:
# system packages, mounts, cgroups, iptables, directory modes and the
# checkout's .bundle/config. They run only in a GitLab CI job, whose
# container is discarded when the job ends.
ci_require_gitlab_job() { # <what>
  if [ "${GITLAB_CI:-}" != true ]; then
    ci_die "$1 changes the machine it runs on (packages, mounts, cgroups, directory modes, .bundle/config), so it runs only in a GitLab CI job (GITLAB_CI=true)"
  fi
}

# Collapsible sections in a GitLab job log; a plain header elsewhere.
# https://docs.gitlab.com/ci/jobs/job_logs/#custom-collapsible-sections
ci_section_start() { # <id> <title>
  if [ "${GITLAB_CI:-}" = true ]; then
    printf '\033[0Ksection_start:%s:%s\r\033[0K%s\n' "$(date +%s)" "$1" "$2"
  else
    printf '\n== %s\n' "$2"
  fi
}

ci_section_end() { # <id>
  if [ "${GITLAB_CI:-}" = true ]; then
    printf '\033[0Ksection_end:%s:%s\r\033[0K\n' "$(date +%s)" "$1"
  fi
}

# The names under a compose file's top-level `services:` key.
ci_compose_services() { # <compose file>
  awk '
    /^[^ #]/ { inside = ($0 == "services:") }
    inside && /^  [A-Za-z0-9_-]+:/ { sub(/^  /, ""); sub(/:.*$/, ""); print }
  ' "$1"
}

# The image of one line of docker/valkey-versions.conf, or nothing. A line
# that is not complete gives nothing too.
ci_valkey_image() { # <line>
  awk -v line="$1" '
    $1 == line && $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+-trixie$/ && $4 ~ /^sha256:[0-9a-f]+$/ && length($4) == 71 {
      print "ghcr.io/valkey-io/valkey:" $3 "@" $4
    }
  ' "${CI_REPO_ROOT}/docker/valkey-versions.conf"
}

# Sets CI_COMPOSE_ARGS for the named services: compose.test.yml, and
# compose.e2e.yml when one of them is defined there. The two files share the
# project name ots-test, so one compose call starts and reports the services
# of both. A lane names none of the second file's services and keeps the
# single file, as tests/lanes/run does.
ci_compose_select() { # <service>...
  local name defined
  defined=" $(ci_compose_services "$COMPOSE_FILE_E2E" | tr '\n' ' ')"
  CI_COMPOSE_ARGS=(-f "$COMPOSE_FILE_TEST")
  for name in "$@"; do
    case "$defined" in
      *" ${name} "*)
        CI_COMPOSE_ARGS+=(-f "$COMPOSE_FILE_E2E")
        return 0
        ;;
    esac
  done
}

# The state and recent logs of the test services, on stderr and in
# tmp/ci/services.log. A job's daemon is gone by after_script, so a failed
# command calls this before it exits.
ci_dump_services() {
  docker info > /dev/null 2>&1 || return 0
  mkdir -p "$CI_OUT_DIR"
  {
    docker compose "${CI_COMPOSE_ARGS[@]}" ps -a
    docker compose "${CI_COMPOSE_ARGS[@]}" logs --no-color --timestamps
  } > "${CI_OUT_DIR}/services.log" 2>&1 || true
  docker compose "${CI_COMPOSE_ARGS[@]}" ps -a >&2 || true
  docker compose "${CI_COMPOSE_ARGS[@]}" logs --no-color --tail 40 >&2 || true
  printf 'bin/ci: full service logs in tmp/ci/services.log\n' >&2
}

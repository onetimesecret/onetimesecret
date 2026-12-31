# shellcheck shell=bash
#
# tools/oci/lib.sh — helpers shared by the bin/oci commands. Sourced.

OCI_TOOL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# BIN_OCI_ROOT gives the commands another directory to treat as the checkout
# (where they write logs and the dotenv file, and read Playwright's report),
# for the offline suite in tools/oci/tests/ only.
OCI_REPO_ROOT="${BIN_OCI_ROOT:-$(cd "${OCI_TOOL_DIR}/../.." && pwd)}"
# What a job keeps as artifacts besides Playwright's own files. Read by the
# commands that source this file.
# shellcheck disable=SC2034
OCI_OUT_DIR="${OCI_REPO_ROOT}/tmp/ci"

# The Valkey that the container jobs run next to the application image. It is
# the image of the valkey service in compose.test.yml, which those jobs
# cannot use: it publishes on 127.0.0.1 only, and the application container
# reaches Valkey over a Docker network. Change both together;
# tools/testsuite/gitlab-image-jobs-test.sh fails when they differ.
OCI_VALKEY_IMAGE='ghcr.io/valkey-io/valkey:8.1.13-trixie@sha256:77155c89fcd7fd7a2c129f308630ca0807dc152b913897c7b03e5cfc29197dc0'
# The other two images the container jobs start: the rabbitmq service of
# compose.test.yml and the mailpit service of compose.e2e.yml. The same test
# compares them.
# shellcheck disable=SC2034
OCI_RABBITMQ_IMAGE='rabbitmq:4.2@sha256:0ea64c69ef2ced52e7188c6db826152d42f78e448433ed8b4e570170c427a437'
# shellcheck disable=SC2034
OCI_MAILPIT_IMAGE='axllent/mailpit:v1.31.6@sha256:23fe39e81bde596a918000b3135c0f85dc8bb4c9ea6be274b051143f3e300387'

oci_die() {
  printf 'bin/oci: %s\n' "$*" >&2
  exit 1
}

oci_usage_error() {
  printf 'bin/oci: %s\n' "$*" >&2
  exit 64
}

# Collapsible sections in a GitLab job log; a plain header elsewhere.
# https://docs.gitlab.com/ci/jobs/job_logs/#custom-collapsible-sections
oci_section_start() { # <id> <title>
  if [ "${GITLAB_CI:-}" = true ]; then
    printf '\033[0Ksection_start:%s:%s\r\033[0K%s\n' "$(date +%s)" "$1" "$2"
  else
    printf '\n== %s\n' "$2"
  fi
}

oci_section_end() { # <id>
  if [ "${GITLAB_CI:-}" = true ]; then
    printf '\033[0Ksection_end:%s:%s\r\033[0K\n' "$(date +%s)" "$1"
  fi
}

oci_require_docker() {
  docker info > /dev/null 2>&1 ||
    oci_die "no Docker daemon answers (in a GitLab CI job, bin/ci docker up starts one)"
}

# True for <name>@sha256:<64 hex digits>, the only form a consumer of the
# build job pulls. A tag can move to another pipeline's image; a digest
# cannot.
oci_is_digest_ref() { # <reference>
  [[ "$1" =~ ^[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]]
}

# Log in to the project's container registry with the job's own credentials
# (GitLab's predefined CI_REGISTRY variables). The password goes to docker
# on stdin, so it is in no argument list and no log line.
oci_registry_login() {
  local name
  for name in CI_REGISTRY CI_REGISTRY_USER CI_REGISTRY_PASSWORD; do
    [ -n "${!name:-}" ] ||
      oci_die "${name} is not set: the registry login uses the predefined variables of a GitLab CI job"
  done
  printf '%s' "$CI_REGISTRY_PASSWORD" |
    docker login --username "$CI_REGISTRY_USER" --password-stdin "$CI_REGISTRY" > /dev/null ||
    oci_die "docker login to ${CI_REGISTRY} failed"
  printf 'bin/oci: logged in to %s\n' "$CI_REGISTRY"
}

# A fresh random secret in each named variable, exported so that
# `docker run -e NAME` reads the value from the environment. The values are
# in no argument list and are never printed.
oci_export_secrets() { # <NAME>...
  local name value
  for name in "$@"; do
    value="$(openssl rand -hex 32)" || oci_die "openssl rand failed"
    [[ "$value" =~ ^[0-9a-f]{64}$ ]] || oci_die "openssl rand -hex 32 did not print 64 hex digits"
    printf -v "$name" '%s' "$value"
    export "${name?}"
  done
}

# Valkey on <network>, reachable there as `redis`, ready when it answers
# PING. Up to 60 seconds, as in the GitHub container e2e job.
oci_valkey_up() { # <network> <container>
  local network="$1" name="$2"
  docker network inspect "$network" > /dev/null 2>&1 ||
    docker network create "$network" > /dev/null ||
    oci_die "could not create the Docker network ${network}"
  docker run -d --name "$name" --network "$network" --network-alias redis "$OCI_VALKEY_IMAGE" > /dev/null ||
    oci_die "could not start Valkey (${OCI_VALKEY_IMAGE})"
  oci_wait_for_valkey "$name"
}

oci_wait_for_valkey() { # <container>
  local name="$1" attempt
  for attempt in $(seq 1 30); do
    if docker exec "$name" redis-cli ping > /dev/null 2>&1; then
      printf 'bin/oci: Valkey answers PING (attempt %s)\n' "$attempt"
      return 0
    fi
    sleep 2
  done
  oci_die "Valkey did not answer PING within 60s"
}

# The HTTP status of one GET; 000 when nothing answers.
oci_http_status() { # <url> <max seconds>
  local status
  status="$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time "$2" "$1" 2> /dev/null)" ||
    status=000
  printf '%s' "${status:-000}"
}

# The state of the containers and the logs of the two a command started,
# under <directory>. A job's daemon is gone by after_script, so each command
# calls this before it exits.
oci_collect_logs() { # <directory> <app container> <valkey container>
  mkdir -p "$1"
  docker ps -a > "$1/docker-ps.txt" 2>&1 || true
  docker logs "$2" > "$1/app.log" 2>&1 || true
  docker logs "$3" > "$1/redis.log" 2>&1 || true
}

oci_remove() { # <network> <container>...
  local network="$1"
  shift
  docker rm -f "$@" > /dev/null 2>&1 || true
  docker network rm "$network" > /dev/null 2>&1 || true
}

#!/usr/bin/env bash
#
# tools/ci/devcontainer.sh — bin/ci devcontainer: build the devcontainer the
# way an editor would, and run the documented test lane inside it. The
# devcontainer job of .github/workflows/devcontainer-ci.yml, with the
# devcontainer CLI in place of the devcontainers/ci action, which runs the
# same three CLI commands:
#
#   devcontainer build   the image: .devcontainer/Dockerfile and the features
#   devcontainer up      the compose stack, then onCreateCommand and
#                        postCreateCommand, which is bin/setup
#   devcontainer exec    the test lane, in the container that `up` started
#
# The container cannot run containers of its own, so the lane's commands
# start the test datastore themselves: the redis-server that
# onCreateCommand installed, on the port compose.test.yml publishes.
# LANES_NO_AUTOSTART=1 tells bin/setup --test that the caller owns the
# services.
#
# Three things differ from the GitHub job:
#
#   - The CLI is one version, checked against a checksum. The action
#     installs the newest 0.x release at run time.
#   - The lane's commands run under `set -e`. The action hands them to
#     `bash -c` as they are, so there only the last one decides the result.
#   - A GitLab job runs as root; a GitHub job runs as a user with id 1001.
#     The CLI gives the container's user the id of the user that calls it,
#     so that the bind-mounted checkout is that user's own, and it leaves the
#     ids alone when root calls it. So this command creates a user with
#     GitHub's id, gives it the checkout and the Docker socket, and runs the
#     CLI as that user.
#
# GitLab CI only: it installs a global npm package, creates a user and
# changes the owner of every file in the checkout.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# https://www.npmjs.com/package/@devcontainers/cli. The package has no
# dependencies, so the tarball is all that is installed.
CLI_VERSION=0.91.0
CLI_SHA256=d83e2291a799818ea8abfba634f0bb699f05a8df21376feefb07bb631844f41f
CLI_USER=devcontainer-ci
CLI_UID=1001
SOCKET=/var/run/docker.sock

# The runCmd of the workflow's devcontainers/ci step, after `set -e`.
LANE_COMMANDS="set -e
redis-server --port 2163 --bind 127.0.0.1 --daemonize yes --save '' --appendonly no
LANES_NO_AUTOSTART=1 bin/setup --test
pnpm run test:rspec:fast"

[ "$#" -eq 0 ] || ci_usage_error "usage: bin/ci devcontainer"
if [ "${GITLAB_CI:-}" != true ]; then
  ci_die "bin/ci devcontainer installs a global npm package, creates a user and gives it the checkout, so it runs only in a GitLab CI job (GITLAB_CI=true)"
fi
[ "$(id -u)" -eq 0 ] || ci_die "bin/ci devcontainer creates a user and changes file owners, and needs root"
cd "$CI_REPO_ROOT"

install_cli() {
  local work
  work="$(mktemp -d "${TMPDIR:-/tmp}/devcontainer-cli.XXXXXX")"
  curl -fsSL "https://registry.npmjs.org/@devcontainers/cli/-/cli-${CLI_VERSION}.tgz" -o "${work}/cli.tgz"
  printf '%s  %s\n' "$CLI_SHA256" "${work}/cli.tgz" | sha256sum -c -
  npm install -g --silent "${work}/cli.tgz"
  rm -rf "$work"
  devcontainer --version
}

# A user with the id of GitHub's runner user, in the group that owns the
# daemon's socket, and owner of the checkout.
create_cli_user() {
  groupadd --gid "$CLI_UID" "$CLI_USER"
  useradd --uid "$CLI_UID" --gid "$CLI_UID" --create-home --shell /bin/bash "$CLI_USER"
  usermod --append --groups "$(stat -c %G "$SOCKET")" "$CLI_USER"
  chown -R "${CLI_USER}:${CLI_USER}" "$CI_REPO_ROOT"
  as_cli_user docker info > /dev/null ||
    ci_die "${CLI_USER} cannot reach the Docker daemon at ${SOCKET}"
}

# setpriv and not su or runuser: it needs no PAM session and no shell. The
# two build variables are the ones the action sets for the CLI.
as_cli_user() { # <command> [<argument>...]
  setpriv --reuid "$CLI_USER" --regid "$CLI_USER" --init-groups -- \
    env HOME="/home/${CLI_USER}" USER="$CLI_USER" LOGNAME="$CLI_USER" \
    DOCKER_BUILDKIT=1 COMPOSE_DOCKER_CLI_BUILD=1 "$@"
}

step() { # <id> <title> <command> [<argument>...]
  local id="$1" started=$SECONDS
  ci_section_start "$id" "$2"
  shift 2
  "$@"
  ci_section_end "$id"
  printf 'bin/ci devcontainer: %s took %ss\n' "$id" "$((SECONDS - started))"
}

step devcontainer_cli "Install the devcontainer CLI ${CLI_VERSION}" install_cli
step devcontainer_user "A user with id ${CLI_UID} to run the CLI" create_cli_user
step devcontainer_build "devcontainer build" \
  as_cli_user devcontainer build --workspace-folder "$CI_REPO_ROOT"
step devcontainer_up "devcontainer up (onCreateCommand, then bin/setup)" \
  as_cli_user devcontainer up --workspace-folder "$CI_REPO_ROOT"
step devcontainer_exec "The documented test lane inside the devcontainer" \
  as_cli_user devcontainer exec --workspace-folder "$CI_REPO_ROOT" bash -c "$LANE_COMMANDS"

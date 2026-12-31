#!/usr/bin/env bash
#
# tools/ci/valkey-image.sh — bin/ci valkey-image <line>: print the image of
# one Valkey line, for example 9.2, from docker/valkey-versions.conf.
#
#   OTS_TEST_VALKEY_IMAGE="$(bin/ci valkey-image 9.2)" \
#     docker compose -f compose.test.yml up --wait -d
#
# bin/ci services up calls it when VALKEY_LINE is set.
set -euo pipefail

# shellcheck source=tools/ci/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ "$#" -eq 1 ] || ci_usage_error "usage: bin/ci valkey-image <line> (a line of docker/valkey-versions.conf)"
image="$(ci_valkey_image "$1")"
[ -n "$image" ] || ci_die "docker/valkey-versions.conf has no line $1"
printf '%s\n' "$image"

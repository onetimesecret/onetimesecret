#!/usr/bin/env bash
#
# tools/acme-pebble/fetch-ots-caddy.sh — download the ots-caddy build named
# in ots-caddy.lock and unpack its binary to
# tmp/acme-pebble-bin/ots-caddy/usr/bin/caddy, for bin/acme-pebble --caddy.
#
# The package is in the generic package registry of
# onetime-internal/monorepo, which is private. In a GitLab job the job token
# reads it, once that project lists this one in its job token allowlist
# (Settings > CI/CD > Job token permissions). Elsewhere, set
# OTS_CADDY_TOKEN to a token with read_api or read_package_registry on that
# project.
#
# Refuses a file whose sha256 differs from the lock. amd64 only: the lock
# pins the build the web hosts run.
#
# Usage: tools/acme-pebble/fetch-ots-caddy.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"
DEST="${REPO_ROOT}/tmp/acme-pebble-bin/ots-caddy"

die() { printf 'fetch-ots-caddy: %s\n' "$*" >&2; exit 1; }

lock_value() { awk -F= -v key="$1" '$1 == key { print $2; exit }' "${HERE}/ots-caddy.lock"; }
OTS_CADDY_PROJECT_ID="$(lock_value OTS_CADDY_PROJECT_ID)"
OTS_CADDY_VERSION="$(lock_value OTS_CADDY_VERSION)"
OTS_CADDY_SHA256_amd64="$(lock_value OTS_CADDY_SHA256_amd64)"
[ -n "$OTS_CADDY_PROJECT_ID" ] && [ -n "$OTS_CADDY_VERSION" ] && [ -n "$OTS_CADDY_SHA256_amd64" ] ||
  die "ots-caddy.lock is missing a value"

api="${CI_API_V4_URL:-https://gitlab.com/api/v4}"
if [ -n "${OTS_CADDY_TOKEN:-}" ]; then
  header="PRIVATE-TOKEN: ${OTS_CADDY_TOKEN}"
elif [ -n "${CI_JOB_TOKEN:-}" ]; then
  header="JOB-TOKEN: ${CI_JOB_TOKEN}"
else
  die 'set OTS_CADDY_TOKEN (outside GitLab CI) to read the monorepo package registry'
fi

command -v dpkg-deb >/dev/null 2>&1 || die 'dpkg-deb not found'

file="ots-caddy_${OTS_CADDY_VERSION}_amd64.deb"
url="${api}/projects/${OTS_CADDY_PROJECT_ID}/packages/generic/ots-caddy/${OTS_CADDY_VERSION}/${file}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The token goes to the registry URL only. The registry may answer with a
# redirect to object storage, which is followed without it (as
# debs/ots-caddy/publish.sh in the monorepo does).
out="$(curl -sS -o "${work}/${file}" -w '%{http_code} %{redirect_url}' --header "$header" "$url")"
code="${out%% *}"
location="${out#* }"
case "$code" in
  200) ;;
  301 | 302 | 303 | 307 | 308)
    [ -n "$location" ] || die "HTTP ${code} without a Location from ${url}"
    code="$(curl -sS -L -o "${work}/${file}" -w '%{http_code}' "$location")"
    [ "$code" = 200 ] || die "HTTP ${code} following the registry's redirect"
    ;;
  401 | 403 | 404)
    die "HTTP ${code} from ${url}: in CI, onetime-internal/monorepo must list this project in its job token allowlist"
    ;;
  *) die "HTTP ${code} from ${url}" ;;
esac

if command -v sha256sum >/dev/null 2>&1; then got="$(sha256sum "${work}/${file}" | awk '{print $1}')"
else got="$(shasum -a 256 "${work}/${file}" | awk '{print $1}')"; fi
[ "$got" = "$OTS_CADDY_SHA256_amd64" ] || die "${file}: sha256 ${got}, ots-caddy.lock says ${OTS_CADDY_SHA256_amd64}"

rm -rf "$DEST"
mkdir -p "$DEST"
dpkg-deb -x "${work}/${file}" "$DEST"
[ -x "${DEST}/usr/bin/caddy" ] || die "${file} has no usr/bin/caddy"
printf 'ots-caddy %s (sha256 %s) at %s\n' "$OTS_CADDY_VERSION" "$got" "${DEST}/usr/bin/caddy"

#!/usr/bin/env bash
#
# tools/host-seam/wire-fixture.sh — bin/host-seam wire-fixture: the real-Caddy
# wire check of proxy-wire.py, together with the Caddy binary it runs. The
# steps of the host-proxy-wire job (.gitlab/ci/ruby.yml; inline in
# .github/workflows/ci.yml).
#
#   1. Pull the Caddy image named below and copy /usr/bin/caddy out of it.
#      The fixture runs that binary on loopback; no container is started.
#   2. python3 proxy-wire.py fixture --caddy <that binary>. Its exit status
#      is this command's: 0 when every case passed, 1 when a case failed,
#      2 when the setup or the transport was inconclusive.
#
# Evidence, under tmp/host-proxy-wire/:
#   results.jsonl      one line per case, as proxy-wire.py prints them
#   image-digest.json  the repository digests of the image the binary is from
#   version.txt        what the binary reports as its version
#
# Needs python3 and a Docker daemon that answers. The binary is a Linux one,
# so the command is for a CI job or a Linux host.
#
# Usage: bin/host-seam wire-fixture
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd)"

# The Caddy release docker/variants/caddy.dockerfile builds from, as the
# official image, by digest: the tag says which release the digest is.
CADDY_IMAGE='caddy:2.11.4@sha256:0c994536bddb66445885237f1a5dcc1916bccea922661c76b4e9fc24061f9b52'

# The header comment, from its third line to the first line that is not a
# comment.
usage() { awk 'NR > 2 && !/^#/ { exit } NR > 2 { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; }

if [ "$#" -gt 0 ]; then
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
  esac
  echo "bin/host-seam wire-fixture takes no argument (got: $1)" >&2
  exit 2
fi

OUT_DIR="${REPO_ROOT}/tmp/host-proxy-wire"
cd "$REPO_ROOT"
mkdir -p "$OUT_DIR"

# A pull takes the reference with its tag. The commands that read the local
# image take the repository and the digest, which is how a pull by digest
# records it.
by_digest="${CADDY_IMAGE%%:*}@${CADDY_IMAGE##*@}"

docker pull "$CADDY_IMAGE"
docker image inspect "$by_digest" --format '{{json .RepoDigests}}' > "${OUT_DIR}/image-digest.json"
container="$(docker create "$by_digest")"
trap 'docker rm -f "$container" > /dev/null 2>&1 || true' EXIT
docker cp "${container}:/usr/bin/caddy" "${OUT_DIR}/caddy"
chmod +x "${OUT_DIR}/caddy"
"${OUT_DIR}/caddy" version > "${OUT_DIR}/version.txt"
printf 'bin/host-seam wire-fixture: %s from %s\n' "$(cat "${OUT_DIR}/version.txt")" "$CADDY_IMAGE"

# pipefail: the check's status decides, not tee's.
status=0
python3 "${HERE}/proxy-wire.py" fixture --caddy "${OUT_DIR}/caddy" | tee "${OUT_DIR}/results.jsonl" || status=$?
printf 'bin/host-seam wire-fixture: proxy-wire.py fixture exit %s; results in tmp/host-proxy-wire/results.jsonl\n' "$status"
exit "$status"

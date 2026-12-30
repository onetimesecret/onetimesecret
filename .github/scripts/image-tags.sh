#!/usr/bin/env bash
#
# .github/scripts/image-tags.sh <tag>
#
# Prints the moving image tags that the images of a v* tag get besides their
# own, comma-separated, or an empty line for none. The image workflow
# (.github/workflows/build-and-publish-oci-images.yml) gives them to every
# image and registry it publishes to.
#
#   vX.Y     the newest release of that line. v1.2.3 moves v1.2.
#   latest   the newest release of all.
#   next     the newest pre-release of a version that is not released yet.
#
# A tag moves forward only. A fix for an older line (v1.1.9 after v1.2.3)
# moves v1.1 and leaves `latest` alone, and building an older release again
# moves nothing. A pre-release never moves vX.Y or latest: it is any tag with
# a suffix, the same test as the release pages (tools/ci/gitlab-release.py,
# .github/scripts/github-release.sh).
#
# "Newest" is read from the git tags of the checkout, so it needs all of
# them. A release tag counts from its push, also when its pipeline failed and
# it has no images: an older release does not take its place.
#
# The comparison is made when the build starts. Two tags pushed within one
# build's time are not ordered by it: check the moving tags after that.
#
# Exit status: 0; 1 the checkout is shallow or lacks the tag; 64 not a release
# tag.
set -euo pipefail

tag="${1:-}"
version_re='^v([0-9]+)\.([0-9]+)\.([0-9]+)(-[0-9A-Za-z.-]+)?$'
if [[ ! "$tag" =~ $version_re ]]; then
  echo "image-tags.sh: '${tag}' is not a release tag (vX.Y.Z or vX.Y.Z-suffix)" >&2
  exit 64
fi
line="v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
version="${line}.${BASH_REMATCH[3]}"
suffix="${BASH_REMATCH[4]}"

# A shallow checkout can have this tag and no other. This one would then be the
# newest of all.
if [ "$(git rev-parse --is-shallow-repository)" != false ]; then
  echo "image-tags.sh: this checkout is shallow. It needs every tag (fetch-depth: 0)." >&2
  exit 1
fi
if ! git rev-parse --quiet --verify "refs/tags/${tag}" > /dev/null; then
  echo "image-tags.sh: ${tag} is not in this checkout. It needs every tag (fetch-depth: 0)." >&2
  exit 1
fi
tags="$(git tag --list 'v*')"

# The newest version among the lines of stdin; nothing when there is none.
newest() { sort -V | tail -n 1; }
releases="$(grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' <<< "$tags" || true)"

moves=()
if [ -z "$suffix" ]; then
  if [ "$(grep -F "${line}." <<< "$releases" | newest)" = "$tag" ]; then
    moves+=("$line")
  fi
  if [ "$(newest <<< "$releases")" = "$tag" ]; then
    moves+=(latest)
  fi
else
  # The versions with a release or a pre-release. The pre-release has `next`
  # when no version is newer than its own, its own is not released, and it is
  # the newest pre-release of it (rc10 after rc9).
  versions="$(grep -E "$version_re" <<< "$tags" | sed 's/-.*//')"
  if [ "$(newest <<< "$versions")" = "$version" ] \
    && ! grep -qxF "$version" <<< "$releases" \
    && [ "$(grep -E "$version_re" <<< "$tags" | grep -F "${version}-" | newest)" = "$tag" ]; then
    moves+=(next)
  fi
fi

(IFS=,; printf '%s\n' "${moves[*]-}")

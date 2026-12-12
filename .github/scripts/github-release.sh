#!/usr/bin/env bash
#
# .github/scripts/github-release.sh
#
# The step of .github/workflows/github-release.yml that creates the GitHub
# release page of a v* tag. The page is a copy of the GitLab release of the
# same tag: GitLab's tag pipeline creates that one (.gitlab/ci/release.yml),
# and the image workflow that starts this one waits for that pipeline.
#
# A GitHub release needs a GitLab release to copy. When GitLab has none after
# the wait, the script fails and creates nothing: a page that links to a
# release that does not exist is what v0.26.21 had. Create the GitLab release
# (`bin/ci gitlab-release --tag <tag>`), then run the workflow by hand with
# that tag.
#
# A new page also needs the images: it is created only when a run of the
# image workflow, started by the push of this tag, succeeded at the commit the
# tag points to. The script asks GitHub for that run itself, so a run of this
# workflow started by hand cannot create a page for a tag whose images were
# never published, whatever GitLab has.
#
# What it does with a GitHub release that already exists:
#
#   - written by a person: left as it is.
#   - created by this workflow: its notes are replaced with the GitLab
#     release's as they are now. Running the workflow by hand with a tag is
#     how an edit made on GitLab reaches GitHub. The image run is not asked
#     for again: the page exists because one succeeded.
#
# Environment:
#   GH_TOKEN, GH_REPO       for the gh CLI (required)
#   TAG                     the release tag (required)
#   RUN_SHA                 the commit the images were built from; empty for
#                           a run started by hand
#   IMAGE_WORKFLOW          the image workflow's file name
#                           (build-and-publish-oci-images.yml)
#   GITLAB_PROJECT_ID       the numeric GitLab project id (required)
#   GITLAB_API              default https://gitlab.com/api/v4
#   GITLAB_URL              default https://gitlab.com/onetimesecret/onetimesecret
#   RELEASE_WAIT_ATTEMPTS   requests for the GitLab release before giving up (10)
#   RELEASE_WAIT_SECONDS    pause between them (30)
#
# The project is public, so the Releases API needs no token and none is sent.
#
# Output (GITHUB_OUTPUT): dispatch_archive=true when the page is this
# workflow's own, so the visual archive is dispatched for it; false for a
# page a person wrote, whose `release: published` event already started it.
#
# Exit status: 0 the page exists and is current; 1 it could not be made;
# 64 a required value is missing or malformed.
#
set -euo pipefail

GITLAB_API="${GITLAB_API:-https://gitlab.com/api/v4}"
GITLAB_URL="${GITLAB_URL:-https://gitlab.com/onetimesecret/onetimesecret}"
RELEASE_WAIT_ATTEMPTS="${RELEASE_WAIT_ATTEMPTS:-10}"
RELEASE_WAIT_SECONDS="${RELEASE_WAIT_SECONDS:-30}"
IMAGE_WORKFLOW="${IMAGE_WORKFLOW:-build-and-publish-oci-images.yml}"

usage_error() {
  echo "::error::github-release: $1"
  exit 64
}

fail() {
  echo "::error::$1"
  exit 1
}

output() { # <name=value>
  [ -z "${GITHUB_OUTPUT:-}" ] || printf '%s\n' "$1" >> "$GITHUB_OUTPUT"
}

[[ "${TAG:-}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] \
  || usage_error "'${TAG:-}' is not a release tag (v<major>.<minor>.<patch>[-suffix])"
[[ "${GITLAB_PROJECT_ID:-}" =~ ^[0-9]+$ ]] \
  || usage_error "GITLAB_PROJECT_ID must be a number (got '${GITLAB_PROJECT_ID:-}')"
[[ "$GITLAB_API" =~ ^https://[A-Za-z0-9.-]+(/[A-Za-z0-9._/-]*)?$ ]] \
  || usage_error "GITLAB_API must be an https URL (got '${GITLAB_API}')"
[[ "$RELEASE_WAIT_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] \
  || usage_error "RELEASE_WAIT_ATTEMPTS must be a whole number above zero (got '${RELEASE_WAIT_ATTEMPTS}')"
[[ "$RELEASE_WAIT_SECONDS" =~ ^[0-9]+$ ]] \
  || usage_error "RELEASE_WAIT_SECONDS must be a whole number (got '${RELEASE_WAIT_SECONDS}')"
[ -n "${GH_REPO:-}" ] || usage_error "GH_REPO is not set"
[[ "$IMAGE_WORKFLOW" =~ ^[A-Za-z0-9._-]+\.ya?ml$ ]] \
  || usage_error "IMAGE_WORKFLOW must be a workflow file name (got '${IMAGE_WORKFLOW}')"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The tag must exist here, and for a workflow_run it must still point at the
# commit the images were built from.
tag_sha="$(gh api "repos/${GH_REPO}/commits/${TAG}" --jq .sha)"
if [ -n "${RUN_SHA:-}" ] && [ "$tag_sha" != "$RUN_SHA" ]; then
  fail "tag ${TAG} is at ${tag_sha}; the images were built from ${RUN_SHA}"
fi

own=false
if author="$(gh release view "$TAG" --json author --jq .author.login 2> /dev/null)"; then
  case "$author" in
    'github-actions[bot]' | github-actions) own=true ;;
    *)
      echo "A GitHub release for ${TAG} already exists (author: ${author}); leaving it as is."
      output "dispatch_archive=false"
      exit 0
      ;;
  esac
fi

# A new page is for published images: a successful run of the image workflow
# for the push of this tag, at the commit the tag points to now. The filters
# are sent to GitHub and applied again here. A request that fails, or an
# answer that is not the expected JSON, creates nothing.
if [ "$own" != true ]; then
  runs="$(gh api --method GET "repos/${GH_REPO}/actions/workflows/${IMAGE_WORKFLOW}/runs" \
    -f event=push -f branch="$TAG" -f head_sha="$tag_sha" -f status=success -F per_page=100)" \
    || fail "could not list the runs of ${IMAGE_WORKFLOW} for ${TAG}"
  published="$(jq -r --arg tag "$TAG" --arg sha "$tag_sha" '
    if type == "object" and (.workflow_runs | type) == "array" then . else error("not a list of runs") end
    | [.workflow_runs[]
       | select(type == "object" and .event == "push" and .head_branch == $tag and .head_sha == $sha
                and .status == "completed" and .conclusion == "success")]
    | length' <<< "$runs")" \
    || fail "the answer listing the runs of ${IMAGE_WORKFLOW} for ${TAG} is not the expected JSON"
  if [ "$published" -lt 1 ]; then
    fail "no run of ${IMAGE_WORKFLOW} for the push of ${TAG} succeeded at ${tag_sha}, so the images are not published and no release page is created. Re-run the image workflow for the tag; this workflow follows it."
  fi
  echo "The image workflow succeeded for ${TAG} at ${tag_sha}."
fi

# The GitLab release's description, written to notes.md. A release that is
# not there yet is asked for again: the tag pipeline creates it in its last
# job, and a run started by hand can come before a person has.
release_url="${GITLAB_API}/projects/${GITLAB_PROJECT_ID}/releases/${TAG}"
page="${GITLAB_URL}/-/releases/${TAG}"
found=false
status=''
for attempt in $(seq 1 "$RELEASE_WAIT_ATTEMPTS"); do
  if status="$(curl --silent --show-error --max-time 30 --output "${work}/release.json" \
    --write-out '%{http_code}' "$release_url")" && [ "$status" = 200 ]; then
    if jq -e --arg tag "$TAG" \
      'type == "object" and .tag_name == $tag and (.description | type) == "string" and (.description | length) > 0' \
      "${work}/release.json" > /dev/null; then
      found=true
      break
    fi
    fail "the GitLab release for ${TAG} has no description to copy: ${page}"
  fi
  echo "GitLab release for ${TAG}: HTTP ${status:-none} (attempt ${attempt} of ${RELEASE_WAIT_ATTEMPTS})"
  [ "$attempt" -eq "$RELEASE_WAIT_ATTEMPTS" ] || sleep "$RELEASE_WAIT_SECONDS"
done
if [ "$found" != true ]; then
  fail "GitLab has no release for ${TAG} (${page}). Create it with \`bin/ci gitlab-release --tag ${TAG}\`, then run this workflow by hand with tag ${TAG}."
fi

jq -r '.description' "${work}/release.json" > "${work}/notes.md"
cat >> "${work}/notes.md" << EOF

---

This page is a copy of the [GitLab release](${page}). Development, issues and merge requests are on [GitLab](${GITLAB_URL}); this repository is a read-only mirror.
EOF

if [ "$own" = true ]; then
  gh release edit "$TAG" --notes-file "${work}/notes.md"
  echo "Updated the notes of the GitHub release for ${TAG} from ${page}."
else
  flags=()
  case "$TAG" in
    *-*) flags=(--prerelease --latest=false) ;;
  esac
  gh release create "$TAG" --verify-tag --title "$TAG" \
    --notes-file "${work}/notes.md" "${flags[@]}"
  echo "Created the GitHub release for ${TAG} from ${page}."
fi
output "dispatch_archive=true"

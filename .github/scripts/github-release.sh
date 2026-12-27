#!/usr/bin/env bash
#
# .github/scripts/github-release.sh
#
# The step of .github/workflows/github-release.yml that creates the GitHub
# release page of a v* tag. The page is a copy of the GitLab release of the
# same tag: GitLab's tag pipeline creates that one (.gitlab/ci/release.yml),
# and the image workflow that starts this one waits for that pipeline.
#
# When GitLab has no release after the wait, the page is created without
# one: it links to the tag's changelog, and the run warns. The tag's images
# are published by then and the product's footers link to this page. Such a
# page names no GitLab release: a link to a release that does not exist is
# what v0.26.21 had. Create the GitLab release (`bin/ci gitlab-release --tag
# <tag> --run`), then run the workflow by hand with that tag, and the page takes
# the release's text.
#
# A new page also needs the images: it is created only when the registry has
# the tag for each image the page names. The script asks the registry itself,
# so a run of this workflow started by hand cannot create a page for a tag
# whose images were never published, whatever GitLab has. Which run of the
# image workflow published them is not asked: a run started by hand for the
# tag (docs/development/testing-build-steps.md) publishes the same images as
# the run the tag's push starts, and GitHub's list of runs does not say which
# registry a run pushed to.
#
# What it does with a GitHub release that already exists:
#
#   - written by a person: left as it is.
#   - created by this workflow: its notes are replaced with the GitLab
#     release's as they are now. Running the workflow by hand with a tag is
#     how an edit made on GitLab reaches GitHub. The images are not asked
#     for again: the page exists because they did. When GitLab has no
#     release, the page is left as it is and the run warns.
#
# The notes are the GitLab release's description with its references to
# issues and merge requests written as links to GitLab: `!N` to merge request
# N and `#N` to issue N. Left as they are, GitHub shows `!N` as text and links
# `#N` to its own issue or pull request N. Up to the move to GitLab that is
# the same item. A number given since then is another item on each site:
# #4970 in the notes of v0.27.0 is a GitLab issue, and on GitHub a pull
# request that updates a dependency.
#
# A `#N` whose number is a merge request that GitLab imported from GitHub
# links to that merge request. GitHub numbers issues and pull requests in one
# series, so there it was pull request #N, and GitLab has no issue N. GitLab
# is asked which of the notes' numbers those are. When it cannot be asked,
# every `#N` links to issue N and the run warns.
#
# No reference is looked for in a code span, a fenced code block, a Markdown
# link or image, an HTML tag or a URL. Another project's reference
# (`owner/repo#N`) is left as it is.
#
# Environment:
#   GH_TOKEN, GH_REPO       for the gh CLI (required)
#   TAG                     the release tag (required)
#   RUN_SHA                 the commit the images were built from; empty for
#                           a run started by hand
#   REGISTRY                the registry asked for the images
#                           (https://ghcr.io)
#   IMAGES                  the image repositories there, separated by spaces
#                           (onetimesecret/onetimesecret and its -s6 and
#                           -lite variants)
#   ARCHIVE                 the repository there that visual-archive.yml
#                           pushes a tag's archive to (<GH_REPO>/visual-baselines)
#   GITLAB_PROJECT_ID       the numeric GitLab project id (required)
#   GITLAB_API              default https://gitlab.com/api/v4
#   GITLAB_URL              default https://gitlab.com/onetimesecret/onetimesecret
#   RELEASE_WAIT_ATTEMPTS   requests for the GitLab release before giving up (10)
#   RELEASE_WAIT_SECONDS    pause between them (30)
#
# The project is public, so the Releases API and the list of merge requests
# need no token and none is sent.
# The images are public too: the registry gives a pull token to anyone.
#
# Output (GITHUB_OUTPUT): dispatch_archive, whether the workflow dispatches
# the visual archive of the tag.
#
#   - For a page that is this workflow's own, created now or before: true
#     when the registry has no archive of the tag, or cannot be asked. After
#     a dispatch or a render that failed, running the workflow again
#     recovers it. false when the archive exists: bringing an edit over
#     renders nothing.
#   - false for a page a person wrote, whose `release: published` event
#     already started the archive.
#
# Exit status: 0 the page exists, and a warning says so when GitLab had no
# release to copy; 1 it could not be made; 64 a required value is missing or
# malformed.
#
set -euo pipefail

GITLAB_API="${GITLAB_API:-https://gitlab.com/api/v4}"
GITLAB_URL="${GITLAB_URL:-https://gitlab.com/onetimesecret/onetimesecret}"
RELEASE_WAIT_ATTEMPTS="${RELEASE_WAIT_ATTEMPTS:-10}"
RELEASE_WAIT_SECONDS="${RELEASE_WAIT_SECONDS:-30}"
REGISTRY="${REGISTRY:-https://ghcr.io}"
IMAGES="${IMAGES:-onetimesecret/onetimesecret onetimesecret/onetimesecret-s6 onetimesecret/onetimesecret-lite}"
ARCHIVE="${ARCHIVE:-${GH_REPO:-}/visual-baselines}"
# What a tag's manifest can be: an index for several platforms, or one image.
MANIFEST_TYPES='application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'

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
[[ "$REGISTRY" =~ ^https://[A-Za-z0-9.-]+$ ]] \
  || usage_error "REGISTRY must be an https URL with no path (got '${REGISTRY}')"
read -r -a images <<< "$IMAGES"
[ "${#images[@]}" -gt 0 ] || usage_error "IMAGES names no image repository"
for image in "${images[@]}" "$ARCHIVE"; do
  [[ "$image" =~ ^[a-z0-9]+([._/-][a-z0-9]+)*$ ]] \
    || usage_error "IMAGES and ARCHIVE name repositories in the registry (got '${image}')"
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# registry_has <repository>: 0 when the registry has TAG there, 1 when it does
# not, 2 when it could not be asked, with the reason in registry_error. It
# gives an anonymous pull token for a public repository, and the tag's
# manifest then answers 200 or 404. No other answer reads as either.
registry_error=''
registry_has() {
  local repo="$1" status token=''
  status="$(curl --silent --show-error --max-time 30 --retry 3 --output "${work}/token.json" \
    --write-out '%{http_code}' "${REGISTRY}/token?scope=repository:${repo}:pull")" || status=''
  if [ "$status" = 200 ]; then
    token="$(jq -r 'if type == "object" then .token // empty else empty end' "${work}/token.json" 2> /dev/null)" || token=''
  fi
  if [ -z "$token" ]; then
    registry_error="could not get a pull token for ${repo} from ${REGISTRY} (HTTP ${status:-none})"
    return 2
  fi
  status="$(curl --silent --show-error --max-time 30 --retry 3 --head --output /dev/null \
    --write-out '%{http_code}' -H "Authorization: Bearer ${token}" -H "Accept: ${MANIFEST_TYPES}" \
    "${REGISTRY}/v2/${repo}/manifests/${TAG}")" || status=''
  case "$status" in
    200) return 0 ;;
    404) return 1 ;;
  esac
  registry_error="could not ask ${REGISTRY} for ${repo}:${TAG} (HTTP ${status:-none})"
  return 2
}

# jq definitions that find the references in a GitLab description and write
# them as links (the header has the rule).
REFERENCES_JQ="$(
  cat << 'JQ'
# What no reference is looked for in: a code span, a Markdown link or image
# with its text and its target, an HTML tag or <autolink>, and a URL.
def passed:
  "(?<passed>"
  + "(?<!`)(?<ticks>`+)(?!`).*?(?<!`)\\k<ticks>(?!`)"
  + "|!?\\[(?:[^\\[\\]\\\\]|\\\\.|\\[[^\\[\\]]*\\])*\\]"
  + "(?:\\((?:[^()\\\\]|\\\\.|\\([^()]*\\))*\\)|\\[[^\\[\\]]*\\])"
  + "|<[A-Za-z/!?][^<>]*>"
  + "|\\b[A-Za-z][A-Za-z0-9+.-]*://[^\\s<>]*"
  + ")";
# `#` or `!` and a number, with no letter or digit on either side. After one
# it is another project's (`owner/repo#12`); after one of the other
# characters it is a URL fragment, an HTML entity or escaped.
def reference: "(?<![\\p{L}\\p{N}/&#!=?\\\\])(?<sigil>[#!])(?<n>[1-9][0-9]*)(?![\\p{L}\\p{N}])";
def tokens: passed + "|" + reference;

# The text's lines, each with whether it is in a fenced code block or is one
# of its fences.
def lines:
  foreach split("\n")[] as $line ({fence: null};
    if .fence then
      .code = true
      | "^[ \\t>]*\(.fence.mark){\(.fence.length),}[ \\t\\r]*$" as $close
      | if ($line | test($close)) then .fence = null else . end
    else
      ([$line | match("^[ \\t>]*(?<fence>`{3,}(?!.*`)|~{3,})").captures[0].string][0]) as $open
      | if $open then .code = true | .fence = {mark: $open[0:1], length: ($open | length)}
        else .code = false end
    end;
    {text: $line, code});

def group($name): .captures[] | select(.name == $name) | .string;

# The numbers of the text's `#N` references.
def numbers:
  [lines | select(.code | not) | .text | match(tokens; "g")
   | select(group("sigil") == "#") | group("n")] | unique[];

# The text with each reference as a link to $url: `!N`, and a `#N` whose
# number is in $pulls, to merge request N, and any other `#N` to issue N.
def linked($pulls; $url):
  [lines | if .code then .text else .text | gsub(tokens;
     if .passed != null then .passed
     elif .sigil == "!" or (.n as $n | $pulls | index($n)) != null
     then "[\(.sigil)\(.n)](\($url)/-/merge_requests/\(.n))"
     else "[\(.sigil)\(.n)](\($url)/-/issues/\(.n))" end) end]
  | join("\n");
JQ
)"

# imported_pulls: sets pulls to the numbers, among those of the `#N`
# references in the GitLab release's description, of the merge requests that
# GitLab imported from GitHub: a JSON array of strings. GitLab is asked for
# 50 numbers a request. 1 when it could not be asked, with the reason in
# lookup_error and pulls empty.
pulls='[]'
lookup_error=''
imported_pulls() {
  local queries query status found_pulls
  pulls='[]'
  # shellcheck disable=SC2016 # $i is jq's
  queries="$(jq -r "${REFERENCES_JQ}"' .description | [numbers] | range(0; length; 50) as $i
    | .[$i:$i + 50] | map("&iids%5B%5D=" + .) | join("")' "${work}/release.json")"
  [ -n "$queries" ] || return 0
  while IFS= read -r query; do
    status="$(curl --silent --show-error --max-time 30 --retry 3 --output "${work}/merge_requests.json" \
      --write-out '%{http_code}' \
      "${GITLAB_API}/projects/${GITLAB_PROJECT_ID}/merge_requests?per_page=100${query}")" || status=''
    # shellcheck disable=SC2016 # $pulls is jq's
    if [ "$status" != 200 ] || ! found_pulls="$(jq -c --argjson pulls "$pulls" \
      'if type == "array" then $pulls + map(select(.imported_from == "github") | .iid | tostring)
       else error("not a list") end' "${work}/merge_requests.json" 2> /dev/null)"; then
      pulls='[]'
      lookup_error="could not ask GitLab which merge requests it imported from GitHub (HTTP ${status:-none})"
      return 1
    fi
    pulls="$found_pulls"
  done <<< "$queries"
}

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

# A new page is for published images: the registry has the tag for every
# image. A registry that cannot be asked creates nothing.
if [ "$own" != true ]; then
  for image in "${images[@]}"; do
    has=0
    registry_has "$image" || has=$?
    case "$has" in
      0) ;;
      1) fail "${REGISTRY#https://}/${image}:${TAG} does not exist, so the images are not published and no release page is created. Re-run the image workflow's run for the tag, which this workflow follows; after publishing with a run started by hand, run this workflow by hand with tag ${TAG}." ;;
      *) fail "$registry_error" ;;
    esac
  done
  echo "${REGISTRY#https://} has the images of ${TAG}."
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

# The notes: the GitLab release's description with its references as links
# to GitLab, or without a release a link to the changelog at the tag, which
# every tag has.
if [ "$found" = true ]; then
  notes_from="$page"
  if ! imported_pulls; then
    echo "::warning::${lookup_error}. Each #N in the notes of ${TAG} links to GitLab issue N, and for a pull request from before the move to GitLab that link answers 404. Run this workflow by hand with tag ${TAG} to write the notes again."
  fi
  # shellcheck disable=SC2016 # $pulls and $url are jq's
  jq -r --argjson pulls "$pulls" --arg url "$GITLAB_URL" \
    "${REFERENCES_JQ}"' .description | linked($pulls; $url)' "${work}/release.json" > "${work}/notes.md"
  cat >> "${work}/notes.md" << EOF

---

This page is a copy of the [GitLab release](${page}). Development, issues and merge requests are on [GitLab](${GITLAB_URL}); this repository is a read-only mirror.
EOF
else
  notes_from="${GITLAB_URL}/-/blob/${TAG}/CHANGELOG.rst"
  echo "::warning::GitLab has no release for ${TAG} (${page}). Create it with \`bin/ci gitlab-release --tag ${TAG} --run\`, then run this workflow by hand with tag ${TAG}: the GitHub page takes its text."
  cat > "${work}/notes.md" << EOF
The changes in ${TAG} are in the [changelog](${notes_from}).

---

Development, issues and merge requests are on [GitLab](${GITLAB_URL}); this repository is a read-only mirror.
EOF
fi

if [ "$own" = true ] && [ "$found" != true ]; then
  # What the page has may be an earlier copy of a release; a link to the
  # changelog does not replace it.
  echo "The GitHub release for ${TAG} is left as it is."
elif [ "$own" = true ]; then
  gh release edit "$TAG" --notes-file "${work}/notes.md"
  echo "Updated the notes of the GitHub release for ${TAG} from ${notes_from}."
else
  flags=()
  case "$TAG" in
    *-*) flags=(--prerelease --latest=false) ;;
  esac
  gh release create "$TAG" --verify-tag --title "$TAG" \
    --notes-file "${work}/notes.md" "${flags[@]}"
  echo "Created the GitHub release for ${TAG} from ${notes_from}."
fi

# The archive of a tag is rendered once. A run that only brings the notes
# over finds it in the registry and dispatches nothing.
has=0
registry_has "$ARCHIVE" || has=$?
case "$has" in
  0)
    echo "${REGISTRY#https://}/${ARCHIVE}:${TAG} exists; the visual archive is not dispatched again."
    output "dispatch_archive=false"
    ;;
  1)
    echo "${REGISTRY#https://}/${ARCHIVE}:${TAG} does not exist; the visual archive is dispatched."
    output "dispatch_archive=true"
    ;;
  *)
    echo "::warning::${registry_error}; the visual archive is dispatched in case ${TAG} has none."
    output "dispatch_archive=true"
    ;;
esac

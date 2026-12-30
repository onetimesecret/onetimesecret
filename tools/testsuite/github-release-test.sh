#!/usr/bin/env bash
#
# tools/testsuite/github-release-test.sh
#
# Covers .github/scripts/github-release.sh and its wiring in
# .github/workflows/github-release.yml.
#
# WHAT THIS PROTECTS
#
# The product's footers link every version to its GitHub release page, and
# that page sends readers to the GitLab release of the same tag. v0.26.21
# had a GitHub page whose "Release notes" link answered 404, because nothing
# checked that the GitLab release existed. The script must copy the GitLab
# release's description. When GitLab has no release, the tag's images are
# published all the same and the footers already link to the page, so the
# script must still create it, link it to the tag's changelog, name no
# GitLab release in it, and warn. It must not replace a page it created
# earlier with that link.
# A page a person wrote must stay as written. A page this workflow created
# must take the GitLab release's current text, so an edit on GitLab can be
# brought over. A pre-release tag must not become GitHub's "latest".
# Bringing an edit over must not render the tag's visual archive again, a
# job of up to 30 minutes, while a tag with no archive must still get one
# from a second run.
# The page also tells readers which image tags to pull, and the GitLab
# release exists before the images do. The workflow can be started by hand
# for any tag, so the script must find the tag's images in the registry
# itself before it creates a page. It must not ask which run published them:
# the images of v0.27.0-rc1 and v0.27.0-rc2 came from runs of the image
# workflow started by hand, and those tags need their pages too.
# The notes name issues and merge requests as GitLab does, `#N` and `!N`.
# GitHub links a bare `#N` to its own issue or pull request N, and since the
# move to GitLab the two sites give their numbers apart: on the v0.27.0 page
# #4970 and #4967 led to pull requests that update dependencies. The script
# must write each reference as a link to GitLab, and must change nothing
# else: not code, not a link that is there already, not a URL. A `#N` from
# before the move can be a pull request, which GitLab has as merge request N
# and not as issue N, so its link must go there.
#
# gh, curl and sleep are stubs on PATH. curl answers the registry from the
# list of tags it has (the file `registry`), the request for the GitLab
# release from a queue of `<status> <body file>` lines, whose last line
# repeats, and the request for merge requests from `merge_requests.json`.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../.." && pwd)"
# shellcheck source=tools/testsuite/lib/assert.sh
source "${TEST_DIR}/lib/assert.sh"

SCRIPT="${REPO_ROOT}/.github/scripts/github-release.sh"
WORKFLOW="${REPO_ROOT}/.github/workflows/github-release.yml"
OCI_WORKFLOW="${REPO_ROOT}/.github/workflows/build-and-publish-oci-images.yml"
IMAGE_TAGS="${REPO_ROOT}/.github/scripts/image-tags.sh"
ARCHIVE_WORKFLOW="${REPO_ROOT}/.github/workflows/visual-archive.yml"
BAKE="${REPO_ROOT}/docker/bake.hcl"
RELEASE_SCRIPT="${REPO_ROOT}/tools/ci/gitlab-release.py"

# git sets GIT_DIR for a command it runs, such as a rebase's --exec. The test
# repositories below must not write to that repository.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_PREFIX

printf '%s\n' "$ASSERT_SUITE"

for file in "$SCRIPT" "$WORKFLOW" "$OCI_WORKFLOW" "$IMAGE_TAGS" "$ARCHIVE_WORKFLOW" "$BAKE" "$RELEASE_SCRIPT"; do
  if [ ! -f "$file" ]; then
    printf 'FAIL: %s not found\n' "$file" >&2
    exit 1
  fi
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/stubs"

# gh: `api .../commits/<tag>` prints STUB_TAG_SHA; any other `api` call is
# unexpected and fails. `release view` prints STUB_RELEASE_AUTHOR, or fails
# when it is empty. `release create` and `release edit` are logged, and the
# notes file they name is kept.
cat > "$WORK/stubs/gh" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RELEASE_TEST_DIR/gh.log"
case "$1 ${2:-}" in
  api\ *)
    case "$*" in
      */commits/*) printf '%s\n' "$STUB_TAG_SHA" ;;
      *) echo "gh stub: unexpected api call: $*" >&2; exit 99 ;;
    esac
    ;;
  release\ view)
    [ -n "${STUB_RELEASE_AUTHOR:-}" ] || exit 1
    printf '%s\n' "$STUB_RELEASE_AUTHOR"
    ;;
  release\ create | release\ edit)
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --notes-file ]; then cp "$2" "$RELEASE_TEST_DIR/notes.md"; fi
      shift
    done
    exit "${STUB_WRITE_STATUS:-0}"
    ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
# curl: the last argument is the URL.
#   <registry>/token?scope=repository:<repo>:pull   answers STUB_TOKEN_STATUS
#     (200) with a pull token, or exits when it is `exit`.
#   <registry>/v2/<repo>/manifests/<tag>   answers STUB_MANIFEST_STATUS when
#     set; else 401 without that token, 200 when `registry` lists
#     <repo>:<tag>, and 404 when it does not. As on ghcr.io, a tag that is
#     there answers 404 too unless the request accepts its media type: an
#     index for an image built for several platforms, one manifest for an
#     archive.
#   <api>/projects/<id>/merge_requests?...   answers STUB_LOOKUP_STATUS (200)
#     with the merge requests of `merge_requests.json` whose iid the request
#     names, or exits when it is `exit`. A file that holds no list is the
#     answer as it is.
#   anything else is the GitLab release, answered from the queue.
# Registry requests are logged in registry.log, those for merge requests in
# lookups.log, the others in curl.log.
cat > "$WORK/stubs/curl" << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
out=''
url=''
while [ "$#" -gt 0 ]; do
  if [ "$1" = --output ] && [ "$#" -gt 1 ]; then out="$2"; fi
  url="$1"
  shift
done
case "$url" in
  */token\?scope=repository:*:pull)
    printf '%s\n' "$url" >> "$RELEASE_TEST_DIR/registry.log"
    status="${STUB_TOKEN_STATUS:-200}"
    if [ "$status" = exit ]; then exit 7; fi
    if [ "$status" = 200 ]; then echo '{"token":"pull-token"}' > "$out"; else echo '{}' > "$out"; fi
    printf '%s' "$status"
    exit 0
    ;;
  */v2/*/manifests/*)
    printf '%s\n' "$url" >> "$RELEASE_TEST_DIR/registry.log"
    if [ -n "${STUB_MANIFEST_STATUS:-}" ]; then
      if [ "$STUB_MANIFEST_STATUS" = exit ]; then exit 7; fi
      printf '%s' "$STUB_MANIFEST_STATUS"
      exit 0
    fi
    case "$args" in
      *'Authorization: Bearer pull-token'*) ;;
      *) printf 401; exit 0 ;;
    esac
    name="${url#*/v2/}"
    case "${name%/manifests/*}" in
      */visual-baselines) media='application/vnd.oci.image.manifest.v1+json' ;;
      *) media='application/vnd.oci.image.index.v1+json' ;;
    esac
    case "$args" in
      *'Accept: '*"$media"*) ;;
      *) printf 404; exit 0 ;;
    esac
    if grep -qxF "${name%/manifests/*}:${name##*/manifests/}" "$RELEASE_TEST_DIR/registry"; then
      printf 200
    else
      printf 404
    fi
    exit 0
    ;;
  */merge_requests\?*)
    printf '%s\n' "$url" >> "$RELEASE_TEST_DIR/lookups.log"
    status="${STUB_LOOKUP_STATUS:-200}"
    if [ "$status" = exit ]; then exit 7; fi
    if [ "$status" = 200 ]; then
      jq -c --arg url "$url" '[$url | scan("iids%5B%5D=([0-9]+)") | .[0] | tonumber] as $iids
        | if type == "array" then map(select(.iid as $iid | $iids | index($iid))) else . end' \
        "$RELEASE_TEST_DIR/merge_requests.json" > "$out"
    else
      echo '{"message":"no answer"}' > "$out"
    fi
    printf '%s' "$status"
    exit 0
    ;;
esac
printf '%s\n' "$args" >> "$RELEASE_TEST_DIR/curl.log"
n=$(($(cat "$RELEASE_TEST_DIR/curl.count" 2> /dev/null || echo 0) + 1))
echo "$n" > "$RELEASE_TEST_DIR/curl.count"
line="$(sed -n "${n}p" "$RELEASE_TEST_DIR/queue")"
[ -n "$line" ] || line="$(tail -n 1 "$RELEASE_TEST_DIR/queue")"
read -r status body <<< "$line"
if [ "$status" = exit ]; then exit "$body"; fi
[ -z "$body" ] || cp "$RELEASE_TEST_DIR/$body" "$out"
printf '%s' "$status"
STUB
cat > "$WORK/stubs/sleep" << 'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$RELEASE_TEST_DIR/sleeps.log"
STUB
chmod +x "$WORK/stubs/gh" "$WORK/stubs/curl" "$WORK/stubs/sleep"

SHA=0123456789abcdef0123456789abcdef01234567
OTHER_SHA=89abcdef0123456789abcdef0123456789abcdef
PROJECT=4242

IMAGES=(onetimesecret/onetimesecret onetimesecret/onetimesecret-lite)
# Where visual-archive.yml pushes, for the GH_REPO of these runs.
ARCHIVE=owner/repo/visual-baselines

# Sets the tags the registry has: each argument is <repository>:<tag>.
registry_has() {
  printf '%s\n' "$@" > "$WORK/run/registry"
}

# Sets the merge requests GitLab has: each argument is <iid>:<imported_from>,
# where GitLab says `github` for a pull request it imported and `none` for a
# merge request made there.
gitlab_has_merge_requests() {
  printf '%s\n' "$@" | jq -R 'split(":") | {iid: (.[0] | tonumber), imported_from: .[1]}' \
    | jq -cs . > "$WORK/run/merge_requests.json"
}

# Sets the description of the GitLab release of <tag>.
description() { # <tag> <text>
  jq -n --arg tag "$1" --arg description "$2" '{tag_name: $tag, description: $description}' \
    > "$WORK/run/release.json"
}

# Starts a scenario: empty logs, the two images of <tag> in the registry
# and no archive, no merge request on GitLab, and the GitLab release of <tag>
# with a two-line description as the only queued response.
scenario() { # <tag>
  rm -rf "$WORK/run"
  mkdir -p "$WORK/run"
  : > "$WORK/run/gh.log"
  : > "$WORK/run/curl.log"
  : > "$WORK/run/registry.log"
  : > "$WORK/run/lookups.log"
  : > "$WORK/run/sleeps.log"
  : > "$WORK/run/output"
  jq -n --arg tag "$1" '{tag_name: $tag, description: "## Changes\n\n- One `change`. (#1)"}' > "$WORK/run/release.json"
  echo '{"message":"404 Not Found"}' > "$WORK/run/missing.json"
  echo '[]' > "$WORK/run/merge_requests.json"
  echo "200 release.json" > "$WORK/run/queue"
  registry_has "${IMAGES[@]/%/:$1}"
}
# run <tag> [<env assignments>...]: sets OUT, RC, GH (the gh calls), ASKED
# (the registry requests), LOOKUPS (the requests for merge requests), NOTES
# (the notes file a create or edit was given) and OUTPUT (GITHUB_OUTPUT).
run() {
  local tag="$1"
  shift
  OUT="$(env -u GITLAB_API -u GITLAB_URL -u REGISTRY -u IMAGES PATH="$WORK/stubs:$PATH" RELEASE_TEST_DIR="$WORK/run" \
    GITHUB_OUTPUT="$WORK/run/output" GH_TOKEN=stub GH_REPO=owner/repo GITLAB_PROJECT_ID="$PROJECT" \
    STUB_TAG_SHA="$SHA" RUN_SHA="$SHA" STUB_RELEASE_AUTHOR='' TAG="$tag" "$@" bash "$SCRIPT" 2>&1)"
  RC=$?
  GH="$(cat "$WORK/run/gh.log")"
  ASKED="$(cat "$WORK/run/registry.log")"
  LOOKUPS="$(cat "$WORK/run/lookups.log")"
  NOTES="$(cat "$WORK/run/notes.md" 2> /dev/null || true)"
  OUTPUT="$(cat "$WORK/run/output")"
}

# --- a new page --------------------------------------------------------------------

protects "the page is a copy of the GitLab release"
scenario v1.2.3
run v1.2.3
assert_eq "a tag with a GitLab release exits 0" 0 "$RC"
assert_contains "it asks GitLab for the tag's release" \
  "https://gitlab.com/api/v4/projects/${PROJECT}/releases/v1.2.3" "$(cat "$WORK/run/curl.log")"
assert_eq "it asks the registry for the tag of each image, then of the archive" \
  "$(printf 'https://ghcr.io/v2/%s/manifests/v1.2.3\n' "${IMAGES[@]}" "$ARCHIVE")" "$(grep /manifests/ <<< "$ASKED")"
assert_contains "it creates the release for the tag" "release create v1.2.3 --verify-tag --title v1.2.3 --notes-file" "$GH"
expected="$(
  cat << 'MD'
## Changes

- One `change`. ([#1](https://gitlab.com/onetimesecret/onetimesecret/-/issues/1))

---

This page is a copy of the [GitLab release](https://gitlab.com/onetimesecret/onetimesecret/-/releases/v1.2.3). Development, issues and merge requests are on [GitLab](https://gitlab.com/onetimesecret/onetimesecret); this repository is a read-only mirror.
MD
)"
assert_eq "the notes are the GitLab description, its reference a link, and a pointer to it" "$expected" "$NOTES"
assert_not_contains "a release is not marked a pre-release" "--prerelease" "$GH"
assert_eq "the visual archive is dispatched" "dispatch_archive=true" "$OUTPUT"

protects "a pre-release tag does not become the latest release"
scenario v1.2.3-rc0
run v1.2.3-rc0
assert_eq "a pre-release exits 0" 0 "$RC"
assert_contains "it is created as a pre-release" "--prerelease --latest=false" "$GH"

# --- references ------------------------------------------------------------------------

G=https://gitlab.com/onetimesecret/onetimesecret/-
I12="[#12](${G}/issues/12)"
M34="[!34](${G}/merge_requests/34)"

# reference_case <label> <a line of the description> [<the line in the notes>]:
# with no third argument the line must stay as it is.
LABELS=()
WRITTEN=()
WANTED=()
reference_case() {
  LABELS+=("$1")
  WRITTEN+=("$2")
  WANTED+=("${3-$2}")
}

reference_case "a bare #N links to GitLab's issue N" \
  'Fixed #12 for good.' "Fixed ${I12} for good."
reference_case "a bare !N links to GitLab's merge request N" \
  'Merged !34 last week.' "Merged ${M34} last week."
reference_case "references in parentheses" \
  '- One change. (#12, !34)' "- One change. (${I12}, ${M34})"
reference_case "a reference at the end of a line" \
  'See #12' "See ${I12}"
reference_case "a reference at the start of a line" \
  '#12 is fixed, and !34.' "${I12} is fixed, and ${M34}."
reference_case "a reference in a heading, whose marker stays" \
  '## Fixes for #12' "## Fixes for ${I12}"
reference_case "a reference in emphasis and in a table cell" \
  '| **#12** | _!34_ |' "| **${I12}** | _${M34}_ |"
reference_case "a task's brackets are no link" \
  '- [x] Done (#12)' "- [x] Done (${I12})"
reference_case "a pull request from before the move links to its merge request" \
  'From #40.' "From [#40](${G}/merge_requests/40)."
reference_case "a number that is an issue and a merge request made on GitLab is the issue" \
  'From #90.' "From [#90](${G}/issues/90)."
reference_case "a reference that is a link's text" \
  "[#12](${G}/issues/12) and [!34](https://example.com/thirty-four)"
reference_case "a reference in a link's text or in its target" \
  '[the fix for #12](https://example.com/fix#34) and [#12][twelve]'
reference_case "a reference in an image's text" \
  '![#12 on a phone](shot.png)'
reference_case "a reference after a link" \
  '[notes](https://example.com/notes) for #12' "[notes](https://example.com/notes) for ${I12}"
# shellcheck disable=SC2016 # Markdown's backticks, here and below
reference_case "a reference in a code span" \
  'Run `bin/ots fix #12`, then ``echo ` !34``.'
# shellcheck disable=SC2016
reference_case "a reference after a code span" \
  '`fix` closes #12' '`fix` closes '"${I12}"
reference_case "a backtick that opens no code span" \
  'A lone ` before #12' 'A lone ` before '"${I12}"
reference_case "a URL with a fragment" \
  'https://example.com/page#12, <https://example.com/#12> and www.example.com/#12'
reference_case "an HTML tag" \
  '<a href="#12">twelve</a>'
reference_case "another project's reference" \
  'delano/otto#12 and group/project!34'
reference_case "what is no reference" \
  '#abc, # 12, #12abc, #12é, a#12, é#12, &#35;, \#12, !important, done!1, #0 and #012'
reference_case "a heading marker" \
  '### 3 steps'
reference_case "a fence opens a code block" '```sh'
reference_case "a reference in a fenced code block" 'echo "#12 !34"'
reference_case "its fence closes the block" '```'
reference_case "a reference after the block" \
  'After it, #12' "After it, ${I12}"
reference_case "an indented fence of tildes opens a block" '  ~~~~'
reference_case "a shorter fence does not close it" '  ~~~'
reference_case "a reference in that block" '  #12'
reference_case "its fence closes that block" '  ~~~~'
reference_case "a reference after that block" \
  'And !34' "And ${M34}"

protects "a reference in the notes links to GitLab, and nothing else in them changes"
scenario v1.2.3
description v1.2.3 "$(printf '%s\n' "${WRITTEN[@]}")"
gitlab_has_merge_requests 34:none 40:github 90:none
run v1.2.3
assert_eq "a description with references exits 0" 0 "$RC"
mapfile -t notes_lines <<< "$NOTES"
for i in "${!LABELS[@]}"; do
  assert_eq "${LABELS[$i]}" "${WANTED[$i]}" "${notes_lines[$i]:-}"
done
assert_eq "the pointer to GitLab follows the description" "---" "${notes_lines[$((${#LABELS[@]} + 1))]:-}"
# 34 is asked for by no `#`; the 12 and 34 in code, links and URLs are no
# references.
assert_eq "GitLab is asked once, for the numbers of the #N references" \
  "https://gitlab.com/api/v4/projects/${PROJECT}/merge_requests?per_page=100&iids%5B%5D=12&iids%5B%5D=40&iids%5B%5D=90" \
  "$LOOKUPS"
assert_not_contains "and the run does not warn" "::warning::" "$OUT"

scenario v1.2.3
# shellcheck disable=SC2016
description v1.2.3 'Merged in !34. Run `fix #12`.'
run v1.2.3
assert_eq "notes with no #N ask GitLab for no merge request" "" "$LOOKUPS"
assert_contains "and their !N is a link all the same" "Merged in ${M34}. Run \`fix #12\`." "$NOTES"

scenario v1.2.3
# shellcheck disable=SC2046 # one argument a number
description v1.2.3 "$(printf '#%s ' $(seq 101 160))"
gitlab_has_merge_requests 101:github 160:github
run v1.2.3
assert_eq "60 numbers are asked for in two requests" 2 "$(wc -l < "$WORK/run/lookups.log" | tr -d ' ')"
assert_contains "a pull request named in the first request is linked" "[#101](${G}/merge_requests/101) " "$NOTES"
assert_contains "and one named in the second" "[#160](${G}/merge_requests/160)" "$NOTES"
assert_contains "the others are issues" "[#102](${G}/issues/102) " "$NOTES"

protects "a page is created, with every link to GitLab, when GitLab does not say which numbers are pull requests"
for failure in STUB_LOOKUP_STATUS=503 STUB_LOOKUP_STATUS=exit not-a-list; do
  scenario v1.2.3
  description v1.2.3 'From #40 and !34.'
  gitlab_has_merge_requests 40:github
  case "$failure" in
    not-a-list)
      echo '{"message":"401 Unauthorized"}' > "$WORK/run/merge_requests.json"
      run v1.2.3
      ;;
    *) run v1.2.3 "$failure" ;;
  esac
  assert_eq "with ${failure} the page is created" "0 1" "${RC} $(grep -c 'release create' <<< "$GH")"
  assert_contains "with ${failure} each #N links to the issue" "From [#40](${G}/issues/40) and ${M34}." "$NOTES"
  assert_contains "with ${failure} the run warns" \
    "::warning::could not ask GitLab which merge requests it imported from GitHub" "$OUT"
  assert_contains "with ${failure} the warning says how to write the notes again" \
    "Run this workflow by hand with tag v1.2.3" "$OUT"
  assert_not_contains "with ${failure} the run reports no error" "::error::" "$OUT"
done

# --- no published images ---------------------------------------------------------------

protects "no page is created for a tag whose images were not published"
# The case a run started by hand can meet: the tag is on GitHub and GitLab
# has its release, but the registry has no image for it. Such a run has no
# RUN_SHA.
scenario v1.2.3
registry_has "${IMAGES[@]/%/:v1.2.2}"
run v1.2.3 RUN_SHA=
assert_eq "tag and notes without images fails" 1 "$RC"
assert_not_contains "nothing was created" "release create" "$GH"
assert_eq "GitLab is not asked" "" "$(cat "$WORK/run/curl.log")"
assert_contains "the error says the images are missing" "the images are not published" "$OUT"
assert_contains "the error names the image" "ghcr.io/onetimesecret/onetimesecret:v1.2.3 does not exist" "$OUT"
assert_eq "nothing is dispatched" "" "$OUTPUT"

for missing in "${IMAGES[@]}"; do
  scenario v1.2.3
  grep -vxF "${missing}:v1.2.3" "$WORK/run/registry" > "$WORK/run/registry.new"
  mv "$WORK/run/registry.new" "$WORK/run/registry"
  run v1.2.3 RUN_SHA=
  assert_eq "without ${missing} nothing is created" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"
done

protects "the images count whichever run of the image workflow published them"
# v0.27.0-rc1 and v0.27.0-rc2: the tag's push run failed at the gate, and a
# run started by hand published the images. GitHub's runs are not asked for
# (the gh stub fails any such call), only the registry.
scenario v1.2.3
run v1.2.3 RUN_SHA=
assert_eq "a run started by hand creates the page once the images exist" 0 "$RC"
assert_contains "the page is created" "release create v1.2.3" "$GH"
assert_not_contains "no run of the image workflow is asked for" "actions/" "$GH"

protects "a registry that cannot be asked creates nothing"
for failure in STUB_TOKEN_STATUS=503 STUB_TOKEN_STATUS=exit STUB_MANIFEST_STATUS=500 STUB_MANIFEST_STATUS=401 \
  STUB_MANIFEST_STATUS=exit; do
  scenario v1.2.3
  run v1.2.3 RUN_SHA= "$failure"
  assert_eq "with ${failure} nothing is created" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"
  assert_not_contains "with ${failure} the images are not called unpublished" "the images are not published" "$OUT"
done
scenario v1.2.3
run v1.2.3 REGISTRY=http://ghcr.io
assert_eq "a registry address that is not https is refused" 64 "$RC"
scenario v1.2.3
run v1.2.3 'IMAGES=onetimesecret/onetimesecret ../other'
assert_eq "a name that is not an image repository is refused" 64 "$RC"

# --- no GitLab release ---------------------------------------------------------------

protects "a tag GitLab has no release for gets a page that links to its changelog"
scenario v1.2.3
echo "404 missing.json" > "$WORK/run/queue"
run v1.2.3 RELEASE_WAIT_ATTEMPTS=3
assert_eq "a missing GitLab release exits 0" 0 "$RC"
assert_eq "it asked as often as allowed" 3 "$(wc -l < "$WORK/run/curl.log" | tr -d ' ')"
assert_eq "it paused between the requests" 2 "$(wc -l < "$WORK/run/sleeps.log" | tr -d ' ')"
assert_contains "the page is created" "release create v1.2.3 --verify-tag --title v1.2.3 --notes-file" "$GH"
without_release="$(
  cat << 'MD'
The changes in v1.2.3 are in the [changelog](https://gitlab.com/onetimesecret/onetimesecret/-/blob/v1.2.3/CHANGELOG.rst).

---

Development, issues and merge requests are on [GitLab](https://gitlab.com/onetimesecret/onetimesecret); this repository is a read-only mirror.
MD
)"
assert_eq "the notes link to the changelog at the tag" "$without_release" "$NOTES"
assert_not_contains "the notes name no GitLab release" "/-/releases/" "$NOTES"
assert_contains "the run warns" "::warning::GitLab has no release for v1.2.3" "$OUT"
assert_not_contains "and reports no error" "::error::" "$OUT"
assert_contains "the warning says how to get the release's text" "bin/ci gitlab-release --tag v1.2.3 --run" "$OUT"
assert_eq "the visual archive is dispatched" "dispatch_archive=true" "$OUTPUT"

scenario v1.2.3
echo "exit 7" > "$WORK/run/queue"
run v1.2.3 RELEASE_WAIT_ATTEMPTS=2
assert_eq "a GitLab that does not answer gets the same page" "0 ${without_release}" "${RC} ${NOTES}"

scenario v1.2.3-rc0
echo "404 missing.json" > "$WORK/run/queue"
run v1.2.3-rc0 RELEASE_WAIT_ATTEMPTS=1
assert_contains "a pre-release without a GitLab release is still a pre-release" "--prerelease --latest=false" "$GH"

scenario v1.2.3
echo "404 missing.json" > "$WORK/run/queue"
registry_has "${IMAGES[@]/%/:v1.2.2}"
run v1.2.3 RUN_SHA= RELEASE_WAIT_ATTEMPTS=1
assert_eq "without the images there is still no page" "1 0" "${RC} $(grep -c 'release create' <<< "$GH")"

scenario v1.2.3
printf '%s\n' "404 missing.json" "exit 7" "200 release.json" > "$WORK/run/queue"
run v1.2.3
assert_eq "a release that appears during the wait is copied" 0 "$RC"
assert_contains "after the wait, the page is created" "release create v1.2.3" "$GH"

scenario v1.2.3
jq -n '{tag_name: "v1.2.3", description: ""}' > "$WORK/run/release.json"
run v1.2.3
assert_eq "a GitLab release with no description fails" 1 "$RC"
assert_not_contains "and creates nothing" "release create" "$GH"

scenario v1.2.3
jq -n '{tag_name: "v9.9.9", description: "another release"}' > "$WORK/run/release.json"
run v1.2.3
assert_eq "another tag's release fails" 1 "$RC"
assert_not_contains "and creates nothing" "release create" "$GH"

# --- an existing page ------------------------------------------------------------------

protects "a page a person wrote is left as written"
scenario v1.2.3
run v1.2.3 STUB_RELEASE_AUTHOR=delano
assert_eq "an existing page exits 0" 0 "$RC"
assert_not_contains "it is not edited" "release edit" "$GH"
assert_not_contains "it is not created again" "release create" "$GH"
assert_eq "GitLab is not asked" "" "$(cat "$WORK/run/curl.log")"
assert_eq "its own release event started the archive" "dispatch_archive=false" "$OUTPUT"

protects "a page this workflow created takes the GitLab release's current text"
scenario v1.2.3
run v1.2.3 'STUB_RELEASE_AUTHOR=github-actions[bot]' RUN_SHA=
assert_eq "the workflow's own page exits 0" 0 "$RC"
assert_contains "its notes are replaced" "release edit v1.2.3 --notes-file" "$GH"
assert_not_contains "it is not created again" "release create" "$GH"
assert_eq "the notes are the GitLab release's" "$expected" "$NOTES"
assert_eq "a tag with no archive has it dispatched again" "dispatch_archive=true" "$OUTPUT"
assert_eq "the registry is asked for the archive, not for the images again" \
  "https://ghcr.io/v2/${ARCHIVE}/manifests/v1.2.3" "$(grep /manifests/ <<< "$ASKED")"

protects "bringing an edit over does not render an archive that exists"
scenario v1.2.3
registry_has "${ARCHIVE}:v1.2.3"
run v1.2.3 'STUB_RELEASE_AUTHOR=github-actions[bot]' RUN_SHA=
assert_eq "the workflow's own page with an archive exits 0" 0 "$RC"
assert_contains "its notes are replaced" "release edit v1.2.3 --notes-file" "$GH"
assert_eq "the archive is not dispatched again" "dispatch_archive=false" "$OUTPUT"
scenario v1.2.3
registry_has "${IMAGES[@]/%/:v1.2.3}" "${ARCHIVE}:v1.2.3"
run v1.2.3
assert_eq "a new page for a tag that has its archive dispatches none" \
  "1 dispatch_archive=false" "$(grep -c 'release create' <<< "$GH") ${OUTPUT}"
scenario v1.2.3
registry_has "${ARCHIVE}:v1.2.2"
run v1.2.3 'STUB_RELEASE_AUTHOR=github-actions[bot]' RUN_SHA=
assert_eq "another tag's archive does not count" "dispatch_archive=true" "$OUTPUT"

protects "a page this workflow created is not replaced with the changelog link"
# The second run for a tag: the page may hold a copy of a release GitLab no
# longer answers for, or the changelog link of the first run.
scenario v1.2.3
echo "404 missing.json" > "$WORK/run/queue"
run v1.2.3 'STUB_RELEASE_AUTHOR=github-actions[bot]' RUN_SHA= RELEASE_WAIT_ATTEMPTS=2
assert_eq "the workflow's own page without a GitLab release exits 0" 0 "$RC"
assert_eq "it is neither edited nor created again" 0 "$(grep -cE 'release (edit|create)' <<< "$GH")"
assert_contains "the run warns" "::warning::GitLab has no release for v1.2.3" "$OUT"
assert_contains "the log says the page was left" "The GitHub release for v1.2.3 is left as it is." "$OUT"
assert_eq "a tag with no archive still has it dispatched" "dispatch_archive=true" "$OUTPUT"

protects "a registry that cannot be asked about the archive does not lose it"
for failure in STUB_TOKEN_STATUS=503 STUB_TOKEN_STATUS=exit STUB_MANIFEST_STATUS=500 STUB_MANIFEST_STATUS=exit; do
  scenario v1.2.3
  registry_has "${ARCHIVE}:v1.2.3"
  run v1.2.3 'STUB_RELEASE_AUTHOR=github-actions[bot]' RUN_SHA= "$failure"
  assert_eq "with ${failure} the notes are replaced and the archive is dispatched" \
    "0 1 dispatch_archive=true" "${RC} $(grep -c 'release edit' <<< "$GH") ${OUTPUT}"
  assert_contains "with ${failure} the log says why" "::warning::could not" "$OUT"
done

# --- refusals ----------------------------------------------------------------------------

protects "only a release tag at the commit the images were built from gets a page"
scenario v1.2.3
run nightly
assert_eq "a name that is not a release tag is refused" 64 "$RC"
assert_eq "before any call" "" "$GH"
scenario v1.2.3
run v1.2.3 STUB_TAG_SHA="$OTHER_SHA"
assert_eq "a tag that moved fails" 1 "$RC"
assert_not_contains "and creates nothing" "release create" "$GH"
scenario v1.2.3
run v1.2.3 GITLAB_PROJECT_ID=
assert_eq "no project id is refused" 64 "$RC"
scenario v1.2.3
run v1.2.3 STUB_WRITE_STATUS=1
assert_eq "a create that fails fails the step" 1 "$RC"
assert_eq "and dispatches nothing" "" "$OUTPUT"

# --- the workflow ----------------------------------------------------------------------------

protects "the workflow runs the script for the same GitLab project as the release gate"
workflow="$(cat "$WORKFLOW")"
assert_contains "the step runs the script" "        run: ./.github/scripts/github-release.sh" "$workflow"
assert_contains "the script is checked out" "          sparse-checkout: .github/scripts" "$workflow"
project="$(sed -nE "s/^ +GITLAB_PROJECT_ID: '([0-9]+)'$/\\1/p" "$WORKFLOW")"
assert_matches "the workflow names one GitLab project" '^[0-9]+$' "$project"
assert_eq "it is the project the image workflow's gate asks" \
  "$(sed -nE "s/^ +GITLAB_PROJECT_ID: '([0-9]+)'$/\\1/p" "$OCI_WORKFLOW")" "$project"
# shellcheck disable=SC2016 # GitHub expressions, matched as the workflow writes them
assert_contains "the tag is the image run's, or the one typed" \
  '          TAG: ${{ github.event.workflow_run.head_branch || inputs.tag }}' "$workflow"
assert_contains "the job may dispatch the archive" "  actions: write " "$workflow"
assert_contains "the archive step reads the script's output" \
  "        if: steps.create.outputs.dispatch_archive == 'true'" "$workflow"

protects "the script asks for the images the page names and the image workflow publishes"
images="$(sed -nE 's/^IMAGES="\$\{IMAGES:-([^}]+)\}"$/\1/p' "$SCRIPT")"
assert_eq "the script's images are the suite's" "${IMAGES[*]}" "$images"
# The GitLab release's description names them, and GitHub's page copies it
# (IMAGES in tools/ci/gitlab-release.py, each under onetimesecret/).
assert_eq "they are the images the release description names" "${IMAGES[*]}" \
  "$(sed -nE 's/^IMAGES = \((.*)\)$/\1/p' "$RELEASE_SCRIPT" | tr ',' '\n' | tr -d '" ' | sed 's/^/onetimesecret\//' | paste -sd ' ' -)"
# docker/bake.hcl: each target of the `ci` group pushes <registry>/onetimesecret<suffix>.
ci_targets="$(sed -nE '/^group "ci" \{$/,/^\}$/s/^ +targets = \[(.*)\]$/\1/p' "$BAKE" | tr -d '" ' | tr ',' ' ')"
pushed=''
for target in $ci_targets; do
  suffix="$(sed -nE "/^target \"${target}\" \{\$/,/^\}\$/s/^ +tags += tags\\(\"(.*)\"\\)\$/\\1/p" "$BAKE")"
  pushed="${pushed:+${pushed} }onetimesecret/onetimesecret${suffix}"
done
assert_eq "they are the images the workflow's bake group pushes" "${IMAGES[*]}" "$pushed"
assert_eq "the archive asked for is in the repository visual-archive.yml pushes to" \
  "$(sed -nE 's/^ +REF="ghcr\.io\/\$\{GITHUB_REPOSITORY\}\/([a-z-]+):\$\{TAG\}"$/\1/p' "$ARCHIVE_WORKFLOW")" \
  "$(sed -nE 's/^ARCHIVE="\$\{ARCHIVE:-\$\{GH_REPO:-\}\/([a-z-]+)\}"$/\1/p' "$SCRIPT")"
assert_contains "the registry asked is where that group pushes by default" \
  "$(sed -nE 's/^REGISTRY="\$\{REGISTRY:-https:\/\/([^}]+)\}"$/\1/p' "$SCRIPT")/onetimesecret" "$(cat "$BAKE")"

# --- the job's time limit --------------------------------------------------------------------

protects "the job is not stopped before the script has done all it may do"
# With no GitLab release the script still creates the page, after its last
# request. Each request may take its whole --max-time, so the wait alone is
# 10 x 30 s and nine pauses of 30 s: 570 s, which with the registry requests
# before it is more than the 10 minutes the job had. A job stopped there
# creates no page, and the footers link to one. The limit is checked against
# what the script's own numbers allow.
script_text="$(cat "$SCRIPT")"
attempts="$(sed -nE 's/^RELEASE_WAIT_ATTEMPTS="\$\{RELEASE_WAIT_ATTEMPTS:-([0-9]+)\}"$/\1/p' <<< "$script_text")"
pause="$(sed -nE 's/^RELEASE_WAIT_SECONDS="\$\{RELEASE_WAIT_SECONDS:-([0-9]+)\}"$/\1/p' <<< "$script_text")"
assert_matches "the script's default number of requests is read" '^[0-9]+$' "$attempts"
assert_matches "the script's default pause is read" '^[0-9]+$' "$pause"
# Every curl call of the script, as `<--max-time> <--retry, or 0> <file it
# writes to>`. Two that retry are the registry's: registry_has makes them once
# per repository. The third looks up which merge requests GitLab imported,
# with up to 50 of the description's numbers in one request.
curls="$(sed -nE 's/.*curl .*--max-time ([0-9]+)( --retry ([0-9]+))?.* --output "?([^" ]+).*/\1 \3 \4/p' <<< "$script_text" \
  | sed -E 's/^([0-9]+)  /\1 0 /')"
assert_eq "every curl call of the script has a time limit" \
  "$(grep -cE '(^|[^[:alnum:]_])curl ' <<< "$(grep -vE '^[[:space:]]*#' <<< "$script_text")")" "$(grep -c . <<< "$curls")"
wait_request=0
registry_calls=0
registry_one=0
lookup_calls=0
lookup_one=0
while read -r max_time retries file; do
  if [ "$retries" -eq 0 ]; then
    wait_request=$((wait_request + max_time))
  else
    # curl waits 1 s before the first retry and doubles the wait each time.
    longest=$(((retries + 1) * max_time + (1 << retries) - 1))
    case "$file" in
      */merge_requests.json)
        lookup_one=$((lookup_one + longest))
        lookup_calls=$((lookup_calls + 1))
        ;;
      *)
        registry_one=$((registry_one + longest))
        registry_calls=$((registry_calls + 1))
        ;;
    esac
  fi
done <<< "$curls"
assert_eq "one request of the script is the GitLab release, two are the registry's, one is the lookup" \
  "30 2 1" "${wait_request} ${registry_calls} ${lookup_calls}"
# The lookup asks once per 50 numbers. The limit leaves room for three
# requests, a description that names up to 150.
assert_contains "the lookup asks for 50 numbers a request" 'range(0; length; 50)' "$script_text"
lookups=3
# One registry_has per image, and one for the archive.
bound=$((attempts * wait_request + (attempts - 1) * pause \
  + (${#IMAGES[@]} + 1) * registry_one + lookups * lookup_one))
limit="$(sed -nE 's/^    timeout-minutes: ([0-9]+)$/\1/p' "$WORKFLOW")"
assert_matches "the job has one time limit" '^[0-9]+$' "$limit"
# Two minutes more for the checkout and the gh calls, which have no limit of
# their own in the script.
verdict=enough
[ "$((limit * 60))" -ge "$((bound + 120))" ] \
  || verdict="${limit} minutes is less than the $((bound + 120)) s the script may take"
assert_eq "the job's limit covers every request and pause of the script" enough "$verdict"

# --- the image tag a release moves -----------------------------------------------------------

protects "a pre-release never moves the image tag a release moves"
# Three places decide whether a tag is a pre-release: the GitLab release
# (tools/ci/gitlab-release.py: a tag with a suffix), this page (the script: a
# tag with a hyphen) and the image workflow, which moves `latest` and the
# line's tag for a release and `next` for a pre-release
# (.github/scripts/image-tags.sh). The workflow once read only `-rc` as a
# pre-release, so v1.2.3-beta1 would have been published as `latest` while
# both pages called it a pre-release. `docker pull ...:latest` must give the
# newest release, never a build its own page says is not for production.
tags_step="$(awk '
  /^      - name: Compute version and tags$/ { step = 1; next }
  step && /^      - name: / { exit }
  step && /^        run: \|$/ { body = 1; next }
  body { sub(/^          /, ""); print }
' "$OCI_WORKFLOW")"
# shellcheck disable=SC2016 # the text of the step
assert_contains "the step that names the image tags is read" './.github/scripts/image-tags.sh "${GITHUB_REF#refs/tags/}"' "$tags_step"
cat > "$WORK/stubs/node" << 'STUB'
#!/usr/bin/env bash
printf '%s\n' "$STUB_VERSION"
STUB
chmod +x "$WORK/stubs/node"
# A checkout with <tag> and the other tags, for the step to read.
tagged_checkout() { # <tag>...
  rm -rf "$WORK/checkout"
  mkdir -p "$WORK/checkout/.github/scripts"
  cp "$IMAGE_TAGS" "$WORK/checkout/.github/scripts/"
  git -C "$WORK/checkout" init --quiet
  git -C "$WORK/checkout" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    commit --quiet --allow-empty -m test
  local tag
  for tag in "$@"; do git -C "$WORK/checkout" -c tag.gpgsign=false tag "$tag"; done
}
# Prints the extra tags the workflow gives the images of a pushed <tag>, in a
# checkout that has the other tags too.
image_tags() { # <tag> [<other tag>...]
  tagged_checkout "$@"
  : > "$WORK/tags.output"
  (cd "$WORK/checkout" && env PATH="$WORK/stubs:$PATH" STUB_VERSION="${1#v}" GITHUB_REF="refs/tags/$1" \
    EVENT_NAME=push INPUT_VERSION_TAG='' GITHUB_OUTPUT="$WORK/tags.output" \
    bash -e -c "$tags_step") > /dev/null 2>&1 || return 1
  sed -n 's/^extra_tags=//p' "$WORK/tags.output"
}
# Prints `pre-release` when the GitLab release of <tag> is one, else `release`.
gitlab_kind() { # <tag>
  python3 - "$RELEASE_SCRIPT" "$1" << 'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("gitlab_release", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
print("release" if module.parse_tag(sys.argv[2])[1] is None else "pre-release")
PY
}
# Each suffix kind the project has tagged with (rc, RC, PRE) and the usual
# others.
while read -r tag kind moves; do
  assert_eq "${tag}: the GitLab release is a ${kind}" "$kind" "$(gitlab_kind "$tag")"
  scenario "$tag"
  run "$tag"
  page=release
  case "$GH" in *"--prerelease --latest=false"*) page=pre-release ;; esac
  assert_eq "${tag}: the GitHub page is a ${kind}" "$kind" "$page"
  assert_eq "${tag}: the images move ${moves}" "$moves" "$(image_tags "$tag")"
done << 'TAGS'
v1.2.3 release v1.2,latest
v1.2.3-rc0 pre-release next
v1.2.3-rc.1 pre-release next
v1.2.3-RC1 pre-release next
v1.2.3-beta1 pre-release next
v1.2.3-alpha.2 pre-release next
v1.2.3-PRE pre-release next
v1.2.3-1 pre-release next
TAGS

protects "a moving image tag never goes back"
# `docker pull ...:v1.2` must give the newest release of that line, and
# `latest` the newest release of all. The workflow once moved `latest` for
# every release, so a fix for an older line would have taken each install
# that follows `latest` back to that line, with a database from a newer one.
# The versions here are invented. They do not follow the project's releases.
while IFS='|' read -r tag others moves why; do
  # shellcheck disable=SC2086 # one tag per word
  assert_eq "${tag} ${why}" "$moves" "$(image_tags "$tag" $others)"
done << 'TAGS'
v1.2.2|v1.2.1 v1.2.0 v1.1.21 v1.2.2-rc1|v1.2,latest|is the newest release: its line and latest
v1.3.0|v1.2.2 v1.3.0-rc0|v1.3,latest|starts a line
v1.1.22|v1.1.21 v1.2.2|v1.1|fixes an older line: that line only
v1.1.22|v1.1.21 v1.2.0-rc1|v1.1,latest|comes before v1.2.0 is out
v1.2.1|v1.2.2||is built again after v1.2.2: nothing
v1.2.10|v1.2.9 v1.2.2|v1.2,latest|is compared as numbers
v1.2.10|v1.2.9 v1.27.2|v1.2|is not of the 1.27 line
v1.2.2-rc1|v1.2.1 v1.2.2-rc0|next|is of the next version
v1.3.0-rc0|v1.2.2|next|is of the next line
v1.1.22-rc1|v1.1.21 v1.2.2||is of an older line: nothing
v1.2.3-rc0|v1.2.2 v1.3.0-rc0||comes after a newer version's pre-release: nothing
v1.2.2-rc1|v1.2.2||is built again after its release: nothing
v1.2.2-rc1|v1.2.1 v1.2.2-rc2||is built again after rc2: nothing
v1.2.2-rc10|v1.2.1 v1.2.2-rc9|next|comes after rc9
v1.2.2|v1.2.1 v1.0.1b v1|v1.2,latest|is not compared with tags that are not versions
TAGS
tagged_checkout v1.2.1
(cd "$WORK/checkout" && ./.github/scripts/image-tags.sh v1.2.2) > /dev/null 2>&1
assert_eq "a checkout without the tag fails" 1 "$?"
(cd "$WORK/checkout" && ./.github/scripts/image-tags.sh v1.2) > /dev/null 2>&1
assert_eq "a line's own name is not a release tag" 64 "$?"
# A checkout of one commit has the pushed tag and no other, so every tag would
# be the newest.
tagged_checkout v1.1.22 v1.2.2
git clone --quiet --depth 1 --branch v1.1.22 "file://$WORK/checkout" "$WORK/shallow" 2> /dev/null
shallow="$(cd "$WORK/shallow" && "$IMAGE_TAGS" v1.1.22 2>&1)"
assert_eq "a shallow checkout fails" 1 "$?"
assert_contains "the error says that it is shallow" "this checkout is shallow" "$shallow"
build_job="$(awk '/^  build-and-publish:$/ { job = 1; next } job && /^  [a-z]/ { exit } job' "$OCI_WORKFLOW")"
assert_eq "the build checks out every tag" "fetch-depth: 0" "$(sed -nE 's/^ +(fetch-depth: .*)$/\1/p' <<< "$build_job")"
# The step must stop when the script does, or the images go out without the
# moving tags and the run is green.
rm "$WORK/checkout/.github/scripts/image-tags.sh"
(cd "$WORK/checkout" && env PATH="$WORK/stubs:$PATH" STUB_VERSION=1.2.2 GITHUB_REF=refs/tags/v1.2.2 \
  EVENT_NAME=push INPUT_VERSION_TAG='' GITHUB_OUTPUT="$WORK/tags.output" \
  bash -e -c "$tags_step") > /dev/null 2>&1 && step=passed || step=failed
assert_eq "the workflow's step fails when the script does" failed "$step"

finish

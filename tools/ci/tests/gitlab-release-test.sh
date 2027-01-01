#!/usr/bin/env bash
#
# tools/ci/tests/gitlab-release-test.sh
#
# `bin/ci gitlab-release`, in a throwaway repository with its own tags and
# changelog, against a stand-in for GitLab's Releases API on loopback. Also
# the job that calls it (.gitlab/ci/release.yml).
#
# WHAT THIS PROTECTS
#
# GitHub's release page copies the GitLab release of the same tag, and the
# product's footers link to it. v0.26.21 had a GitHub page and no GitLab
# release, because the GitLab one was written by hand. The job must create
# the release for every v* tag whose pipeline passes, and must not replace
# one a person wrote. A release without a changelog section would publish an
# empty page, v0.27.1's page came out without the Deployment Notes that
# self-hosters read before they upgrade, and a page can have a security fix
# that its first lines do not name. So a tag with no suffix that lacks its
# changelog section, its notes or its security summary fails instead, before
# any request that writes. The notes and the summary are in the tag's message,
# so a dry run finds the gap before the tag is pushed.
# GitHub publishes a tag's images only when its pipeline passes, and
# the job is the pipeline's last: what the tag lacks must fail it (exit 1),
# and a request GitLab refuses or does not answer must not (exit 75, which
# the job allows), or an outage of the Releases API holds back the images of
# a tag that is in order. The description is read by operators deciding
# whether to upgrade:
# reStructuredText left in it (double backticks, `text <url>`__, `::`) shows
# as noise on both hosts, so every section of the real CHANGELOG.rst is
# converted here and checked for leftovers.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TEST_DIR}/../../.." && pwd)"
# assert.sh is linted with tools/testsuite/, in another shellcheck run of the
# strict tier, so this run cannot follow it.
# shellcheck source=tools/testsuite/lib/assert.sh disable=SC1091
source "${REPO_ROOT}/tools/testsuite/lib/assert.sh"

BIN_CI="${REPO_ROOT}/bin/ci"
SCRIPT="${REPO_ROOT}/tools/ci/gitlab-release.py"
RELEASE_JOBS="${REPO_ROOT}/.gitlab/ci/release.yml"
ROOT_CONFIG="${REPO_ROOT}/.gitlab-ci.yml"
RULES="${REPO_ROOT}/.gitlab/ci/rules.yml"
WORK="$(mktemp -d)"
SERVER_PID=''
cleanup() {
  [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2> /dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

printf '%s\n' "$ASSERT_SUITE"

# --- a repository with release tags ------------------------------------------------
#
#   v1.0.0      a release with a changelog section, Deployment Notes and no security fix
#   v1.0.0-rc9  an annotated tag of the same commit, made on 2026-01-02
#   v1.1.0-rc1  a pre-release with no section for 1.1.0 yet
#   v1.1.0-rc2  a pre-release with the 1.1.0 section
#   v1.1.0-rc3  the same, with Deployment Notes in its message
#   v1.1.0      the release, with the 1.1.0 section, a security summary and Deployment Notes
#   v1.2.0      a release with notes, whose changelog has no section for it
#   v1.3.0      a lightweight tag with neither
#   v1.4.0      a release with a section, and a message with no notes
#   v1.4.1      a message with the notes' heading and no text
#   v1.4.2      a message that lost its headings to git's default cleanup
#   v1.4.3      a lightweight tag of a commit whose message has the notes
#   v1.4.4      a signed tag with notes
#   v1.4.5      empty Deployment Notes followed by another section
#   v1.4.6      a release made on another branch, as main's are
#   v1.5.0-rc1  a pre-release whose history does not contain v1.4.6

REPO="${WORK}/repo"
mkdir -p "$REPO"
repo_git() {
  git -C "$REPO" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false \
    -c tag.gpgsign=false -c init.defaultBranch=main "$@"
}
commit_and_tag() { # <tag>
  repo_git add -A
  repo_git commit --quiet --allow-empty -m "$1"
  repo_git tag "$1"
}
# release_tag <tag> [<git tag option>...]: an annotated tag of a new commit,
# with its message from stdin.
release_tag() {
  local tag="$1"
  shift
  repo_git add -A
  repo_git commit --quiet --allow-empty -m "$tag"
  repo_git tag -a "$@" -F - "$tag"
}

changelog_head() {
  cat << 'RST'
CHANGELOG
=========

All notable changes are documented here, in the format of
`Keep a Changelog <https://keepachangelog.com/en/1.1.0/>`__.

.. raw:: html

   <!--scriv-insert-here-->

RST
}
section_1_0_0() {
  cat << 'RST'
.. _changelog-1.0.0:

1.0.0 — 2026-01-01
==================

Fixed
-----

- The first fix, written over
  two lines. (#1)

`Contribution records <https://example.com/compare/v0.9.0...v1.0.0>`__.

RST
}
section_1_1_0() {
  cat << 'RST'
.. _changelog-1.1.0:

1.1.0 — 2026-02-01
==================

Added
-----

- Set ``NEW_SETTING=true`` to turn it on. See the
  `upgrade guide <https://example.com/upgrading>`__. (#2, !3)
- Existing installs run a migration before resuming
  traffic::

      bin/ots migrate --run one
      bin/ots migrate --run two

  (#4)

Security
--------

- Updated ``rack`` for GHSA-aaaa-bbbb-cccc.

`Contribution records <https://example.com/compare/v1.0.0...v1.1.0>`__.

RST
}

section() { # <version>: a section with one entry
  cat << RST
.. _changelog-$1:

$1 — 2026-03-01
==================

Fixed
-----

- A fix.

RST
}
message() { # a tag's message with Deployment Notes
  cat << 'MD'
Release

This line is above the notes.

Security: Moderate
Affects: installs with `NEW_SETTING`,
  v0.9.0 to v1.0.0
Upgrade: steps

## Deployment Notes

> [!IMPORTANT]
> Set `NEW_SETTING` before you start this version. (!3)

### Rollback

```bash
# Start v1.0.0
bin/ots version
```
MD
}

# The security summary of a release with no fix.
no_fix=$'Security: none\nUpgrade: no steps\n\n'

repo_git init --quiet
{
  changelog_head
  section_1_0_0
} > "${REPO}/CHANGELOG.rst"
release_tag v1.0.0 --cleanup=whitespace <<< $'\xef\xbb\xbf'"${no_fix}"$'## Deployment Notes\n\nThere are no steps for this release.'
GIT_COMMITTER_DATE='2026-01-02T03:04:05+01:00' repo_git tag -a -m 'release candidate' v1.0.0-rc9 'v1.0.0^{commit}'
commit_and_tag v1.1.0-rc1
{
  changelog_head
  section_1_1_0
  section_1_0_0
} > "${REPO}/CHANGELOG.rst"
commit_and_tag v1.1.0-rc2
message | release_tag v1.1.0-rc3 --cleanup=whitespace
message | release_tag v1.1.0 --cleanup=whitespace
message | release_tag v1.2.0 --cleanup=whitespace
commit_and_tag v1.3.0
{
  changelog_head
  for version in 1.4.5 1.4.4 1.4.3 1.4.2 1.4.1 1.4.0; do section "$version"; done
  section_1_0_0
} > "${REPO}/CHANGELOG.rst"
release_tag v1.4.0 <<< 'Release v1.4.0'
release_tag v1.4.1 --cleanup=whitespace <<< $'Release v1.4.1\n\n## Deployment Notes\n\n'
message | release_tag v1.4.2
repo_git commit --quiet --allow-empty --cleanup=whitespace -m "$(message)"
repo_git tag v1.4.3
# A signature is part of the message git stores. `git tag -s` needs a key, so
# the tag object is written as git would write it.
repo_git update-ref refs/tags/v1.4.4 "$(
  {
    printf 'object %s\ntype commit\ntag v1.4.4\ntagger test <test@example.com> 1767225600 +0000\n\n' \
      "$(repo_git rev-parse HEAD)"
    message
    printf -- '-----BEGIN PGP SIGNATURE-----\n\nbm90IGEgc2lnbmF0dXJl\n-----END PGP SIGNATURE-----\n'
  } | repo_git hash-object -t tag -w --stdin
)"
release_tag v1.4.5 --cleanup=whitespace <<< $'## Deployment Notes\n\n## Changes\n\nA fix.'
repo_git checkout --quiet -b release
message | release_tag v1.4.6 --cleanup=whitespace
repo_git checkout --quiet -
commit_and_tag v1.5.0-rc1

# --- a stand-in for the Releases API ----------------------------------------------
#
# Answers GET .../releases/<tag> with STUB_GET (a status; 200 carries the
# tag's release) and POST .../releases with STUB_POST, and logs each request
# as one JSON line. The status `drop` closes the connection with no answer.
# `cut<status>` answers with that status and closes the connection before the
# body it announced is complete.

REQUESTS="${WORK}/requests.jsonl"
PORT_FILE="${WORK}/port"
cat > "${WORK}/api.py" << 'PY'
import http.server
import json
import sys

log, port_file, state_file = sys.argv[1:4]


class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length).decode("utf-8")
        with open(log, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({
                "method": self.command,
                "path": self.path,
                "job_token": self.headers.get("JOB-TOKEN"),
                "private_token": self.headers.get("PRIVATE-TOKEN"),
                "body": body,
            }) + "\n")
        with open(state_file, encoding="utf-8") as handle:
            get_status, post_status = handle.read().split()
        status = get_status if self.command == "GET" else post_status
        if status == "drop":
            return
        if status.startswith("cut"):
            self.send_response(int(status[3:]))
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", "4096")
            self.end_headers()
            self.wfile.write(b'{"message": "st')
            return
        status = int(status)
        tag = self.path.rsplit("/", 1)[-1]
        payload = json.dumps({"tag_name": tag} if status in (200, 201) else {"message": "stub"})
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(payload.encode("utf-8"))

    do_GET = answer
    do_POST = answer

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w", encoding="utf-8") as handle:
    handle.write(str(server.server_address[1]))
server.serve_forever()
PY
STATE="${WORK}/state"
echo "404 201" > "$STATE"
python3 "${WORK}/api.py" "$REQUESTS" "$PORT_FILE" "$STATE" &
SERVER_PID=$!
for _ in $(seq 1 50); do
  [ -s "$PORT_FILE" ] && break
  sleep 0.1
done
if [ ! -s "$PORT_FILE" ]; then
  printf 'FAIL: the API stand-in did not start\n' >&2
  exit 1
fi
API="http://127.0.0.1:$(cat "$PORT_FILE")/api/v4"

# run <GET status> <POST status> <env assignments...> -- <arguments...>: sets
# OUT (stdout and stderr), RC, and REQUESTED (the requests of this run).
run() {
  echo "$1 $2" > "$STATE"
  shift 2
  local -a assignments=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    assignments+=("$1")
    shift
  done
  shift
  : > "$REQUESTS"
  OUT="$(cd "$REPO" && env -u CI_COMMIT_TAG -u CI_JOB_TOKEN -u GITLAB_TOKEN -u CI_PROJECT_ID \
    -u http_proxy -u HTTP_PROXY -u https_proxy -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
    NO_PROXY=127.0.0.1 CI_API_V4_URL="$API" CI_PROJECT_URL=https://gitlab.example/group/project \
    "${assignments[@]}" "$BIN_CI" gitlab-release "$@" 2>&1)"
  RC=$?
  REQUESTED="$(cat "$REQUESTS")"
}
methods() { jq -r '.method' <<< "$REQUESTED" | paste -sd ' ' -; }

# --- the description ------------------------------------------------------------------

protects "a release's description is its security summary, its Deployment Notes, then its changelog section as Markdown"
run 404 201 -- --tag v1.1.0
assert_eq "a dry run exits 0" 0 "$RC"
assert_eq "a dry run sends no request" "" "$REQUESTED"
expected="$(
  cat << 'MD'
- **Security fix:** Moderate severity. Affects: installs with `NEW_SETTING`, v0.9.0 to v1.0.0
- **Upgrade:** Read the upgrade notes before you change the version.

## Deployment Notes

> [!IMPORTANT]
> Set `NEW_SETTING` before you start this version. (!3)

### Rollback

```bash
# Start v1.0.0
bin/ots version
```

## Changes

### Added

- Set `NEW_SETTING=true` to turn it on. See the [upgrade guide](https://example.com/upgrading). (#2, !3)
- Existing installs run a migration before resuming traffic:

  ```
  bin/ots migrate --run one
  bin/ots migrate --run two
  ```

  (#4)

### Security

- Updated `rack` for GHSA-aaaa-bbbb-cccc.

## Container images

Published to GHCR and Docker Hub once the image workflow for the tag completes.

| Image | GHCR | Docker Hub |
| --- | --- | --- |
| `onetimesecret` | [`ghcr.io/onetimesecret/onetimesecret:v1.1.0`](https://github.com/onetimesecret/onetimesecret/pkgs/container/onetimesecret) | [`docker.io/onetimesecret/onetimesecret:v1.1.0`](https://hub.docker.com/r/onetimesecret/onetimesecret/tags?name=v1.1.0) |
| `onetimesecret-lite` | [`ghcr.io/onetimesecret/onetimesecret-lite:v1.1.0`](https://github.com/onetimesecret/onetimesecret/pkgs/container/onetimesecret-lite) | [`docker.io/onetimesecret/onetimesecret-lite:v1.1.0`](https://hub.docker.com/r/onetimesecret/onetimesecret-lite/tags?name=v1.1.0) |

[Changelog](https://gitlab.example/group/project/-/blob/v1.1.0/CHANGELOG.rst) · [Contribution records](https://gitlab.example/group/project/-/compare/v1.0.0...v1.1.0)
MD
)"
dry_run_note="bin/ci gitlab-release: dry run, nothing was created. Add --run to create the release."
assert_eq "the description of v1.1.0, then a note that nothing was created" "${expected}"$'\n'"${dry_run_note}" "$OUT"

protects "only --run creates a release"
run 404 201 CI_JOB_TOKEN=job-token GITLAB_TOKEN=personal-token -- --tag v1.1.0
assert_eq "with both tokens and no --run, no request is sent" "0 " "${RC} ${REQUESTED}"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --dry-run
assert_eq "--dry-run is not an option any more" "64 " "${RC} ${REQUESTED}"

protects "a pre-release says so, reads the section of its version, and follows the pre-release before it"
run 404 201 -- --tag v1.1.0-rc2
assert_eq "v1.1.0-rc2 exits 0" 0 "$RC"
assert_eq "v1.1.0-rc2 opens with the warning" "**Release candidate.** Not for production." "$(head -n 1 <<< "$OUT")"
assert_contains "v1.1.0-rc2 has the 1.1.0 section" "- Updated \`rack\` for GHSA-aaaa-bbbb-cccc." "$OUT"
assert_contains "v1.1.0-rc2 follows v1.1.0-rc1" "/-/compare/v1.1.0-rc1...v1.1.0-rc2)" "$OUT"
assert_not_contains "v1.1.0-rc2 has no notes yet" "Deployment Notes" "$OUT"
assert_not_contains "nor a security summary" "Security fix:" "$OUT"
run 404 201 -- --tag v1.1.0-rc3
assert_eq "v1.1.0-rc3 exits 0" 0 "$RC"
assert_eq "v1.1.0-rc3 has the notes in its message, below the warning" \
  "**Release candidate.** Not for production.|## Deployment Notes" "$(grep -E '^(\*\*Release|## Deployment)' <<< "$OUT" | paste -sd '|' -)"
assert_contains "and the security summary above them" "- **Security fix:** Moderate severity." "$(sed '/^## /q' <<< "$OUT")"
run 404 201 -- --tag v1.1.0-rc1
assert_eq "a pre-release with no section exits 0" 0 "$RC"
assert_not_contains "v1.1.0-rc1 has no Changes heading" "## Changes" "$OUT"
assert_contains "v1.1.0-rc1 follows v1.0.0" "/-/compare/v1.0.0...v1.1.0-rc1)" "$OUT"
run 404 201 -- --tag v1.5.0-rc1
assert_eq "v1.5.0-rc1 exits 0" 0 "$RC"
assert_contains "v1.5.0-rc1 follows v1.4.6, a release its history does not contain" \
  "/-/compare/v1.4.6...v1.5.0-rc1)" "$OUT"
run 404 201 -- --tag v1.0.0
assert_contains "an annotated tag accepts the same byte order mark as --notes" "- **Security fix:** None." "$OUT"
assert_not_contains "the first release has no comparison" "Contribution records" "$OUT"
assert_contains "a wrapped item is one line" "- The first fix, written over two lines. (#1)" "$OUT"

protects "the tag comes from the pipeline when no option names it"
run 404 201 CI_COMMIT_TAG=v1.0.0 --
assert_eq "CI_COMMIT_TAG is read" 0 "$RC"
assert_contains "CI_COMMIT_TAG's release is described" "ghcr.io/onetimesecret/onetimesecret:v1.0.0" "$OUT"

# --- refusals ---------------------------------------------------------------------------

protects "a release without a changelog section is not created"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.2.0 --run
assert_eq "v1.2.0 fails" 1 "$RC"
assert_contains "the error names the missing section" "has no section for 1.2.0" "$OUT"
assert_eq "nothing was created" "GET" "$(methods)"

protects "a release without Deployment Notes is not created"
no_notes="has no '### Upgrading a self-hosted instance' line with text below it"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.4.0 --run
assert_eq "v1.4.0 fails" 1 "$RC"
assert_contains "the error names the tag's message" "the message of tag v1.4.0 ${no_notes}" "$OUT"
assert_contains "and the option that keeps the headings" "--cleanup=whitespace" "$OUT"
assert_eq "nothing was created" "GET" "$(methods)"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.4.1 --run
assert_eq "a heading with no text fails" "1 GET" "${RC} $(methods)"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.4.5 --run
assert_eq "a following Changes section cannot supply the missing notes" "1 GET" "${RC} $(methods)"
assert_contains "the error names the empty section" "$no_notes" "$OUT"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.4.2 --run
assert_eq "a message whose headings git removed fails" "1 GET" "${RC} $(methods)"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.4.3 --run
assert_eq "the message of a lightweight tag's commit is not the tag's" "1 GET" "${RC} $(methods)"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.3.0 --run
assert_eq "a tag with neither fails" "1 GET" "${RC} $(methods)"
assert_contains "the error names the missing section" "has no section for 1.3.0" "$OUT"
assert_contains "and the missing notes with it" "the message of tag v1.3.0 ${no_notes}" "$OUT"
run 404 201 -- --tag v1.4.0
assert_eq "a dry run finds it before the tag is pushed" 1 "$RC"

protects "the tag template keeps grouped checks and rollback above the changelog"
template="${REPO_ROOT}/tools/ci/release-notes.md"
run 404 201 -- --tag v1.4.0 --notes "$template"
assert_eq "the author must fill in the summary" 1 "$RC"
sed -e 's/^Security:.*/Security: moderate/' -e 's/^Affects:.*/Affects: all installs/' \
  -e 's/^Upgrade:.*/Upgrade: steps/' "$template" > "${WORK}/filled.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/filled.md"
assert_eq "the completed summary passes validation" 0 "$RC"
expected_summary=$'- **Security fix:** Moderate severity. Affects: all installs\n- **Upgrade:** Read the upgrade notes before you change the version.'
assert_eq "summary precedes the complete upgrade section" \
  "${expected_summary}"$'\n\n'"$(sed -n '/^### Upgrading/,$p' "$template")" "${OUT%%$'\n\n## Changes'*}"
printf '%s### Upgrading a self-hosted instance\n\n### Fixed\n\nA fix.\n' "$no_fix" > "${WORK}/nested.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/nested.md"
assert_eq "a sibling heading cannot supply missing upgrade notes" 1 "$RC"
printf '%s### Upgrading a self-hosted instance\n\n#### Rollback\n\nStart the previous version.\n' "$no_fix" > "${WORK}/nested.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/nested.md"
assert_eq "level-four instructions count as upgrade notes" 0 "$RC"

protects "nested headings can introduce deployment instructions"
printf '%s## Deployment Notes\n\n### Rollback\n\n# Changes\n\nA fix.\n' "$no_fix" > "${WORK}/nested.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/nested.md"
assert_eq "an empty subsection before a top-level heading fails" 1 "$RC"
assert_not_contains "and only for that" "security summary" "$OUT"
printf '%s## Deployment Notes\n\n### Rollback\n\nStart the previous version.\n' "$no_fix" > "${WORK}/nested.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/nested.md"
assert_eq "instructions under Rollback are accepted" 0 "$RC"
assert_contains "the subsection is preserved" "$(sed -n '/^## /,$p' "${WORK}/nested.md")" "$OUT"

protects "a release says at the top of its page whether it has a security fix"
# The summary makes the person who tags answer the question. It is read from
# a file here; the tag's own message takes the same path.
notes_text=$'## Deployment Notes\n\nThere are no steps.\n'
security() { # <tag> <security summary>: a dry run with it above the notes
  printf 'Release\n\n%s\n\n%s' "$2" "$notes_text" > "${WORK}/security.md"
  run 404 201 -- --tag "$1" --notes "${WORK}/security.md"
}
refused() { # <what> <tag> <security summary> <text in the error>
  security "$2" "$3"
  assert_eq "$1 fails" 1 "$RC"
  assert_contains "$1: the error says why" "$4" "$OUT"
}
for severity in low moderate high critical; do
  security v1.4.0 "Security: ${severity}"$'\nAffects: all installs before v1.4.0\nUpgrade: no steps'
  assert_eq "${severity} opens the page" "0 - **Security fix:** ${severity^} severity. Affects: all installs before v1.4.0" \
    "${RC} $(head -n 1 <<< "$OUT")"
done
refused "a message with no security summary" v1.4.0 'Release text.' "'Security:' must be one of: none, low, moderate, high, critical"
refused "an unknown severity" v1.4.0 $'Security: yes\nAffects: all\nUpgrade: steps' "'Security:' must be one of"
refused "a severity with no Affects line" v1.4.0 $'Security: high\nUpgrade: steps' "'Affects:' must name"
refused "an empty Affects line" v1.4.0 $'Security: high\nAffects:\nUpgrade: steps' "'Affects:' must name"
refused "no fix with an Affects line" v1.4.0 $'Security: none\nAffects: all\nUpgrade: steps' "'Security:' is none"
refused "a missing Upgrade line" v1.4.0 'Security: none' "'Upgrade:' must be one of: no steps, steps"
refused "an unknown Upgrade value" v1.4.0 $'Security: none\nUpgrade: maybe' "'Upgrade:' must be one of"
refused "a second Security line" v1.4.0 $'Security: none\nUpgrade: steps\n\nSecurity: high' "more than one 'Security:' line"
refused "text on the line after the severity" v1.4.0 $'Security: none\nand more\nUpgrade: steps' "'Security:' must be one of"
refused "no fix beside a changelog Security category" v1.1.0 $'Security: none\nUpgrade: steps' "has a Security category"
refused "a list under Affects" v1.4.0 $'Security: high\nAffects: these:\n- full mode\nUpgrade: steps' "the page would not show: '- full mode'"
refused "a second paragraph" v1.4.0 $'Security: high\nAffects: all\nUpgrade: steps\n\nNot simple mode.' "the page would not show: 'Not simple mode.'"
refused "a heading right after a line" v1.4.0 $'Security: none\nUpgrade: steps\n# Title' "the page would not show: '# Title'"
security v1.4.0 $'  **security:** HIGH.\n  Affects: installs in full mode,\n  and with SSO\n\n**Upgrade**: No steps.'
assert_eq "case, bold, indents, a final period and a wrapped line are accepted" \
  "0 - **Security fix:** High severity. Affects: installs in full mode, and with SSO|- **Upgrade:** Change the version. There are no other steps." \
  "${RC} $(head -n 2 <<< "$OUT" | paste -sd '|' -)"
security v1.4.0 $'Security: none\nAffects:\nUpgrade: no steps'
assert_eq "an empty Affects line is accepted when there is no fix" 0 "$RC"
printf '\xef\xbb\xbf%s%s' "$no_fix" "$notes_text" > "${WORK}/security.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/security.md"
assert_eq "a byte order mark before the first line is accepted" 0 "$RC"
printf '%s\nSecurity: high\nAffects: all\nUpgrade: steps\n' "$notes_text" > "${WORK}/security.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/security.md"
assert_eq "a security summary below the notes' heading does not count" 1 "$RC"
assert_contains "the error says where they go" "security summary above the Deployment Notes" "$OUT"
run 404 201 -- --tag v1.3.0
assert_contains "a tag with nothing names the missing summary too" "the message of tag v1.3.0 needs a valid security summary" "$OUT"
security v1.1.0-rc2 'Release text.'
assert_eq "a pre-release needs no security summary" 0 "$RC"
refused "a pre-release with a summary that is not valid" v1.1.0-rc2 'Security: high' "'Affects:' must name"
printf 'Security: low\nAffects: all\nUpgrade: steps\n' > "${WORK}/security.md"
run 404 201 -- --tag v1.1.0-rc2 --notes "${WORK}/security.md"
assert_eq "a pre-release cannot point to notes it does not have" 1 "$RC"
assert_contains "the error says that the steps are missing" "there are no Deployment Notes with the steps" "$OUT"

protects "a signature is not part of the notes"
run 404 201 -- --tag v1.4.4
assert_eq "a signed tag's notes are found" "0 ## Deployment Notes" "${RC} $(grep -m 1 '^## ' <<< "$OUT")"
assert_not_contains "its signature is left out" "SIGNATURE" "$OUT"

protects "a tag pushed without its notes is released with --notes, and the job then passes"
printf 'Release v1.4.0\n\n%s## Deployment Notes\n\nWritten after the tag.\n' "$no_fix" > "${WORK}/late.md"
run 404 201 GITLAB_TOKEN=personal-token -- --tag v1.4.0 --notes "${WORK}/late.md" --run
assert_eq "the release is created" "0 GET POST" "${RC} $(methods)"
assert_eq "its page opens with the security summary and the notes in that file" \
  "- **Security fix:** None.|- **Upgrade:** Change the version. There are no other steps.||## Deployment Notes||Written after the tag." \
  "$(jq -r 'select(.method == "POST").body | fromjson | .description' <<< "$REQUESTED" | head -n 6 | paste -sd '|' -)"
run 200 201 CI_JOB_TOKEN=job-token -- --tag v1.4.0 --run
assert_eq "the job, run again, finds it" "0 GET" "${RC} $(methods)"
printf 'Set a setting.\n' > "${WORK}/bare.md"
run 404 201 -- --tag v1.4.0 --notes "${WORK}/bare.md"
assert_eq "a file without the notes' heading is refused" 1 "$RC"
assert_contains "the error names the file" "the file given with --notes ${no_notes}" "$OUT"
run 404 201 GITLAB_TOKEN=personal-token -- --tag v1.4.0 --notes "${WORK}/none.md" --run
assert_eq "a file that cannot be read is a usage error" 64 "$RC"
assert_eq "and sends no request" "" "$REQUESTED"

protects "only a release tag in this clone is released"
run 404 201 CI_JOB_TOKEN=job-token -- --tag nightly --run
assert_eq "a name that is not a release tag fails" 1 "$RC"
assert_eq "and sends no request" "" "$REQUESTED"
run 404 201 CI_JOB_TOKEN=job-token -- --tag v9.9.9 --run
assert_eq "a tag the clone does not have fails" 1 "$RC"
assert_eq "and creates nothing" "GET" "$(methods)"
run 404 201 -- --run
assert_eq "no tag is a usage error" 64 "$RC"
run 404 201 -- --tag v1.0.0 --run
assert_eq "no token fails" 1 "$RC"
assert_eq "no token sends no request" "" "$REQUESTED"

protects "publishing requires the full --run option"
for option in --r --ru; do
  run 404 201 CI_JOB_TOKEN=job-token -- --tag v1.1.0 "$option"
  assert_eq "$option is a usage error" 64 "$RC"
  assert_eq "$option sends no request" "" "$REQUESTED"
done

# --- the API ------------------------------------------------------------------------------

protects "the job creates the release once, with the job token"
run 404 201 CI_JOB_TOKEN=job-token CI_PROJECT_ID=42 -- --tag v1.1.0 --run
assert_eq "creating exits 0" 0 "$RC"
assert_eq "it looks, then creates" "GET POST" "$(methods)"
assert_eq "it looks for the tag's release" "/api/v4/projects/42/releases/v1.1.0" "$(jq -r 'select(.method == "GET").path' <<< "$REQUESTED")"
created="$(jq -c 'select(.method == "POST")' <<< "$REQUESTED")"
assert_eq "it posts to the project's releases" "/api/v4/projects/42/releases" "$(jq -r '.path' <<< "$created")"
assert_eq "it sends the job token" "job-token" "$(jq -r '.job_token' <<< "$created")"
assert_eq "the release is named after the tag" "v1.1.0 v1.1.0" "$(jq -r '.body | fromjson | "\(.name) \(.tag_name)"' <<< "$created")"
assert_eq "the description is the dry run's" "$expected" "$(jq -r '.body | fromjson | .description' <<< "$created")"
assert_not_contains "the token is not printed" "job-token" "$OUT"

assert_eq "a job leaves the release's date to GitLab" "false" "$(jq -r '.body | fromjson | has("released_at")' <<< "$created")"

run 404 201 GITLAB_TOKEN=personal-token -- --tag v1.1.0-rc2 --run
assert_eq "outside a job, a personal token is sent" "personal-token" "$(jq -r 'select(.method == "POST").private_token' <<< "$REQUESTED")"

protects "a release created outside a job is dated at its tag, not at the run"
# GitLab lists releases by this date. Without it, the release of an older
# tag created today is listed as the newest.
assert_eq "a tag with no date of its own is dated at its commit" \
  "$(repo_git log -1 --format=%cI v1.1.0-rc2)" "$(jq -r 'select(.method == "POST").body | fromjson | .released_at' <<< "$REQUESTED")"
run 404 201 GITLAB_TOKEN=personal-token -- --tag v1.0.0-rc9 --run
# An offset other than zero: git writes zero as `Z` or as `+00:00`, by version.
assert_eq "an annotated tag is dated when it was made" \
  "2026-01-02T03:04:05+01:00" "$(jq -r 'select(.method == "POST").body | fromjson | .released_at' <<< "$REQUESTED")"

protects "a release that exists is left alone"
run 200 201 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "an existing release exits 0" 0 "$RC"
assert_eq "an existing release is not written" "GET" "$(methods)"
assert_contains "the log says it was left" "already exists; leaving it as is" "$OUT"
run 404 409 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a release created meanwhile exits 0" 0 "$RC"

protects "a request GitLab refuses or does not answer has its own exit status"
exit_gitlab="$(sed -n 's/^EXIT_GITLAB = \([0-9]*\)$/\1/p' "$SCRIPT")"
assert_eq "the status is 75" 75 "$exit_gitlab"
run 404 403 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a refused create exits with it" "$exit_gitlab" "$RC"
assert_contains "the error has the status" "HTTP 403" "$OUT"
assert_contains "the log says the tag is in order" "v1.1.0 can be released" "$OUT"
run 500 201 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a failed lookup exits with it" "$exit_gitlab" "$RC"
assert_eq "and creates nothing" "GET" "$(methods)"
run drop 201 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a lookup with no answer exits with it" "$exit_gitlab GET" "${RC} $(methods)"
run 404 drop CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a create with no answer exits with it" "$exit_gitlab GET POST" "${RC} $(methods)"
assert_not_contains "no answer is not a crash" "Traceback" "$OUT"
assert_not_contains "the token is not printed" "job-token" "$OUT"
# A proxy or load balancer in front of GitLab can send the status line of an
# error and close the connection before the body is complete. The status
# shows that GitLab's side failed, so the tag's images must not be held back.
run cut502 201 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a failed lookup whose body is cut short exits with it" "$exit_gitlab GET" "${RC} $(methods)"
assert_contains "the error has the status of the answer" "HTTP 502" "$OUT"
assert_contains "the log says the tag is in order" "v1.1.0 can be released" "$OUT"
assert_not_contains "a body cut short is not a crash" "Traceback" "$OUT"
run 404 cut500 CI_JOB_TOKEN=job-token -- --tag v1.1.0 --run
assert_eq "a refused create whose body is cut short exits with it" "$exit_gitlab GET POST" "${RC} $(methods)"
assert_contains "the error has the status of that answer" "HTTP 500" "$OUT"
assert_not_contains "nor is that one a crash" "Traceback" "$OUT"
assert_not_contains "the token is still not printed" "job-token" "$OUT"

protects "a tag that cannot be released fails as one, whatever GitLab answers"
# The lookup comes before the tag is read. If its failure decided the exit
# status, a tag with no changelog section would pass the pipeline with a
# warning while GitLab was down, and GitHub would publish its images.
for lookup in 500 drop; do
  run "$lookup" 201 CI_JOB_TOKEN=job-token -- --tag v1.2.0 --run
  assert_eq "no section and a lookup answered ${lookup} exits 1" 1 "$RC"
  assert_contains "with ${lookup} the error names the missing section" "has no section for 1.2.0" "$OUT"
  run "$lookup" 201 CI_JOB_TOKEN=job-token -- --tag v1.4.0 --run
  assert_eq "no notes and a lookup answered ${lookup} exits 1" 1 "$RC"
  run "$lookup" 201 CI_JOB_TOKEN=job-token -- --tag v9.9.9 --run
  assert_eq "a tag the clone does not have and a lookup answered ${lookup} exits 1" 1 "$RC"
done

# --- the real changelog ---------------------------------------------------------------------

protects "no section of CHANGELOG.rst leaves reStructuredText in a description"
leftovers="$(
  python3 - "$SCRIPT" "${REPO_ROOT}/CHANGELOG.rst" << 'PY'
import importlib.util
import re
import sys

spec = importlib.util.spec_from_file_location("gitlab_release", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
changelog = open(sys.argv[2], encoding="utf-8").read()
versions = [m.group(1) for m in map(module.ANCHOR_RE.match, changelog.splitlines()) if m]
print(f"sections {len(versions)}")
for version in versions:
    markdown = module.rst_to_markdown(module.changelog_section(changelog, version))
    if not markdown.startswith("### "):
        print(f"{version}: does not open with a category heading")
    fenced = False
    for line in markdown.splitlines():
        if line.strip() == "```":
            fenced = not fenced
        elif not fenced and re.search(r"``|`__|::$|^\.\. |^[-=~^]{4,}$|Contribution records", line):
            print(f"{version}: {line[:100]}")
PY
)"
assert_at_least "sections converted" 20 "$(sed -n 's/^sections //p' <<< "$leftovers")" "sections"
assert_eq "markup left behind" "" "$(grep -v '^sections ' <<< "$leftovers")"

# --- the job ------------------------------------------------------------------------------------

protects "the release job runs last, for release tags only, and calls the command"
job="$(awk '/^gitlab-release:$/ { on = 1; print; next } on && /^[^ #]/ { exit } on' "$RELEASE_JOBS")"
rule_text="$(awk '/^  release-tag:$/ { on = 1; next } on && /^  [^ ]/ { exit } on' "$RULES")"
assert_eq "the job calls bin/ci gitlab-release with --run" "    - bin/ci gitlab-release --run" "$(grep -F -- '- bin/ci ' <<< "$job")"
assert_contains "the job is in the release stage" "  stage: release" "$job"
assert_not_contains "the job waits for every stage before it" "needs:" "$job"
assert_contains "the job downloads no other job's artifacts" "  dependencies: []" "$job"
assert_eq "the job may fail on the status for GitLab's failures, and on no other" "exit_codes: ${exit_gitlab}" \
  "$(sed -n '/^  allow_failure:$/,/^  [a-z]/p' <<< "$job" | sed -n 's/^    //p' | paste -sd ' ' -)"
assert_eq "no rule of the job replaces that allowance" 0 "$(grep -c 'allow_failure' <<< "$rule_text")"
assert_contains "the job cannot be cancelled by a later push" "  interruptible: false" "$job"
assert_matches "the job's image is pinned by digest" '  image: python:[0-9.]+-[a-z]+@sha256:[0-9a-f]{64}' "$job"
assert_contains "the job takes the release tag rule" "    - !reference [.rules, release-tag]" "$job"
assert_eq "the job has no other rule" 1 "$(sed -n '/^  rules:$/,/^  [a-z]/p' <<< "$job" | grep -c '^    - ')"
rule="$rule_text"
# shellcheck disable=SC2016 # GitLab CI variables, matched as rules.yml writes them
assert_contains "the rule is a pushed release tag" \
  '    - if: '"'"'$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_TAG =~ /^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$/'"'" "$rule"
project="$(sed -n 's/^DEFAULT_PROJECT = "\(.*\)"$/\1/p' "$SCRIPT")"
# shellcheck disable=SC2016 # as above
assert_contains "the rule keeps the job out of every other project" \
  '    - if: '"'"'$CI_PROJECT_PATH != "'"${project}"'"'"'"$'\n''      when: never' "$rule"
# shellcheck disable=SC2016 # a sed pattern for those variables
assert_eq "the project is checked before the tag, and nothing else is" "CI_PROJECT_PATH CI_PIPELINE_SOURCE" \
  "$(sed -nE 's/^    - if: .\$(CI_[A-Z_]+) .*$/\1/p' <<< "$rule" | paste -sd ' ' -)"
assert_eq "the job clones the tags before this one" "GIT_DEPTH: '0'" "$(sed -n 's/^    \(GIT_DEPTH: .*\)$/\1/p' <<< "$job")"
stages="$(awk '/^stages:$/ { on = 1; next } on && /^  - / { print $2; next } on && /^  #/ { next } on { exit }' "$ROOT_CONFIG" | paste -sd ' ' -)"
assert_matches "release is the last stage" ' release$' "$stages"
assert_eq "no other job is in the release stage" 1 \
  "$(cat "$ROOT_CONFIG" "${REPO_ROOT}"/.gitlab/ci/*.yml | grep -c '^  stage: release$')"

finish

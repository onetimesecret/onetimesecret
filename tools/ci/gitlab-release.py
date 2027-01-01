#!/usr/bin/env python3
"""tools/ci/gitlab-release.py — bin/ci gitlab-release: the GitLab release of a tag.

Creates the release page of a v* tag on GitLab, from three parts of the tag:

  - The security summary in the message of the annotated tag, three lines
    above the Deployment Notes: `Security:`, `Affects:` and `Upgrade:`. It
    opens the page, so a self-hoster sees first how urgent the release is.
  - The annotated tag's Markdown from `### Upgrading a self-hosted instance`
    to the end, copied verbatim. The legacy heading `## Deployment Notes`
    is also accepted.
  - The section of the tag's version in CHANGELOG.rst at the tag, converted
    from reStructuredText to Markdown. A release candidate (v1.2.3-rc0) reads
    the section of the version it leads to (1.2.3).

A tag with no suffix must have all three, or the command fails and creates
nothing. A tag with a suffix is a pre-release: its page says so and may have
none of them. A security summary that is there must be complete and valid in
both. The command checks what the summary says against the changelog only: it
cannot know of a fix that neither names.

git removes each line that starts with `#` from a tag's message, headings
included, unless the tag is made with --cleanup=whitespace. A dry run of the
local tag shows what is left (tools/ci/README.md, "Release pages").

A release that exists is left as it is, whoever wrote it, so a second run
changes nothing.

A job creates the release as the tag arrives, and GitLab dates it then. A
run outside a job can come any time later, so it dates the release at the
tag: the tagger's date of an annotated tag, the commit's of any other.
GitLab lists releases by that date, and a release for an older tag would
otherwise be listed as the newest.

Usage:
  bin/ci gitlab-release [--tag <tag>] [--notes <file>] [--run]

Without --run, this is a dry run: it prints the description and calls no API.

  --tag <tag>     the tag to release. Default: $CI_COMMIT_TAG.
  --notes <file>  read the tag's message from this file and not from the
                  tag: for a tag that was pushed without its notes.
  --run           create the release.

Environment:
  CI_COMMIT_TAG     the tag, in a tag pipeline
  CI_JOB_TOKEN      authenticates in a job (JOB-TOKEN header)
  GITLAB_TOKEN      authenticates outside a job (PRIVATE-TOKEN header)
  CI_API_V4_URL     default https://gitlab.com/api/v4
  CI_PROJECT_ID     default onetimesecret/onetimesecret
  CI_PROJECT_URL    default https://gitlab.com/onetimesecret/onetimesecret

Exit status:
  0   the release exists now, or the description was printed
  1   the tag cannot be released: it is not a release tag, it is not in
      this clone, its security summary is not valid, or it has no suffix and
      lacks its security summary, its Deployment Notes or its changelog
      section
  64  usage
  75  the tag can be released, and GitLab refused a request or did not
      answer. Nothing was created.

1 is about the tag and 75 is about GitLab. The job fails the tag's pipeline
on 1 and only warns on 75 (.gitlab/ci/release.yml), so a tag that is in
order gets its images while its release page is missing. When GitLab cannot
say whether a release exists, the tag is still read, and a tag that cannot
be released exits 1.

Python's standard library only: the job installs nothing.
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from itertools import pairwise

TAG_RE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$")
ANCHOR_RE = re.compile(r"^\.\. _changelog-v?([0-9A-Za-z.-]+):\s*$")
UNDERLINE_RE = re.compile(r"^([-=~^\"+#*])\1{2,}\s*$")
BULLET_RE = re.compile(r"^(\s*)[-*+] (\S.*)$")
INLINE_RE = re.compile(
    r"``(?P<code>.+?)``(?!`)"
    r"|`(?P<text>[^`<]+?)\s*<(?P<url>[^`>]+)>`__?"
    r"|`(?P<ref>[^`]+)`__?"
)
CONTRIBUTION_RE = re.compile(r"^`Contribution records <[^>]+>`__\.?$")

NOTES_HEADING = "### Upgrading a self-hosted instance"
NOTES_RE = re.compile(rf"^(?:{re.escape(NOTES_HEADING)}|## Deployment Notes)[ \t]*\n", re.MULTILINE)
HEADING_RE = re.compile(r"^ {0,3}(#{1,6})(?:[ \t]|$)")
SECURITY_SUMMARY_RE = re.compile(r"^[ \t]*\**(Security|Affects|Upgrade)\**:\**(.*)$", re.IGNORECASE)

# What `Security:` and `Upgrade:` can say. The severities are those of GitHub's
# security advisories; `none` is a release with no security fix.
SEVERITIES = ("none", "low", "moderate", "high", "critical")
UPGRADES = {
    "no steps": "Change the version. There are no other steps.",
    "steps": "Read the upgrade notes before you change the version.",
}

CHANGELOG = "CHANGELOG.rst"
DEFAULT_API = "https://gitlab.com/api/v4"
DEFAULT_PROJECT = "onetimesecret/onetimesecret"
DEFAULT_PROJECT_URL = "https://gitlab.com/onetimesecret/onetimesecret"
EXIT_GITLAB = 75


class ReleaseError(Exception):
    """A reason the release cannot be described or created."""


class GitLabError(ReleaseError):
    """GitLab refused a request or did not answer."""


# --- reStructuredText to Markdown --------------------------------------------
#
# The changelog is written by scriv in a small part of reStructuredText:
# category headings, bullet lists, paragraphs, ``literals``, `text <url>`__
# links and `::` literal blocks. That part is converted. Anything else is
# copied as text, and tools/ci/tests/gitlab-release-test.sh converts every
# section of CHANGELOG.rst and fails on markup left behind.


def inline(text: str) -> str:
    """One paragraph's inline markup, as Markdown."""

    def replace(match: re.Match[str]) -> str:
        if match.group("code") is not None:
            code = match.group("code")
            if "`" in code:
                return f"`` {code} ``"
            return f"`{code}`"
        if match.group("url") is not None:
            return f"[{match.group('text').strip()}]({match.group('url').strip()})"
        return match.group("ref")

    return INLINE_RE.sub(replace, text)


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def rst_to_markdown(lines: list[str]) -> str:
    """The body of one changelog section, as Markdown.

    A paragraph or list item becomes one line: GitHub, where the release is
    copied, breaks a line at every newline.
    """
    chunks: list[list[str]] = []
    current: list[str] = []
    for line in lines:
        if line.strip():
            current.append(line.rstrip())
        elif current:
            chunks.append(current)
            current = []
    if current:
        chunks.append(current)

    out: list[str] = []
    code: list[list[str]] = []
    literal_indent: int | None = None

    def flush_code() -> None:
        nonlocal literal_indent
        if code:
            base = min(indent_of(row) for chunk in code for row in chunk)
            pad = " " * (literal_indent or 0)
            block = [pad + "```"]
            for index, chunk in enumerate(code):
                if index:
                    block.append("")
                block.extend(pad + row[base:] for row in chunk)
            block.append(pad + "```")
            out.append("\n".join(block))
            code.clear()
        literal_indent = None

    for chunk in chunks:
        if literal_indent is not None:
            if min(indent_of(row) for row in chunk) > literal_indent:
                code.append(chunk)
                continue
            flush_code()

        # A link target, a comment or a directive, with its indented body.
        if chunk[0].startswith(".. "):
            continue

        if len(chunk) == 2 and UNDERLINE_RE.match(chunk[1]) and len(chunk[1]) >= len(chunk[0]):
            level = "###" if chunk[1][0] in "-=" else "####"
            out.append(f"{level} {chunk[0].strip()}")
            continue

        # Items: each bullet starts one; other lines continue the item above.
        items: list[tuple[int, bool, list[str]]] = []
        for row in chunk:
            bullet = BULLET_RE.match(row)
            if bullet:
                items.append((len(bullet.group(1)), True, [bullet.group(2).strip()]))
            elif items:
                items[-1][2].append(row.strip())
            else:
                items.append((indent_of(row), False, [row.strip()]))

        rendered: list[str] = []
        for indent, is_bullet, parts in items:
            text = " ".join(parts)
            if not is_bullet and CONTRIBUTION_RE.match(text):
                continue
            if text.endswith("::"):
                literal_indent = indent + 2 if is_bullet else indent
                text = text[:-2].rstrip()
                text = f"{text}:" if text else ""
            if not text:
                continue
            marker = "- " if is_bullet else ""
            rendered.append(" " * indent + marker + inline(text))
        if rendered:
            out.append("\n".join(rendered))

    flush_code()
    return "\n\n".join(out)


def changelog_section(changelog: str, version: str) -> list[str] | None:
    """The lines under the version's heading, or None when it has no section."""
    lines = changelog.splitlines()
    start = None
    for number, line in enumerate(lines):
        anchor = ANCHOR_RE.match(line)
        if not anchor:
            continue
        if start is not None:
            return strip_title(lines[start:number])
        if anchor.group(1) == version:
            start = number + 1
    if start is not None:
        return strip_title(lines[start:])
    return None


def strip_title(lines: list[str]) -> list[str]:
    """Without the section's own heading ("1.2.3 — 2026-01-01" over "===")."""
    for number, line in enumerate(lines[:-1]):
        if not line.strip():
            continue
        if UNDERLINE_RE.match(lines[number + 1]) and lines[number + 1].startswith("="):
            return lines[number + 2 :]
        break
    return lines


# --- the tag and its neighbours -------------------------------------------------


def parse_tag(tag: str) -> tuple[tuple[int, int, int], str | None]:
    match = TAG_RE.match(tag)
    if not match:
        raise ReleaseError(f"'{tag}' is not a release tag (v<major>.<minor>.<patch>[-suffix])")
    return (int(match.group(1)), int(match.group(2)), int(match.group(3))), match.group(4)


def suffix_key(suffix: str) -> list[tuple[int, int | str]]:
    """Orders rc2 before rc10."""
    return [(0, int(part)) if part.isdigit() else (1, part) for part in re.findall(r"\d+|\D+", suffix)]


def previous_tag(tag: str, candidates: list[str]) -> str | None:
    """The release this one follows, by version number.

    The candidates are all the tags, not only those in this one's history: a
    release is tagged on main, and develop, where the next version's first
    pre-release is tagged, does not contain that merge.

    A release follows the release before it. A pre-release follows the
    newest of: the release before it, and the earlier pre-releases of its
    own version.
    """
    version, suffix = parse_tag(tag)
    best: tuple[tuple, str] | None = None
    for candidate in candidates:
        if candidate == tag or not TAG_RE.match(candidate):
            continue
        other, other_suffix = parse_tag(candidate)
        if other_suffix is None:
            if other >= version:
                continue
            key = (other, 1, [])
        else:
            if suffix is None or other != version or suffix_key(other_suffix) >= suffix_key(suffix):
                continue
            key = (other, 0, suffix_key(other_suffix))
        if best is None or key > best[0]:
            best = (key, candidate)
    return best[1] if best else None


def git(*args: str) -> str | None:
    """A git command's output, or None when git refuses."""
    result = subprocess.run(["git", *args], capture_output=True, text=True, check=False)
    return result.stdout if result.returncode == 0 else None


def file_at_tag(tag: str, path: str) -> str | None:
    return git("show", f"refs/tags/{tag}:{path}")


def tag_date(tag: str) -> str | None:
    """When the tag was made, in ISO 8601, or None when git does not say."""
    date = git("for-each-ref", "--format=%(creatordate:iso-strict)", f"refs/tags/{tag}")
    return (date or "").strip() or None


# --- the description ----------------------------------------------------------------

# The images GitHub publishes for a tag, on both registries, under the tag
# itself (docker/bake.hcl, the `ci` group; .github/workflows/
# build-and-publish-oci-images.yml). They are published after this release
# is created, so the links go to each image's page and not to a digest.
IMAGES = ("onetimesecret", "onetimesecret-lite")
GHCR_PAGE = "https://github.com/onetimesecret/onetimesecret/pkgs/container"
DOCKER_HUB_PAGE = "https://hub.docker.com/r/onetimesecret"


def container_images(tag: str) -> str:
    """The section that names each image of the tag on GHCR and Docker Hub."""
    rows = [
        f"| `{name}` "
        f"| [`ghcr.io/onetimesecret/{name}:{tag}`]({GHCR_PAGE}/{name}) "
        f"| [`docker.io/onetimesecret/{name}:{tag}`]({DOCKER_HUB_PAGE}/{name}/tags?name={tag}) |"
        for name in IMAGES
    ]
    return (
        "## Container images\n\n"
        "Published to GHCR and Docker Hub once the image workflow for the tag completes.\n\n"
        "| Image | GHCR | Docker Hub |\n"
        "| --- | --- | --- |\n" + "\n".join(rows)
    )


def tag_message(tag: str) -> str:
    """An annotated tag's message without its signature, or nothing.

    git answers for a lightweight tag with the message of its commit, so the
    type is asked for too.
    """
    ref = f"refs/tags/{tag}"
    if (git("cat-file", "-t", ref) or "").strip() != "tag":
        return ""
    message = git("for-each-ref", "--format=%(contents)", ref) or ""
    signature = (git("for-each-ref", "--format=%(contents:signature)", ref) or "").strip()
    return message.rstrip().removesuffix(signature)


def deployment_notes(message: str) -> str | None:
    """Return the upgrade notes when their opening section has content."""
    match = NOTES_RE.search(message)
    if not match:
        return None

    # Require text in this section, but copy the rest of the message intact.
    level = len(match.group().split()[0])
    for line in message[match.end():].splitlines():
        heading = HEADING_RE.match(line)
        if heading:
            if len(heading.group(1)) <= level:
                return None
            continue
        if line.strip():
            return message[match.start():].rstrip()
    return None


def security_summary(message: str) -> dict[str, str]:
    """The security summary above the Deployment Notes: its values by lower-case name.

    A line that follows a value with no blank line between continues it, so
    a long `Affects:` can be wrapped. Other text after its first line is
    refused: it would not be on the page. Text above it is not.
    """
    notes = NOTES_RE.search(message)
    found: dict[str, str] = {}
    name = None
    for line in message[: notes.start() if notes else None].splitlines():
        match = SECURITY_SUMMARY_RE.match(line)
        text = line.strip()
        if match:
            name = match.group(1).lower()
            if name in found:
                raise ReleaseError(f"the tag's message has more than one '{name.capitalize()}:' line")
            found[name] = match.group(2).strip()
        elif not text:
            name = None
        elif name is not None and not HEADING_RE.match(line) and not BULLET_RE.match(line):
            found[name] = f"{found[name]} {text}".strip()
        elif found:
            raise ReleaseError(
                f"the tag's message has text between its security summary and its Deployment Notes "
                f"that the page would not show: '{text[:60]}'. Put it in the Deployment Notes."
            )
    for name in ("security", "upgrade"):
        if name in found:
            found[name] = found[name].removesuffix(".").lower()
    return found


def security_problems(summary: dict[str, str], section: list[str] | None, has_notes: bool) -> list[str]:
    """What keeps the security summary off the page: nothing when it is valid."""
    problems = []
    severity = summary.get("security", "")
    if severity not in SEVERITIES:
        problems.append(f"'Security:' must be one of: {', '.join(SEVERITIES)}")
    elif severity == "none":
        if summary.get("affects"):
            problems.append("'Affects:' is for a security fix, and 'Security:' is none")
        if section is not None and has_security_category(section):
            problems.append(
                f"'Security:' is none, and the version's section of {CHANGELOG} has a Security category"
            )
    elif not summary.get("affects"):
        problems.append("'Affects:' must name the installs and versions that need the fix")
    upgrade = summary.get("upgrade", "")
    if upgrade not in UPGRADES:
        problems.append(f"'Upgrade:' must be one of: {', '.join(UPGRADES)}")
    elif upgrade == "steps" and not has_notes:
        problems.append("'Upgrade:' is steps, and there are no Deployment Notes with the steps")
    return problems


def has_security_category(section: list[str]) -> bool:
    return any(
        title.strip() == "Security" and UNDERLINE_RE.match(underline)
        for title, underline in pairwise(section)
    )


def security_summary_markdown(summary: dict[str, str]) -> str:
    """A valid security summary, as the list that opens the page."""
    severity = summary["security"]
    fix = "None." if severity == "none" else f"{severity.capitalize()} severity. Affects: {summary['affects']}"
    return f"- **Security fix:** {fix}\n- **Upgrade:** {UPGRADES[summary['upgrade']]}"


def describe(tag: str, project_url: str, message: str | None = None) -> str:
    """The release's description. A message replaces the tag's own."""
    version, suffix = parse_tag(tag)
    if git("rev-parse", "--verify", "--quiet", f"refs/tags/{tag}^{{commit}}") is None:
        raise ReleaseError(f"tag {tag} is not in this clone")

    number = ".".join(str(part) for part in version)
    changelog = file_at_tag(tag, CHANGELOG)
    section = None
    if changelog is not None:
        for name in ([f"{number}-{suffix}"] if suffix else []) + [number]:
            section = changelog_section(changelog, name)
            if section is not None:
                break
    source = f"the message of tag {tag}" if message is None else "the file given with --notes"
    text = (tag_message(tag) if message is None else message).removeprefix("\ufeff")
    notes = deployment_notes(text)
    summary = security_summary(text)
    problems = []
    if summary or suffix is None:
        found = security_problems(summary, section, notes is not None)
        if found:
            problems.append(
                f"{source} needs a valid security summary above the Deployment Notes: {'; '.join(found)}. "
                'See "Tag a release" in tools/ci/README.md.'
            )
    if suffix is None:
        if section is None:
            problems.append(
                f"{CHANGELOG} at {tag} has no section for {number} "
                f"(.. _changelog-{number}:). Run `scriv collect` and commit it before tagging."
            )
        if notes is None:
            problems.append(
                f"{source} has no '{NOTES_HEADING}' line with text below it. "
                "Make the tag with `git tag -a --cleanup=whitespace -F <file>`, or see "
                '"When the release job fails" in tools/ci/README.md for a tag that is pushed.'
            )
    if problems:
        raise ReleaseError("\n".join(problems))

    parts: list[str] = []
    if suffix is not None:
        kind = "Release candidate" if suffix.lower().startswith("rc") else "Pre-release"
        parts.append(f"**{kind}.** Not for production.")

    if summary:
        parts.append(security_summary_markdown(summary))

    if notes is not None:
        parts.append(notes)

    if section is not None:
        changes = rst_to_markdown(section)
        if changes:
            parts.append(f"## Changes\n\n{changes}")

    parts.append(container_images(tag))

    links = [f"[Changelog]({project_url}/-/blob/{tag}/{CHANGELOG})"]
    tags = git("tag", "--list", "v*")
    previous = previous_tag(tag, tags.split()) if tags else None
    if previous:
        links.append(f"[Contribution records]({project_url}/-/compare/{previous}...{tag})")
    parts.append(" · ".join(links))

    return "\n\n".join(parts) + "\n"


# --- the API ------------------------------------------------------------------------


def request(method: str, url: str, token_header: tuple[str, str] | None, body: dict | None = None):
    """(status, parsed JSON or text). Raises GitLabError when nothing answers
    or an answer is cut short."""
    headers = {"Accept": "application/json"}
    if token_header:
        headers[token_header[0]] = token_header[1]
    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status = error.code
        try:
            raw = error.read()
        except (OSError, http.client.HTTPException) as cut:
            # The status of an error arrived and the connection closed before
            # its body did. A failure raised in this handler is not caught by
            # the clause below, so it is turned into the same error here.
            raise GitLabError(
                f"{method} {url}: HTTP {status}, and its body was cut short: {cut!r}"
            ) from cut
    except (OSError, http.client.HTTPException) as error:
        # No answer, or one cut short: a refused connection, a timeout, a
        # connection closed part-way.
        raise GitLabError(f"{method} {url}: {error!r}") from error
    text = raw.decode("utf-8", "replace")
    try:
        return status, json.loads(text)
    except ValueError:
        return status, text


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="bin/ci gitlab-release", allow_abbrev=False)
    parser.add_argument("--tag", default=os.environ.get("CI_COMMIT_TAG", ""))
    parser.add_argument("--notes", metavar="FILE")
    parser.add_argument("--run", action="store_true")
    try:
        args = parser.parse_args(argv)
    except SystemExit as stop:
        return 0 if stop.code == 0 else 64
    if not args.tag:
        print("bin/ci gitlab-release: no tag: pass --tag or run in a tag pipeline", file=sys.stderr)
        return 64

    message = None
    if args.notes is not None:
        try:
            with open(args.notes, encoding="utf-8") as handle:
                message = handle.read()
        except (OSError, UnicodeDecodeError) as error:
            print(f"bin/ci gitlab-release: --notes {args.notes}: {error}", file=sys.stderr)
            return 64

    tag = args.tag
    api = os.environ.get("CI_API_V4_URL") or DEFAULT_API
    project = urllib.parse.quote(os.environ.get("CI_PROJECT_ID") or DEFAULT_PROJECT, safe="")
    project_url = os.environ.get("CI_PROJECT_URL") or DEFAULT_PROJECT_URL
    releases = f"{api}/projects/{project}/releases"
    page = f"{project_url}/-/releases/{tag}"

    try:
        parse_tag(tag)
        if not args.run:
            sys.stdout.write(describe(tag, project_url, message))
            sys.stdout.flush()
            print("bin/ci gitlab-release: dry run, nothing was created. Add --run to create the release.", file=sys.stderr)
            return 0

        token_header = None
        in_job = bool(os.environ.get("CI_JOB_TOKEN"))
        if in_job:
            token_header = ("JOB-TOKEN", os.environ["CI_JOB_TOKEN"])
        elif os.environ.get("GITLAB_TOKEN"):
            token_header = ("PRIVATE-TOKEN", os.environ["GITLAB_TOKEN"])
        else:
            raise ReleaseError("no token: set CI_JOB_TOKEN (in a job) or GITLAB_TOKEN")

        status, found = request("GET", f"{releases}/{urllib.parse.quote(tag, safe='')}", token_header)
        if status == 200 and isinstance(found, dict) and found.get("tag_name") == tag:
            print(f"A GitLab release for {tag} already exists; leaving it as is: {page}")
            return 0
        if status != 404:
            raise GitLabError(f"looking for the release of {tag}: HTTP {status}: {found}")

        release = {"name": tag, "tag_name": tag, "description": describe(tag, project_url, message)}
        if not in_job:
            released_at = tag_date(tag)
            if released_at:
                release["released_at"] = released_at
        status, created = request("POST", releases, token_header, release)
        if status == 409:
            print(f"A GitLab release for {tag} was created meanwhile; leaving it as is: {page}")
            return 0
        if status != 201:
            raise GitLabError(f"creating the release of {tag}: HTTP {status}: {created}")
        print(f"Created the GitLab release for {tag}: {page}")
        return 0
    except GitLabError as error:
        print(f"bin/ci gitlab-release: {error}", file=sys.stderr)
        # GitLab may have failed before the tag was read. The tag is read
        # here, so one that cannot be released fails as such.
        try:
            describe(tag, project_url, message)
        except ReleaseError as unreleasable:
            print(f"bin/ci gitlab-release: {unreleasable}", file=sys.stderr)
            return 1
        print(
            f"bin/ci gitlab-release: {tag} can be released; only the request to GitLab failed "
            f"(exit {EXIT_GITLAB}). See \"When the release job fails\" in tools/ci/README.md.",
            file=sys.stderr,
        )
        return EXIT_GITLAB
    except ReleaseError as error:
        print(f"bin/ci gitlab-release: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

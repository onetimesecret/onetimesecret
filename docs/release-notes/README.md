# Release notes

Notes a person writes for one release, shown at the top of its release page: Deployment Notes, upgrade steps, a rollback procedure. The changelog does not go here; the release page gets it from `CHANGELOG.rst`.

## How a release page is made

1. A `v*` tag is pushed to GitLab.
2. When every other job of the tag's pipeline has passed, the `gitlab-release` job creates the GitLab release (`bin/ci gitlab-release`). Its description is, in order:
   - for a tag with a suffix, such as `v1.2.3-rc0`, a line that says it is a pre-release;
   - `docs/release-notes/<tag>.md` as it is at the tag, when the file exists;
   - the section of `CHANGELOG.rst` for the tag's version, as Markdown (a pre-release reads the section of the version it leads to);
   - the container images on GHCR and Docker Hub, with links to each, and links to the changelog and to the changes since the release before.
3. GitHub builds and publishes the images, then creates its release page as a copy of the GitLab release (`.github/workflows/github-release.yml`). No page is created for a tag whose images were not published.

A tag with no suffix must have a changelog section. Without one the job fails, the pipeline fails, and GitHub publishes no images for the tag.

The images do not wait for the GitLab release itself. When the tag is in order and GitLab refuses the request or does not answer, the job fails with a warning, the pipeline passes, and GitHub publishes the images. Its release page then links to the tag's changelog until the GitLab release exists ("When the release job fails", below).

## Adding notes to a release

Commit `docs/release-notes/<tag>.md` before tagging, named after the tag exactly: `v1.2.3.md` for `v1.2.3`, `v1.2.3-rc0.md` for `v1.2.3-rc0`. Write GitLab Flavored Markdown that GitHub also renders, starting at heading level 2 (`## Deployment Notes`). Alerts such as `> [!IMPORTANT]` work on both.

See what a tag's page will say before pushing the tag:

```console
$ git tag v1.2.3
$ bin/ci gitlab-release --tag v1.2.3 --dry-run
```

## Changing a release afterwards

A release that exists is never replaced by the job. Edit it on GitLab. To bring the edit to GitHub, run the "GitHub release (mirror)" workflow by hand with the tag: it copies the GitLab text again into a page it created, and leaves a page a person wrote alone.

## A tag with no release

A tag has no GitLab release when its pipeline created none: the pipeline was skipped or failed, or the tag is on a branch that does not have the `gitlab-release` job, such as the `rel/0.26` hotfix line. Create the release with a token that can write to the project:

```console
$ GITLAB_TOKEN=... bin/ci gitlab-release --tag v1.2.3
```

The command reads the notes and the changelog from the tag, so it runs from any checkout that has the command and the tag: for a hotfix tag, a `develop` checkout after `git fetch --tags`. It dates the release at the tag, so the release of an older tag is listed where it belongs.

On a branch without the job, create the release as soon as the tag's pipeline has passed. GitHub publishes the images of such a tag as for any other, and its release job then waits five minutes for the GitLab release. Without one it creates a page that links to the tag's changelog, and warns.

Then run the GitHub workflow by hand with the tag. A page the workflow created takes the GitLab release's text. For a tag with no page, it creates one only if GHCR has the tag's three images, whichever run of the image workflow published them. If it does not, publish them first: re-run the image workflow's run for the tag, and the page follows it.

## When the release job fails

The `gitlab-release` job is the last of the tag's pipeline. It fails in two ways, and the job log has the reason.

**The tag cannot be released** (the command exits 1): it has no suffix and `CHANGELOG.rst` has no section for it. The pipeline fails and GitHub publishes no images for the tag. The command above refuses such a tag too; a release written on GitLab by hand is accepted.

Write the release on GitLab, then retry the job: it finds the release, leaves it as it is and passes, and the pipeline passes with it. On GitHub, re-run the `gitlab-gate` job of the image workflow's run for the tag. The images are published and the GitHub page follows.

**GitLab refused the request or did not answer** (the command exits 75). The tag is in order, so the job shows a warning and the pipeline passes. GitHub publishes the images, and its release page links to the tag's changelog, because there is no GitLab release to copy.

Create the release with the command above, then run the GitHub workflow by hand with the tag. The GitHub page takes the release's text.

When GitLab cannot say whether a release exists, the job still reads the tag. A tag that cannot be released fails the pipeline, whatever GitLab answered.

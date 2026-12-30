# Changelog Fragments

Fragment-based changelog managed by [Scriv](https://scriv.readthedocs.io/), following [Keep a Changelog](https://keepachangelog.com) and semver. Configuration: `changelog.d/scriv.ini`.

## When to Write a Fragment

Write a fragment when the change affects behavior, requires migration steps, or would surprise someone upgrading. Internal PRs (refactoring, CI, dependency bumps) don't need one — Release Drafter captures those automatically.

See [ADR-009](../docs/adr/adr-009-release-notes.md) for the rationale behind this two-stream model.

## Adding a Changelog Entry

```bash
scriv create                    # creates a fragment in changelog.d/
# edit the fragment, then:
git add changelog.d/*.rst
git commit
```

Keep the file name that `scriv create` gives: `<YYYYMMDD>_<HHMMSS>_<user>_<branch>.rst`, for example `20261222_230225_octocat_fix_login_link.rst`. It drops the part of the branch name before the last `/`. For a second fragment on the same branch, add a suffix, such as `_ai` for the AI Assistance one. Fragments that already have another name keep it.

Optionally add a migrating guide in `docs/migrating/` — use existing guides there as a reference.

## Fragment Guidelines

- One fragment per change.
- Describe the _impact_, not the implementation. ("Fixed password reset for SSO users" not "Refactored `AuthManager`.")
- End every entry with its GitLab reference: `(!123)` for a merge request or `(#123)` for an issue. GitLab links it on the release page, and without one an entry cannot be traced to its change. The merge request has a number once the draft is open, so add the reference then. GitHub numbers its issues separately: write the full URL for one of those.
- AI assistance goes in its own fragment under the `AI Assistance` category.

### Categories

- **Added**: New features or capabilities.
- **Changed**: Changes to existing functionality.
- **Deprecated**: Soon-to-be removed features.
- **Removed**: Now removed features.
- **Fixed**: Bug fixes.
- **Security**: Security-related improvements.
- **Documentation**: Documentation improvements.
- **AI Assistance**: Significant AI assistance in the change.

## Release

```bash
scriv collect    # merges fragments into CHANGELOG.rst
```

Version is read from `lib/onetime/version.rb` via `scriv.ini`.

Commit the collected `CHANGELOG.rst` before tagging. The tag pipeline's last job turns the version's section into the GitLab release, and fails for a tag with no suffix when the section is missing. Upgrade steps go in the fragment of the change that needs them.

The Deployment Notes of a release go in the message of its annotated tag, not in a file in the repository. The same job puts them at the top of the release page, below the security summary from the same message, and fails for a tag with no suffix when either is missing. See [Release pages](../tools/ci/README.md#release-pages) for the commands.

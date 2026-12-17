# tools/lint

The repository's lint checks and drift guards, behind one command, `bin/lint`
(ADR-042). Each check used to be its own file in `scripts/`.

```console
$ bin/lint --help
$ bin/lint shell                        # shellcheck + actionlint, failing only above .github/lint-baseline/
$ bin/lint shell --update               # re-record the baselines
$ bin/lint shell --list                 # print the current findings, no verdict
$ bin/lint install-shell-tools <dir>    # the pinned shellcheck and actionlint, Linux x86_64 or aarch64
$ bin/lint version-pins                 # image tags and toolchain pins match .ruby-version and .node-version
$ bin/lint ci-secrets                   # every secret a GitHub workflow reads is named in its header
$ bin/lint adr [<path>...]              # every ADR-NNN#slug reference resolves
```

Each command keeps the flags, output and exit codes of the script it came
from. The header of each script says what it checks and why.

| Command | Was | Runs in |
|---|---|---|
| `shell` | `scripts/check-shell-lint.sh` | GitLab `shell-lint`; GitHub `static-analysis.yml` |
| `install-shell-tools` | `scripts/install-shell-lint-tools.sh` | GitLab `shell-lint` |
| `version-pins` | `scripts/check-version-pins.sh` | GitLab `drift-guards`; GitHub `drift-guards.yml`, `validate-config.yml`, and `build-and-publish-oci-images.yml` (through the wrapper); `bin/setup --doctor` |
| `ci-secrets` | `scripts/check-ci-secrets.sh` | GitLab `drift-guards`; GitHub `drift-guards.yml` |
| `adr` | `scripts/adr-lint.rb` | the `adr-lint` pre-commit hook, so GitLab `hygiene` and GitHub `ci.yml` hygiene |

The `.env.reference` drift guard is not here. ADR-042 gives that file to
`tools/envref/`, so the check is `bin/envref coverage`.

## Layout

```text
tools/lint/
├── lint.sh                  command dispatch; the only argument parsing at this level
├── shell.sh                 shell
├── install-shell-tools.sh   install-shell-tools
├── version-pins.sh          version-pins
├── ci-secrets.sh            ci-secrets
├── ci-secrets-ignore.txt    secrets ci-secrets does not require a header line for
├── adr.rb                   adr
└── tests/lint-test.sh       the command surface, and the checks against scratch checkouts
```

`bin/lint` finds the repository root and starts `lint.sh`, as `bin/ci` and
`bin/oci` do. The shell checks find the root from their own place in the
tree, two directories up. `adr` runs in the caller's working directory, as
the pre-commit hook always ran it: `ADR_DIR` (default `docs/adr`) and the
paths it is given are relative to it.

## Runtime

The shell checks need Bash and standard text tools; `install-shell-tools`
also needs curl, tar with xz, and sha256sum.
`shell` also needs shellcheck and actionlint at the versions pinned in the
`env:` block of `.github/workflows/static-analysis.yml`, because the
baselines are only meaningful against those versions. `install-shell-tools`
reads the versions and SHA-256 digests from that block, so GitLab and GitHub
run the same binaries. `tools/testsuite/gitlab-lint-pins-test.sh` fails when
the versions `shell.sh` names differ from the workflow's.

`adr` needs Ruby. It uses only the standard library, so there is no bundle
or lockfile: any Ruby 3 runs it the same way. `bin/lint adr` exits 69 with a
message when no Ruby is on PATH.

## Compatibility wrappers

Three old paths remain as wrappers that exec the new command with the same
arguments:

- `scripts/check-shell-lint.sh` runs `bin/lint shell`. Contributor notes and
  habits outside this repository name it.
- `scripts/adr-lint.rb` runs `bin/lint adr`. ADR-036 names this path, and
  accepted ADR text is not edited.
- `scripts/check-version-pins.sh` runs `bin/lint version-pins`.
  `build-and-publish-oci-images.yml` checks out the branch named in its
  `source_branch` input and runs this path there, so it keeps working on
  release branches cut before `tools/lint/` (such as `rel/0.26`). Both the
  wrapper and that call can go once no such branch is built any more.

## Tests

```bash
bin/testsuite run lint-test
```

`tools/testsuite/run.sh` runs every `tools/*/tests/*-test.sh`, so the suite
runs in the `shell-tests` jobs on both hosts with no wiring of its own. Its
`adr` cases need Ruby and are skipped, with a note, where there is none; the
GitLab `shell-tests` image has none.

## Notes

- `adr.rb` is excluded from RuboCop in `.rubocop.yml`, as it was under
  `scripts/`. Linted, it has one warning (`require 'set'` is redundant on
  Ruby 3.2 and later) and layout offences. Fixing them is a separate change.
- The shellcheck strict tier (`STRICT_GLOBS` in `shell.sh`) does not list
  this package. `ci-secrets.sh` has one `SC2001` style note; `lint.sh` and
  the tests are clean at `style`.

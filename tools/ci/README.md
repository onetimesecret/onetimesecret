# tools/ci

The steps of a CI job that runs a test lane, behind one command, `bin/ci`
(ADR-042). The GitLab lane jobs (`.gitlab/ci/ruby.yml`) call them, one
`before_script:` or `script:` entry each:

```console
$ bin/ci toolchain              # apt packages, Docker Engine, Node, pnpm (interim)
$ bin/ci docker up              # a Docker daemon inside the job container
$ bin/ci services up valkey rabbitmq postgres
$ bin/ci prepare                # checkout modes, etc/ from etc/defaults, bundle and pnpm installs
$ bin/ci lane full-pg billing   # tests/lanes/run full-pg --overlay billing, CI log profile
```

Three jobs use part of it. `ruby-bundle` and `rubocop` need only the gems,
and `frontend-build` (`.gitlab/ci/frontend.yml`) only the node modules. The
lanes and the browser suites take `ruby-bundle`'s `vendor/bundle/` as an
artifact, so the gems are installed once per pipeline and `bin/ci prepare`
finds them in place there:

```console
$ bin/ci prepare bundle         # one or more of: checkout, etc, bundle, pnpm
$ bin/ci rubocop                # the options of ci.yml's ruby-lint job
```

The static checks (`.gitlab/ci/lint.yml`, `frontend.yml`, `release.yml`)
call a command here where a step is more than one command:

```console
$ bin/ci hygiene                      # pre-commit hygiene hooks over a merge request's change
$ bin/ci i18n-audit                   # the locale variable audit; reports, never fails
$ bin/ci config-validate              # bin/ots config validate, with the checkout's bundle
$ bin/ci register-gate derive json    # resolve the locale registers from translation-rules
$ bin/ci register-gate scan           # lint locale content against the resolved registers
$ bin/ci api-docs-diff                # OpenAPI documents of a merge request against its base
```

Two commands carry the steps of a job that is not a plain lane run: the
concurrent-boot job of the migration tests, and the nightly Ruby preview.

```console
$ bin/ci concurrent-boot                  # five boots at once against one auth database, then three in a row
$ bin/ci ruby-preview 4.0.2 rubocop       # pin the checkout to that Ruby, install, run RuboCop
$ bin/ci ruby-preview 4.0.2 lane full-sqlite billing
```

The browser suites (`.gitlab/ci/e2e.yml`) boot the application on the runner
and run Playwright against it. They use the same preparation, then one
command for the suite:

```console
$ bin/ci services up valkey mailpit rabbitmq   # mailpit adds compose.e2e.yml
$ bin/ci e2e full-auth          # or simple-auth, tenant-connect, visual
```

`bin/ci e2e` calls three smaller commands, which also run on their own:

```console
$ bin/ci secrets tmp/e2e.env    # six random test secrets, appended as NAME=value
$ bin/ci wait-http http://localhost:7143/ --contains __BOOTSTRAP_ME__ --attempts 60
$ bin/ci flaky-gate             # fails when a Playwright test passed only on a retry
```

The install and boot lanes (`.gitlab/ci/smoke.yml`) each run one documented
way to install or start the application, so they call `toolchain` and
`docker up` and do not prepare the checkout as a lane job does. Two of
them, `fresh-clone` and `devcontainer`, call `prepare checkout`, which
changes directory modes and nothing else:

```console
$ bin/ci compose-smoke simple   # a Docker quick start: simple, full, pinned or docker-run
$ bin/ci fresh-clone            # the contributor path, from bin/setup to a clean tree
$ bin/ci bash32-gate            # the install scripts parse under bash 3.2
$ bin/ci devcontainer           # build the devcontainer and run its test lane
```

The last job of a release tag's pipeline creates the tag's GitLab release
(`.gitlab/ci/release.yml`):

```console
$ bin/ci gitlab-release --tag v1.2.3  # dry run: print the description, call no API
$ bin/ci gitlab-release --run         # in the tag pipeline: create the release of $CI_COMMIT_TAG
```

The description starts with the security summary and upgrade notes in the annotated tag,
followed by the tag's section of `CHANGELOG.rst` as Markdown. A tag with no
suffix must have all three. GitHub's release page copies the description
(`.github/scripts/github-release.sh`). "Release pages", below, says how to tag
a release, edit a page or create one that is missing.

The command exits 1 for a tag that cannot be released, and 75 when the tag
is in order and GitLab refuses the request or does not answer. The job fails
the pipeline on 1 and shows a warning on 75 (`allow_failure:exit_codes` in
`.gitlab/ci/release.yml`): GitHub publishes a tag's images when its pipeline
passes, and they do not wait for the release page.

The design is in `docs/planning/2026-1110-gitlab-ci-migration-plan.md`:
§4.3 for the execution environment, §5 for this package. The package has
only the commands a GitLab job calls today. The GitHub workflows still use
their composite actions.

## What runs where

| Command | Outside a GitLab CI job | In a GitLab CI job |
|---|---|---|
| `toolchain` | refuses | installs system packages as root |
| `docker up` | nothing to do when `docker info` answers; refuses to start a daemon | starts `dockerd` in the job container unless one answers |
| `services up <name>...` | `docker compose -f compose.test.yml up --wait -d <name>...`, with `-f compose.e2e.yml` as well when a name is defined there | the same, after `sysctl vm.overcommit_memory=1`. In both, `VALKEY_LINE=9.2` runs Valkey on that line of `docker/valkey-versions.conf` and checks the version that the server reports |
| `valkey-image <line>` | prints the image of that line of `docker/valkey-versions.conf` | the same |
| `prepare [<step>...]` | refuses | the named steps, or all four: removes group and other write access from the checkout root and the directories above it where the job's user owns them, seeds `etc/`, rewrites the checkout's `.bundle/config` and installs gems, installs node modules |
| `lane <lane> [<overlay>]` | runs the lane | runs the lane |
| `rubocop` | runs RuboCop through the bundle | the same |
| `hygiene` | refuses: it needs a merge request's base and head commits | `pre-commit run` over the merge request's change |
| `i18n-audit` | prints the audit, exits 0 | the same |
| `config-validate` | runs `bin/ots config validate` | the same |
| `register-gate derive` | clones translation-rules into `.translation-rules/`, writes `generated/i18n/` | the same |
| `register-gate scan` | scans every governed locale | the same, except in a merge request pipeline: the locales it changes |
| `api-docs-diff` | refuses without `CI_MERGE_REQUEST_DIFF_BASE_SHA`; with it, as in a job | generates the documents twice, sends both to Bump.sh |
| `concurrent-boot` | refuses | creates the database `onetime_auth_test_concurrent` in the test PostgreSQL and boots the application against it eight times |
| `ruby-preview <version> ...` | refuses | rewrites `.ruby-version` and the Ruby in `Gemfile.lock`, installs the bundle, runs RuboCop or the lane |
| `secrets <env file>` | appends the secrets to the file | the same |
| `wait-http <url> [...]` | requests the URL until it answers | the same |
| `flaky-gate [<report>]` | reads the Playwright JSON report | the same |
| `e2e <profile>` | boots the application on port 7143 and runs the suite | the same |
| `compose-smoke <stack>` | refuses | Tests the simple and full stacks from source on develop and in merge requests. Scheduled sets on main check the published simple, pinned app and README images. GitHub runs these three checks weekly on main and after stable image publication. |
| `fresh-clone` | refuses | runs `bin/setup`, its doctor, `bin/setup --test`, the unit and browser lanes and Vitest in the checkout, then requires a clean `git status` |
| `bash32-gate` | runs `bash -n` over the install scripts in a `bash:3.2` container | the same |
| `devcontainer` | refuses | builds the devcontainer with the devcontainer CLI as a non-root user and runs its test lane |
| `gitlab-release` | prints the description of `--tag`; with `--run`, creates that tag's GitLab release with `GITLAB_TOKEN` unless one exists, dated at the tag | the same dry run; with `--run`, creates the release of `CI_COMMIT_TAG` with the job token unless one exists |

The refusals key on `GITLAB_CI=true`. `toolchain`, `prepare` and the daemon
start mount filesystems, move cgroups, switch the iptables backend, install
packages, change directory modes or rewrite `.bundle/config`. Each of those
is harmless in a job container that is discarded afterwards, and harmful on
a workstation. `ruby-preview` rewrites `.ruby-version` and `Gemfile.lock`.
`concurrent-boot` runs the auth migrations outside the lane runner, in the
calling environment; its header says what that reaches.

## The checkout's modes

GitLab's Docker executor fetches the sources with umask 0000, so the
checkout root and the directories above it are writable by every user.
`bin/setup --doctor --bundle` refuses to write its archive under such a
directory, and `spec/unit/setup/doctor_bundle_spec.rb` runs it in the unit
lane. `bin/ci prepare checkout` removes group and other write access from
each of those directories that the job's user owns; sticky ones are left as
they are.

## The daemon inside the job

`bin/ci docker up` follows what spike S1 ran on GitLab.com's hosted Linux
runners (plan §7, "S1, first pass"). The data root is under `CI_BUILDS_DIR`,
off the container's overlay root filesystem. The bridge MTU is copied from
the job's `eth0`. Docker Hub pulls go through `mirror.gcr.io`. The daemon
logs to `tmp/ci/dockerd.log`.

The job container is replaced before `after_script`, so the daemon and the
services are gone there. `bin/ci services up` and `bin/ci lane` write
`tmp/ci/services.log` themselves when they fail.

## The Ruby image's Bundler variables

The official Ruby image sets `GEM_HOME` and `BUNDLE_APP_CONFIG` to
`/usr/local/bundle`. `tests/lanes/run` clears both, so `bin/ci prepare`
installs into `vendor/bundle` and records that in the checkout's
`.bundle/config`. A `bundle` command typed straight into a job's `script:`
still has both variables and does not find those gems. `prepare`, `lane` and
`rubocop` unset them; a new command that calls `bundle` has to as well.

## The static checks' commands

Each command's header says which GitHub step it is and where it differs.
Three things are easy to miss:

- `hygiene`, the merge request scan of `register-gate scan` and
  `api-docs-diff` read the merge request's base commit
  (`CI_MERGE_REQUEST_DIFF_BASE_SHA`), so their jobs clone with
  `GIT_DEPTH: 0`.
- `register-gate derive` runs Python from another repository. It checks the
  fetched commit against `TRANSLATION_RULES_COMMIT` before it runs anything
  from the clone.
- `api-docs-diff` sends the generated OpenAPI documents, the internal one
  included, to Bump.sh without a token. All four are generated from this
  public repository.

`config-validate` unsets the Ruby image's Bundler variables, like the three
commands in the section above.

## The Ruby preview's exit status

The preview jobs run RuboCop and ten lanes under a Ruby newer than
`.ruby-version`. What they find has to show without failing the nightly
pipeline, so the jobs allow one exit status (`allow_failure:exit_codes` in
`.gitlab/ci/ruby.yml`) and show a warning for it. `bin/ci ruby-preview`
decides which failures get that status:

| What fails | Exit status | The job |
|---|---|---|
| the pin (`.github/scripts/pin-ruby-version.sh`) | the pin's | fails |
| the job's Ruby is not `<version>` | 1 | fails |
| `tests/lanes/run --list`, before a lane | the runner's | fails |
| the bundle install, RuboCop, or the lane | 90 | warning |
| the lane, with one of the lane runner's own errors (64 to 78) | the runner's | fails |

A job that could fail with any status would also pass when its pin failed,
having tested nothing under the preview Ruby. The line the command prints
before it exits names the step and its status.

## The browser suites

`bin/ci e2e <profile>` is the steps of one GitHub job, in its order, with its
commands and pass conditions. `tools/ci/e2e.sh` lists the steps and what
differs from the workflows.

| Profile | GitHub job | Services |
|---|---|---|
| `full-auth` | `e2e-full-auth.yml`, row `full` | valkey, mailpit, rabbitmq |
| `simple-auth` | `e2e-full-auth.yml`, row `simple` | valkey, mailpit |
| `tenant-connect` | `e2e-tenant-connect.yml` | valkey |
| `visual` | `visual.yml` (`bin/visual`, then `bin/visual --archive`) | valkey |

- **One configuration.** The server, the worker, the seed script and
  Playwright read the settings of `tmp/e2e-<profile>.env`, which the command
  writes first and loads into itself. On GitHub `$GITHUB_ENV` does this. The
  file has the secrets in it and is outside `tmp/ci/`, so it is not an
  artifact. The log lists the settings and shows no secret or password.
- **What the job provides.** The services, gems and node modules, `etc/`,
  `generated/locales` and `generated/schemas`, the built frontend in
  `public/web/dist/`, and `jq`. The first three profiles also need
  Playwright's Chromium (`pnpm exec playwright install chromium --with-deps`).
  `visual` needs a container runtime: `bin/visual` runs Playwright in the
  image it names.
- **Logs.** The server and worker logs are
  `tmp/ci/e2e-<profile>-server.log` and `-worker.log`. After a failed step
  the command prints their tails, the Mailpit mailbox and the RabbitMQ
  queues where the profile uses them, and the state and logs of the test
  services. `after_script` cannot do that: the daemon is gone by then.
- **Verdict.** A failed step ends the run with that step's status. The flaky
  gate runs after every Playwright run, a failed one included, and a missing
  JSON report fails it.
- **Reporters.** The command passes no `--reporter`: that would replace the
  list in `e2e/playwright.config.ts`, and with it the JSON report the flaky
  gate reads. A job that wants a JUnit report sets `PW_TEST_REPORTER=junit`
  and `PLAYWRIGHT_JUNIT_OUTPUT_FILE`, which Playwright reads itself.
- **`/dev/shm`.** A job has 64M. Playwright starts Chromium with
  `--disable-dev-shm-usage`, so the browser does not use it, and no command
  here remounts it. The env step prints its size.

Outside a GitLab job these four commands run as they do in one. `bin/ci e2e`
listens on port 7143 and writes to database 0 of the test Valkey.

## The toolchain command

`bin/ci toolchain` is a stand-in for the toolchain image (plan §4.3). A job
on that image does not call it, and the command goes away with the last job
that does.

## Tests

The suites in `tools/ci/tests/` run under `bin/testsuite run`, offline.
`ci-test.sh` covers dispatch, the refusals outside a GitLab job, and the
commands that can run against stand-in `docker` and lane-runner executables.
The daemon start and the installs run only in a GitLab job, which is where
they are tested.

Each static check's command has a suite of its own beside it
(`hygiene-test.sh`, `i18n-audit-test.sh`, `config-validate-test.sh`,
`register-gate-test.sh`, `api-docs-diff-test.sh`), with stand-ins for
`pre-commit`, `python3`, `pnpm`, `node` and `bump` and scratch git
repositories for the ones that read a diff. No suite reaches the network.

`ruby-preview-test.sh` and `concurrent-boot-test.sh`, beside it, run those
two commands against stand-ins: every exit status in the table above, and a
boot that fails among the five.

`e2e-test.sh` runs each profile in a scratch directory against stand-ins for
`bin/ots`, `bin/visual`, `pnpm`, `bundle`, `curl` and `docker`. It compares
the env file of each profile with what the workflow's provisioning step
writes when that step is run in the suite, and the Playwright command with
the workflow's. `secrets-test.sh`, `wait-http-test.sh`, `flaky-gate-test.sh`
and `services-test.sh` cover the commands of those names. A real boot of the
application, and `bin/visual`, run only in a job.

## Release pages

### Tag a release

1. Copy the [tag message template](release-notes.md) outside the checkout.

   ```console
   $ cp tools/ci/release-notes.md ../v1.2.3.md
   ```

   Replace the version, placeholders and example references. The job copies
   everything from `### Upgrading a self-hosted instance` onward. Keep that
   heading exactly as written so it sits below GitLab's own release title.
   The legacy heading `## Deployment Notes` also works with the summary.

   - Start with migration requirements and any steps for earlier versions.
     If no action is needed, say so in one sentence and omit unused sections.
   - Put urgent actions first. Use `[!WARNING]` for risks, `[!IMPORTANT]` for
     changes that need attention and `[!NOTE]` for context. Use checkboxes
     for actions and cite the relevant merge requests.
   - Under **Additional checks by configuration**, group checks by topic.
     Use bold standalone labels that fit this release, such as **Maintenance**
     or **Billing**. Start each bullet with the affected setup in bold.
   - Give **Rollback** its own level-four heading outside the groups.
     The job appends the changelog and container images automatically.

   The page opens with the security summary. Fill in these fields above the upgrade heading.

   | Line | Value |
   |---|---|
   | `Security:` | The highest severity that the release fixes: `low`, `moderate`, `high` or `critical`, as in GitHub's advisories. `none` if it fixes nothing |
   | `Affects:` | The installs and versions that need the fix. Leave the line out with `none` |
   | `Upgrade:` | `no steps` if a self-hoster only changes the version, or `steps` |

   Each value is one paragraph, and a long one can be wrapped. The check refuses
   other text between the summary and the notes, because the page would not
   show it.

   A dependency update that fixes a vulnerability is a security fix. The check
   refuses `none` when the version's changelog section has a Security category,
   so a release that only hardens something says `low`. The check cannot find a
   fix that the changelog does not name.

2. Make the tag, and read its page before you push it:

   If the commit has the GitLab release job, run the preview from a checkout
   of that commit. Its pipeline uses its own parser. For older jobs that
   require `## Deployment Notes`, use that heading in place of
   `### Upgrading a self-hosted instance`.

   ```console
   $ git tag -a v1.2.3 --cleanup=whitespace -F ../v1.2.3.md <commit>
   $ bin/ci gitlab-release --tag v1.2.3
   ```

   Without `--cleanup=whitespace`, git removes each line that starts with `#`,
   and the headings with them. The second command is a dry run. It fails if the
   notes, the security summary or the changelog section are missing. To
   correct the message, delete the local tag with `git tag -d v1.2.3` and make it
   again.

3. Push the tag: `git push origin v1.2.3`.

A tag with a suffix, such as `v1.2.3-rc0`, does not need notes or a
security summary. If its message has them, its page shows them. A security
summary that is not valid fails there too.

### Change a release

A release that exists is never replaced by the job. To change one, edit it on
GitLab. Then run the "GitHub release (mirror)" workflow by hand with the tag:
it copies the GitLab text into a page it created, and leaves a page a person
wrote alone.

### A tag with no release

A tag has no GitLab release when its pipeline was skipped or failed, or when
its branch does not have the `gitlab-release` job, such as the `rel/0.26`
hotfix line. Create the release with a token that can write to the project:

```console
$ GITLAB_TOKEN=... bin/ci gitlab-release --tag v1.2.3 --run
```

The command reads the notes and the changelog from the tag, so it runs from
any checkout that has the command and the tag: for a hotfix tag, a `develop`
checkout after `git fetch --tags`. It dates the release at the tag. For a tag
that was pushed without upgrade notes or a security summary, add
`--notes <file>`, with a file written as in "Tag a release".

On a branch without the job, create the release as soon as the tag's pipeline
has passed. GitHub's release job waits five minutes for it, then creates a
page that links to the tag's changelog, and warns.

Then run the GitHub workflow by hand with the tag. For a tag with no GitHub
page, it creates one only if GHCR has the tag's two images. If it does not,
re-run the image workflow's run for the tag, and the page follows it.

### When the release job fails

The job log has the reason.

- **The tag cannot be released** (exit 1): its security summary is not valid,
  or it has no suffix and lacks its security summary, its upgrade notes or its
  section in `CHANGELOG.rst`. The pipeline fails and GitHub publishes no
  images. The pushed tag does not have to change.
  1. Create the release. If only the notes or the security summary are missing
     or not valid, run the command above with `--notes <file>`. If the changelog
     section is missing, write the release on GitLab by hand.
  2. Retry the job: it finds the release and passes.
  3. On GitHub, re-run the `gitlab-gate` job of the image workflow's run for
     the tag. The images are published and the page follows.
- **GitLab refused the request or did not answer** (exit 75). The pipeline
  passes with a warning and GitHub publishes the images. Create the release
  with the command above, then run the GitHub workflow by hand with the tag.

# Contributing to Onetime Secret

Thanks for helping improve Onetime Secret. This guide gets you from a fresh
clone to a running app and a green test suite and explains what we look for
in a pull request.

## The 5-minute path

Prerequisites: Ruby (exact version in [`.ruby-version`](.ruby-version)),
Node.js (major version in [`.node-version`](.node-version)),
[pnpm](https://pnpm.io/installation),
[Valkey](https://valkey.io/download/) or Redis, the libsodium runtime for the
rbnacl gem (`libsodium23` on Debian Bookworm, `brew install libsodium` on
macOS), and bash 5+ for the test
lane runner (macOS ships 3.2 — `brew install bash`). Recommended but
optional: [direnv](https://direnv.net/) (auto-loads the environment per
checkout) and
[overmind](https://github.com/DarthSim/overmind) (runs all dev processes).

```bash
git clone https://github.com/onetimesecret/onetimesecret.git
cd onetimesecret
bin/setup      # deps, config, secrets, generated artifacts, git hooks
bin/dev        # backend + frontend + worker (needs overmind)
```

Then open <http://localhost:3000>. `bin/setup` is idempotent — re-run it any
time (after a pull, when something feels off) and it converges the checkout.
It prints exactly what it did and what to do next.

Prefer zero local installs? Open the repo in GitHub Codespaces (or any
devcontainer runtime) — [`.devcontainer/`](.devcontainer/) runs `bin/setup`
automatically on create, with a Valkey sidecar already wired up. Same path,
prebuilt environment. It's optional; the checkout above is never required to
go through it.

Signup through the web form requires email verification, and a default dev
environment has no SMTP — so seed your first account from the CLI instead
(CLI-provisioned accounts are pre-verified):

```bash
bundle exec rake dev:seed   # dev account + sample secrets, prints credentials
```

By default that's `dev@example.com` / `devpassword` with a couple of sample
secrets on the dashboard (override with `EMAIL=`/`PASSWORD=`). For an
API token instead:

```bash
bin/ots apitoken me@example.com --create   # account + curl-ready API token
```

More on accounts and API credentials: [docs/development/test-accounts.md](docs/development/test-accounts.md).

## Which docs are for you?

- **Contributing to the codebase** (you, here): this file, then
  [docs/development/](docs/development/) for the deeper guides.
- **Self-hosting an instance**: the
  [Self-Hosting Guide](https://docs.onetimesecret.com/en/self-hosting/) —
  don't follow this file for production setups.
- **Running with Docker/Compose**: [docker/README.md](docker/README.md).

## Run what CI runs

CI's fresh-clone job runs `bin/setup` and these same commands from zero on a
clean runner — if they work there, they work here:

```bash
bin/setup --test           # test lane: frozen deps, browsers, datastore on :2163
tests/lanes/run unit       # Ruby: unit tryouts + RSpec fast suite
tests/lanes/run browser    # Ruby: real-browser SAML callback matrix
pnpm test                  # Vitest (frontend)
```

`bin/setup --test` installs dependencies the way CI does (`pnpm install
--frozen-lockfile` on every run), installs the Playwright browsers that
`tests/browser/` drives (chromium, firefox, webkit; skip with
`OTS_SETUP_SKIP_BROWSERS=1`), and switches the checkout into test mode (a
`.test-mode` marker; with direnv, every shell in the checkout then runs
`RACK_ENV=test`).
Plain `bin/setup` switches back to dev mode. `bin/setup --doctor` checks the
environment when something misbehaves.

The full lane matrix (integration suites, PostgreSQL, billing) lives in
[tests/lanes/](tests/lanes/) and `.github/workflows/ci.yml`.

## Generated artifacts — never hand-edit

`generated/locales/` and `generated/schemas/` are build outputs
(`pnpm run locales:sync` and `pnpm run schemas:json:generate`; `bin/setup`
runs both). The sources are `locales/` and the Zod definitions in
`src/schemas/`. Edit the sources; regenerate; never edit the outputs.

## Pull requests

- Target the `develop` branch. Keep PRs focused — one concern per PR.
- `bin/setup` installs the pre-commit/pre-push hooks; let them run. They
  handle formatting, linting, and commit-message conventions.
- Add or update tests for behavior you change; the suites above should be
  green before you open the PR.
- If you change a documented setup command, update the docs in the same PR —
  a CI drift guard (`bin/testsuite-installer check-docs-commands`) fails
  when docs reference commands that don't exist.

### Review rounds and the GitLab merge train

Give each MR one owner for pushes, CI requests and monitoring. Keep it
in draft while iterating. Run focused checks locally, then the affected
lanes before pushing related fixes together. Include the tested SHA,
commands, results and gaps in the MR. Publish the first substantive review
as soon as it is ready to share and keep its GitLab note link. Respect
private reviews.

For boot, upgrades or deployment configuration, use QA Garden before
requesting extra full CI. Build once and run the same case on pinned
candidate and baseline images. Record both revisions and image digests,
configuration, UTC time, results and the first failure. The matrix
`--ref` selects configuration inputs. Check which image actually ran.
Keep controlled failures and races in the local test lanes.

Nobody can push to `develop`. Merges use merge commits. Never squash.
Where the full set of test and e2e jobs runs before a merge depends on
the project's merge trains, which are a setting that can be on or off.
Read `merge_trains_enabled` from
`glab api projects/onetimesecret%2Fonetimesecret` before requesting CI
and again before merging. A pipeline cannot read that setting, so
`MERGE_TRAINS` in [.gitlab-ci.yml](.gitlab-ci.yml) tells the
[CI rules](.gitlab/ci/rules.yml) which state applies. Whoever changes
the setting changes the variable with it. If the two disagree, report
it and go by the jobs that ran.

In both states a draft runs lint and build, and marking an MR ready does
not trigger another pipeline. Check for a run created after the MR became
ready, on that revision. If missing, start it once with
`.agents/skills/merge/start-ready-pipeline.sh <iid>`, which also cancels
the pipeline the draft left behind if that has a `draft-gate` job. GitLab
keeps that one running, because its auto-cancel skips a pipeline on the
same commit. After **Run pipeline** on the MR's Pipelines tab, run the
script too, or cancel the older pipeline there if it has that job. The
script starts no second run if there is one queued, running or passed on
the MR's head that was created since the MR became ready, since its
target branch last changed and since it last got a label that the CI
rules read (`ci:full`, `ci:auth`). Container E2E, install and boot checks are scheduled
nightly on `develop`. Some appear as manual jobs on matching MRs. Verify
coverage from the jobs that ran.

**While trains are off**, a ready MR's own pipeline adds the applicable
smoke checks and the full set of jobs selected by the MR's paths. It is
the last run before the merge. GitLab stops a merge over a failed or
missing pipeline only if the project requires a successful one
(`only_allow_merge_if_pipeline_succeeds`). A pipeline created while the
MR was a draft, with lint and build only, does not satisfy it: its
`draft-gate` job is never started, so the pipeline stays blocked. That is
its normal end state, not a failure, and there is nothing to start in it.
Once the ready pipeline has started, confirm that it was created after the MR
became ready, that it tests the reviewed SHA and that it has the `test`
and `e2e` jobs for the MR's paths. Then set auto-merge pinned to that
SHA and move on: GitLab merges when the pipeline passes and drops
auto-merge if it fails. Nobody waits for the result. Every push to a ready MR starts another full run, so keep
the MR in draft while iterating. A draft runs the full set only with the
`ci:full` label.

**While trains are on**, every merge into `develop` goes through the
merge train, and the train pipeline runs the full set. A ready MR's own
pipeline adds only the applicable smoke checks. At most two train
pipelines run at once; a third MR waits in the queue. Once review and
checks pass, use auto-merge pinned to the reviewed SHA, which queues the
MR. With `merge_train_enforcement` set to `enforce_for_all_users`,
**Merge immediately** is hidden and the API refuses a direct merge, for
maintainers and owners too. With `allow_bypass` GitLab does not refuse
it, and the rule stays the same: never merge immediately. When a CI,
auth or migration change needs full coverage before the train,
coordinate one queued or running full MR pipeline at a time per batch,
and apply `ci:full` before starting the run. Save the reason, source SHA
and pipeline link with the owner's record of the request.

Check the latest target pipeline before requesting full CI and again
before merging or queueing. Keep other work moving locally. GitLab reads
labels at pipeline creation. `ci:auth` adds the auth jobs only to a
pipeline that runs the full set: a draft's pipeline, and while trains are
on a ready MR's, also needs `ci:full`.

Compare a failed example and its log with the target revision the run
tested. Record a runner incident separately from its job retry. Follow
the procedure below for a broken target. When the target advances,
follow the replacement train. Avoid pushing a target sync to a queued
source. If a fix changes the source, repeat review and checks, and
verify auto-merge again if it was set. Confirm the successful run and
the merge on the target.

We use the [ten-MR comparison](docs/development/ruby-mr-comparison.md)
to review waiting time, canceled work and regressions before reconsidering
the train limit.

### When `develop` fails

Revert first. When a `develop` pipeline fails because of a merge, revert
that merge before anything else merges, then fix the change in a new MR
that applies it again. Other MRs wait until the revert merges: their
pipelines, in the train or their own, would run on top of the broken
commit.

The failing pipeline's own merge may not be the one at fault. The next
merge into `develop` cancels the older `develop` pipeline unless its
browser suites (`e2e-full-auth`, `e2e-tenant-connect`) have started, so a
failure can come from any merge since the failed job last passed on
`develop`. Find the merge before you revert:

1. In the project's pipeline list, filtered to `develop`, go back to the
   last pipeline in which the same job passed, and take its commit. The
   nightly pipeline counts. A green pipeline without that job does not: a
   push runs only the jobs its own paths select.
2. List the merges after that commit:

   ```sh
   git fetch <remote>
   git log --first-parent --oneline <last passing sha>..<failing sha>
   ```

3. If there is one, revert it. If there are several, look for the one that
   changed what the failing example tests. If that does not settle it, run
   the example at each merge, halving the list:

   ```sh
   git bisect start --first-parent <failing sha> <last passing sha>
   git bisect run tests/lanes/run --only <path>:<line>
   git bisect reset
   ```

   For a job that does not run locally, open the cancelled `develop`
   pipeline of a merge in the middle of the list and select **Retry**. It
   runs the cancelled jobs again on that commit.

A canceled `develop` pipeline is not a failure and needs no action. If a
job failed before the cancellation, the pipeline shows as failed: treat it
as any other failure. The nightly pipeline runs every `test` and `e2e` job
that a push can select, on the head of `develop`.

While an MR from `develop` is open (a promotion to `main`), a push to
`develop` starts no branch pipeline. The promotion MR's latest pipeline
is then the run that tests each new merge: read it as well wherever this
section names a `develop` pipeline. The branch pipeline that started
before the promotion opened still reports on its own commit. Each merge
into `develop` starts a new pipeline for the promotion and leaves the
earlier ones running, so each run tests `develop` as of one merge.

```sh
git fetch <remote>
git switch -c revert/<iid> <remote>/develop
GIT_EDITOR=true git revert -m 1 <merge commit sha>
git push -u <remote> revert/<iid>
```

`<remote>` is the Git remote whose URL is the GitLab project
`onetimesecret/onetimesecret`. Its name differs between clones: read it
from `git remote -v`. It is `origin` in a clone made from GitLab.

Open the revert MR with a link to the failing pipeline and merge it as
any other MR merges: queued with auto-merge while trains are on, directly
after its ready pipeline passes while they are off. The **Revert** button
on the merged MR creates the same revert. If the revert conflicts, stop
and ask the MR's author.

First rule out the environment. A job that failed on a runner or an
outside service (a registry timeout, `git fetch` errors, a full disk)
gets a retry, not a revert. Compare the failing example with the job's
last passing run on `develop` before deciding.

A green `develop` pipeline does not cover every job. A push to `develop`
does not select the migration jobs, `visual` or `acme-pebble`
([CI rules](.gitlab/ci/rules.yml)). After a merge, the migration jobs and
`acme-pebble` next run in the nightly pipeline, and `visual` in the next
MR that changes its paths. For a change to those paths, check that the
jobs ran in the MR's last pipeline before the merge.

While trains are on and enforced, if the train itself cannot run, for
example during a GitLab or runner outage, and a change must merge, a
project owner sets `merge_train_enforcement` to `allow_bypass`, merges,
sets it back to `enforce_for_all_users`, and records why on the MR.

### Committing with unstaged work

Partial staging is supported; concurrent writes during hooks are not safe.
Before committing, pause other writers in the same Git worktree (agents,
autosave, formatters, and generators) and wait for in-flight edits to finish.
Keep them paused until the entire commit command returns, including its
message and post-commit hooks. Use separate Git worktrees for agents that
need to edit and commit independently; assigning different files in one
worktree is not sufficient isolation.

The [upstream pre-commit documentation](https://pre-commit.com/#pre-commit)
explains: “pre-commit only runs on the staged contents of files by temporarily
stashing the unstaged changes while running hooks.” This covers unstaged
tracked changes across the worktree, not just files selected for linting.
The saved changes are a patch at the path printed by pre-commit, not an entry
in `git stash list`; ordinary untracked files are not included.

- **After auto-fixes:** review the diff and selectively re-stage the intended
  changes before retrying. Do not blindly stage unrelated work.
- **If restoration fails:** stop other writers, preserve the printed patch
  file and the current worktree contents, and inspect the diff before trying
  recovery. The patch contains the original snapshot, not necessarily writes
  made during hooks; do not assume it can recover those later edits. The
  [upstream restore implementation](https://github.com/pre-commit/pre-commit/blob/main/pre_commit/staged_files_only.py)
  retries a conflicting patch after checking out indexed contents again,
  which can overwrite concurrent edits.
- **Do not bypass hooks to coordinate writers:** `SKIP=...` skips individual
  hooks, not framework stashing. `git commit --no-verify` does not suppress
  our `prepare-commit-msg` or `post-commit` hooks. Keep the worktree quiet
  instead.

## Where to ask

- Bugs and feature requests: [GitHub issues](https://github.com/onetimesecret/onetimesecret/issues)
- Questions about usage or self-hosting: [docs.onetimesecret.com](https://docs.onetimesecret.com) first, then an issue
- Security vulnerabilities: **not** in a public issue — see [SECURITY.md](SECURITY.md)
- Support options: [SUPPORT.md](SUPPORT.md)

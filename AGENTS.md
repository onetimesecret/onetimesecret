# AGENTS.md

Guidance for coding agents and AI reviewers working in this repo.

## Project claims and source authority

### Attribution

Do not infer project terminology or guarantees from repetition. Before attributing a claim to the project, locate an authoritative primary source and provide its exact wording. Treat delivery notes, commit messages, agent output, and documents created or modified during the current task as leads, not evidence. If the wording is absent, call it an interpretation or proposal. Never place paraphrases in quotation marks.

### Authoritative sources

Authoritative sources must be identified explicitly; repository presence alone does not confer authority. Accepted specifications and ADRs may establish project claims only within their stated scope. Delivery notes, commit messages, issue discussions, summaries, and agent-authored text are non-authoritative unless an authoritative source incorporates them explicitly.

### Normative claims

For normative claims concerning security, privacy, compatibility, persistence, or data loss:

1. Cite the authoritative source and its exact wording.
2. Distinguish quotations, paraphrases, interpretations, and proposals.
3. Do not use material created or modified during the current task to validate that task’s claims.
4. If no authoritative wording exists, report the claim as unsupported.

## Working

### Choose the repository before editing or delegating

- Use independent clones. Check `git remote get-url origin` and
  `git remote get-url --push <remote>` before work starts. Recheck the
  destination and MR target before pushing. Include the project and base
  branch in each handoff. An issue's location does not decide where to fix it.
- Implement every application bug and vulnerability fix, including tests
  and changelog fragments, in `onetimesecret/onetimesecret`. Use a branch
  from `develop` unless another release branch is requested. Run CI and
  review the code in that project. For undisclosed work, keep changes
  local until public disclosure is authorized. Draft MRs are public too.
- In `onetimesecret/internal/onetimesecret-internal`, keep private reports,
  audit evidence, and review tooling. Use audit branches targeting `main`.
  Record the application MR and reviewed commit there. Keep private issue
  links and audit details out of public commits and MRs. Downstream syncs
  import published code. If asked to fix the application while in this
  clone, switch to the application clone before editing.
- Install the pre-push guard once per clone, including temporary clones.
  From each clone run `/path/to/onetimesecret/tools/setup/guard-internal-push.sh --install`
  using the application checkout. If blocked, check the remote and outgoing
  commits. Never skip the hook to send a fix to the audit project.

Default to executing the next obvious step instead of asking permission each
turn; ask only when irreversible.

| Situation                  | Action                                                    |
| -------------------------- | --------------------------------------------------------- |
| Technical approach unclear | Choose based on known best practices and convention       |
| Two valid implementations  | Choose based on the longterm health of the codebase       |
| Error after 3 attempts     | Document in BLOCKED.md, switch to next available task     |
| Ambiguous requirement      | Apply most reasonable interpretation, document assumption |

### Delegated findings

When delegated research or review produces findings used to drive edits,
assign stable IDs and explicitly disposition every item. Reconcile the complete
ledger against the final diff before reporting completion. Reuse the original
agent session when practical; otherwise give the ledger and final diff to a
fresh reviewer. Unresolved correctness, security, data-loss, and destructive-
operation findings block completion.

### Large Tasks

When context gets large: write current state to tasks/mission.md. Include: what's done, what's next, what's blocked, any open questions. The next session should be able to continue from tasks/mission.md without reading the full history.

### Using git

NEVER AMEND, RESTORE or REBASE unless asked.

Before committing, coordinate with all writers in the same worktree: pause
other agents, autosave, formatters, and generators; wait for in-flight writes
to finish; and keep them paused until the entire commit command returns.
Do not commit while delegated edits are still running, even on different
files. If writers cannot be paused, defer the commit or use separate Git
worktrees for independently editing and committing agents.

Two clarifications to “stashes unstaged files on every commit”:

- Pre-commit saves a patch when unstaged tracked changes exist, not an entry
  in `git stash list`. Ordinary untracked files are not included.
- The patch and temporary checkout cover unstaged tracked changes across
  the worktree, not just files staged for commit or selected for linting.
  Assigning different files to agents does not isolate them from this operation.

Partial staging is supported; concurrent writes during hooks are not safe.
Review auto-fixes and selectively re-stage only intended changes.
For restoration failures and bypass limitations, follow
[Committing with unstaged work](CONTRIBUTING.md#committing-with-unstaged-work).

Use `--no-pager` to avoid hanging on paging. Pipe to head or tail if you suspect a large output. For example:

```bash
git --no-pager diff
git --no-pager show abcd1234 | head -n 20
```

### Responses

Use short responses. Write in plain language.

#### Incomplete and deferred work

Do not conflate technical merits or risk with development hygiene. Scope, PR size, and workflow may explain why a fix should be delivered separately; they do not establish that the remaining behavior is acceptable or that deferral is justified.

## Pull Request Reviews

### Security-posture decisions

- Changes that widen access, including on error paths, require explicit
  operator approval.
- Verify a finding’s claimed failure on the current baseline before applying
  its prescribed fix.

### Repo conventions (not defects; do not flag in review)

- Session data is stored under string keys, never symbols. Reads and writes
  agree on string keys by design.
- Times are stored in UTC and converted only at the display edge.
- OAuth connect-intent binding is enforced transitively via the single
  `session['omniauth.state']` slot (omniauth-oauth2 >= 1.9 rejects mismatched
  callbacks). Explicit per-intent transaction binding is not required.
- Onetime::Session::Sidecar stores per-value Redis keys with individual TTLs. Single-use
  semantics come from short-TTL delete-on-read keys; expiry is not data loss.
- Issuerless SSO providers (GitHub, Google) are refused on tenant surfaces
  (`refuse_issuerless_on_tenant?`); identity lookups never match across
  surfaces on the `(provider, '', uid)` key.

These exemptions describe the _current_ mechanisms. A PR that modifies the
mechanism enforcing an invariant (e.g. the omniauth-oauth2 version or state
slot handling, Onetime::Session::Sidecar TTL/delete-on-read behavior, the issuerless
refusal path) puts that invariant in scope: review the change against the
invariant rather than exempting it.

### Non-blocking observations

Findings without a concrete failure scenario are not defects, but structural
or architectural observations (extraction candidates, complexity hotspots,
missing abstractions) may be raised as explicitly non-blocking follow-up
suggestions.

### Running tests

Run Ruby tests ONLY through the lane runner — never invoke `rspec`,
`rake spec:*`, `rake try:*`, or `try` directly. Only `tests/lanes/run`
clears the dev shell's entire exported environment except a six-name
keep-list, then loads the lane env pointing at the dockerized test
services on 127.0.0.1 21xx ports. A raw invocation inherits ambient env
and can reach dev data.

```console
$ tests/lanes/run --list     # all lanes and overlays
$ tests/lanes/run unit       # try:unit + spec:fast (most changes)
$ tests/lanes/run full-pg    # Postgres-backed auth integration
$ tests/lanes/run simple --only path/to/one_spec.rb[:LINE]
```

Use `--only <path>` (repeatable) while iterating: it runs just that file
in the lane's environment — seconds instead of minutes — with the same
env scrub. `*_try.rb` routes to tryouts, everything else to rspec. It
skips the lane's other tasks, so run the whole lane before pushing.
`path:LINE` works for both: rspec takes a list (`:12:34`) and a describe
line runs its whole group; tryouts takes a line or a range (`:19-45`).
On a CI failure the first command is `tests/lanes/run --only <path>:<LINE>`
with the path and line from the CI log (the lane is inferred;
`tests/lanes/run --which <path>` prints it), and the full lane runs once
before the push.

The runner needs bash 5+ (macOS ships 3.2: `brew install bash`) and
starts the backing services itself if they aren't up
(`docker compose -f compose.test.yml up --wait -d`). Vitest, lint, and
type-check need no services or lane: run them via pnpm directly.
Details: `tests/lanes/README.md`.

The shell scripts CI runs (`tools/ci/`, `tools/oci/`, `.github/scripts/`)
are tested outside the lane runner — they touch no datastore and no Ruby.
Run `bin/testsuite run` for those, and `bin/lint shell` for
shellcheck/actionlint. Both also run in the GitLab pipeline, as the
`shell-tests` and `shell-lint` jobs. `bin/lint --help` lists the other
checks (version pins, CI secrets, ADR references).

**Dev-environment worktrees**: The `.test-mode` sentinel file marks a
repo checkout that has loaded the test environment. Do not run tests
unless `.test-mode` already exists. When the required Ruby version
(`.ruby-version`) is already available, run `bin/setup --test` to enable
proper test mode. `bin/setup --test` creates `.test-mode` with or
without direnv; with direnv installed it also wires `.envrc` so every
shell in the checkout runs with the test environment.

### Coordinating merge requests

- Assign one session to push, request CI and monitor each MR. Use the
  [review round skill](.agents/skills/mr-review-round/SKILL.md) from
  draft through handoff. Run focused checks locally, finish the affected
  lanes and batch related fixes into one push. Report the tested SHA,
  commands, results and gaps. For boot, upgrade or deployment configuration,
  compare pinned candidate and baseline images in QA Garden when authorized.
- When authorized to post, publish the first substantive review promptly
  and save its GitLab note link. Keep private reviews private. Record
  owner evidence for exceptional full runs in the session.
- Merge trains are a project setting that can be on or off. Read
  `merge_trains_enabled` before requesting full CI and before merging
  (`CONTRIBUTING.md`, "Review rounds and the GitLab merge train"). With
  trains off, a ready MR's own pipeline is the full run. With trains on,
  use the two-slot train for routine full runs and coordinate at most one
  queued or running pre-train `ci:full` pipeline per batch.
- Check the target before requesting full CI and again before merging or
  queueing. Continue local work in parallel. With trains on, follow
  GitLab's replacement train pipelines. Leave a queued source alone unless
  it needs a fix.
- Reuse passing full MR CI when the reviewed source SHA is unchanged and
  intervening target changes are compatible. Do not rerun full CI or merge
  `develop` into the source solely because `develop` advanced. Review the
  intervening changes and record the tested source and base, current target
  and compatibility conclusion. Use focused checks to resolve a specific
  concern. Request another full run only when the source changes, required
  coverage is missing or invalid, or a concrete integration risk needs it.
  Record the reason. Queued or running target jobs with no known failure
  are not an additional merge gate. Do not wait for every historical target
  pipeline to finish. Preserve required GitLab checks and the broken-target
  rule below. See the merge skill's
  [CI reuse procedure](.agents/skills/merge/SKILL.md#ci-reuse-when-the-target-advances).
- When `develop` fails because of a merge, revert first: open a revert
  MR for that merge and merge it before anything else
  (`CONTRIBUTING.md`, "When `develop` fails"). A newer merge cancels an
  older `develop` run, so first find the merge at fault among those since
  the failed job last passed there. Fix the change in a new MR after the
  revert merges. A runner or outside-service failure gets a job retry, not
  a revert.
- Compare the failing example and log with the target at the revision
  tested. Distinguish inherited failures, new failures, runner problems
  and unknowns. A matching job name alone is insufficient.
- Follow the [comparison protocol](docs/development/ruby-mr-comparison.md)
  for ten-MR measurements. The coordinator collects GitLab evidence,
  including nightly jobs, retries and runner incidents. Count only
  confirmed agent runs. Keep missing evidence unknown.
- For an authorized merge, follow the [merge skill](.agents/skills/merge/SKILL.md)
  and pin the merge to the reviewed SHA. With trains on, use auto-merge
  and follow the train: never merge immediately or ask for an override,
  whether or not GitLab refuses it. With trains off there is no train
  run: once a pipeline created after the MR became ready has the `test`
  and `e2e` jobs on the reviewed SHA, set auto-merge pinned to that SHA
  and move on. Do not wait for CI. Keep unrelated changes off queued
  branches.

## Terms and phrases to avoid

Do not use any of the following terms or phrases or sentence structures:

- holds, claims, lands
- "A isn't only B, but also C"

## Replying to review comments

- Every P1 gets a binary disposition before merge: fixed (cite the commit),
  refuted (one short reply citing the relevant invariant), or ticketed.
- Refutations are one paragraph max.

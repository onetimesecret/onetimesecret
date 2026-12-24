---
name: merge
description: >-
  Merge the current onetimesecret change into its target branch through a
  GitLab merge request on gitlab.com/onetimesecret/onetimesecret using glab.
  Invoke only when the user has explicitly requested merging (Merge Change,
  /merge, or asking to merge this change). Do not invoke merely for review,
  preparation, passing checks, or skill installation.
disable-model-invocation: true
metadata:
  delta-action: land
---

# Merge (GitLab, onetimesecret)

This skill carries out an explicit merge request for the onetimesecret
repository. Being invoked (Merge Change, `/merge`, or an equivalent user
request) is the merge request: proceed through the workflow. Do not reply that
you are waiting for an explicit merge request, and do not ask again whether to
merge. Stop only for the genuine blockers named below. Whenever you stop, state
plainly that the change has **not** been merged and why.

Success means the merge request is merged in GitLab and its merge commit is on
`<remote>/<target>`. Committing, pushing, opening a merge request, or starting a
pipeline is not success.

## Fixed facts

- Forge: GitLab, project `onetimesecret/onetimesecret`.
  Pass `-R onetimesecret/onetimesecret` to `glab mr` and `glab ci` commands.
  For `glab api`, use the explicit URL-encoded project path shown below;
  it does not accept `-R` or `--jq`.
- Git remote: the one whose URL is that GitLab project, written `<remote>`
  below. Remote names differ between clones, so read it from
  `git remote -v` and do not assume one: it is `origin` in a clone made
  from GitLab, and `origin` is GitHub in a clone made from there. Stop if
  no remote has that URL. Do not push to or open pull requests on GitHub
  or any other remote.
- Merge method: merge commit (project `merge_method: merge`). Never pass
  `--squash` or `--rebase`.
- Protected/never-commit branches: `main` and `develop` (GitLab protected;
  nobody can push to `develop`), and `rel/*` (`no-commit-to-branch` in
  `.pre-commit-config.yaml`).
- Merge trains are a project setting that can be on or off
  (`CONTRIBUTING.md`, "Review rounds and the GitLab merge train"). While
  they are on, every merge into `develop` goes through the train. While
  they are off, the MR's ready pipeline is the last run before a direct
  merge. Step 5 reads which state applies. Never change the setting.
- Conflict preference: **pause**. Never resolve merge conflicts yourself.
- Git rules (`AGENTS.md`, "Using git"): never amend, restore, rebase, or
  force-push. Prefix editor-capable git commands with `GIT_EDITOR=true`.
- Avoid the terms listed in `AGENTS.md` ("Terms and phrases to avoid") in
  commit messages, merge request text, and changelog fragments.

## 1. Preflight

Confirm which session owns pushes, CI requests and monitoring. Pick up its
[review record](../mr-review-round/SKILL.md) and reuse checks for the same
revision. If another session owns the MR, coordinate a handoff first.

1. `git --no-optional-locks status --short --branch` and
   `git --no-pager log --oneline -10`.
2. `git fetch <remote>`.
3. Identify the change to merge from the conversation and diff. Unrelated
   uncommitted edits stay untouched: do not stage, stash, reset, or discard
   them. If you cannot tell which edits belong to the change, stop and ask.
4. Determine the target branch, in order:
   - the target branch of an existing open merge request for the current branch
     (`glab mr list -R onetimesecret/onetimesecret --source-branch <branch> -F json`);
   - a branch the user named;
   - otherwise `develop`, the target for feature work. Check it against
     `default_branch` in the JSON returned by
     `glab api projects/onetimesecret%2Fonetimesecret`. Stop if the
     request fails or the field names another branch; do not guess.

## 2. Prepare the branch and commits

1. If you are on `main`, `develop`, or `rel/*`, create a focused, descriptive
   branch for the change (`git switch -c <type>/<short-name>`; include the issue
   number when there is one, e.g. `fix/4734-...`, which the
   `add-msg-issue-prefix` hook in `.pre-commit-config.yaml` reads).
2. Stage only the change's files and commit with a concise, imperative message
   in the repository's `type(scope): subject` style. Let the pre-commit hooks
   run; if one rewrites files, inspect and stage those fixes and commit again
   (a new commit, not an amend). If a hook fails for a real reason, fix it.
3. Changelog (`changelog.d/README.md`, config `changelog.d/scriv.ini`): add a
   fragment with `scriv create`, then edit it, only when the change affects
   behavior, requires migration steps, or would surprise someone upgrading.
   Internal changes (refactoring, CI, dependency bumps) need none. Add a
   separate fragment under the `AI Assistance` category when AI assistance was
   significant. Describe impact, not implementation.
4. If the change alters a documented setup command, update those docs in the
   same change (`CONTRIBUTING.md`, "Pull requests").
5. Generated artifacts under `generated/` are never hand-edited
   (`CONTRIBUTING.md`); regenerate from sources instead.

## 3. Local verification (proportional to the change)

Local runs are a safety net, not a substitute for the required pipeline.

- Ruby: only through the lane runner, never raw `rspec`/`rake`/`try`
  (`AGENTS.md`, "Running tests"; `tests/lanes/run`, `tests/lanes/README.md`).
  Run tests only if `.test-mode` already exists in the checkout.
  - `tests/lanes/run --which <path>` to find a spec's lane.
  - `tests/lanes/run <lane> --only <path>[:LINE]` while iterating.
  - `tests/lanes/run <lane>` once for the full affected lane before pushing
    (`unit` covers most changes).

  If `.test-mode` is absent, follow the setup steps in `AGENTS.md`.
  If setup is blocked, report the missing coverage. Never run the suite
  against the development environment.

- Frontend (no services needed; scripts in `package.json`):
  `pnpm test`, `pnpm run lint`, `pnpm run type-check`.
- For CI shell scripts under `tools/ci/`, `tools/oci/` or `.github/scripts/`,
  run `bin/testsuite run` and `bin/lint shell` (`AGENTS.md`, "Running tests").
- For boot, upgrades or deployment configuration, use the review round's
  paired QA Garden check before requesting early full CI. Report missing
  evidence if deployment access or authorization is unavailable.

If a check fails, fix the change or stop and report it. Do not bypass hooks
(`--no-verify`) on the branch being merged.

## 4. Publish and open or update the merge request

1. `git push -u <remote> <branch>` (never to a protected branch; never force).
2. Follow `.gitlab/merge_request_templates/Default.md`. Record what changed,
   any related issues, the tested SHA, commands, results and skipped checks.
   Write the description to a temporary file.
3. If no merge request exists, start a draft with
   `glab mr create -R onetimesecret/onetimesecret --source-branch <branch> --target-branch <target> --title "<title>" --description-file <file> --draft --push=false --yes`.
   If one exists, update its description only if it is materially stale
   (`glab mr update <iid> -R onetimesecret/onetimesecret --description-file <file>`).
4. Record the merge request IID and URL.

## 5. Gate: conflicts, review, and pipeline on the current head

Read the merge request state:
`glab mr view <iid> -R onetimesecret/onetimesecret -F json`. Use `sha`,
`has_conflicts`, `detailed_merge_status`, `head_pipeline`, `state`, and
`target_branch`.

For the paginated API requests below, wait for successful completion and process
all returned pages before evaluating the gate. If retrieval or parsing fails,
or the results are incomplete or unverifiable, stop with "not merged"; never
treat partial output as a complete result or an error as an empty list.

1. **Conflicts (pause).** If `has_conflicts` is true or
   `detailed_merge_status` reports conflicts, stop. Report "not merged", list
   the conflicting files (e.g. from a trial
   `git merge --no-commit --no-ff <remote>/<target>` followed by
   `git merge --abort`), and wait for the user's
   decision. If the branch is merely behind and the user's decision is to update
   it, merge the target in (`GIT_EDITOR=true git merge <remote>/<target>`), never
   rebase; if that merge conflicts, `git merge --abort` and pause as above.
2. **Discussions and review.** List discussions with
   `glab api projects/onetimesecret%2Fonetimesecret/merge_requests/<iid>/discussions --paginate`.
   Every resolvable discussion must be resolved, and every P1 needs a
   disposition: fixed (cite the commit), refuted (one short reply citing the
   relevant invariant), or ticketed (`AGENTS.md`, "Replying to review
   comments"). Check both even when project settings change. Preserve
   the first substantive published review link. Respect private review
   instructions. A missing public timestamp is a measurement gap.
   Changes that widen access require explicit operator approval (`AGENTS.md`,
   "Security-posture decisions"); stop if that approval is absent. Do not
   resolve someone else's discussion without addressing it.
3. **Live settings.** Re-read target protection and merge settings:
   `glab api projects/onetimesecret%2Fonetimesecret/protected_branches --paginate` and
   `glab api projects/onetimesecret%2Fonetimesecret`. Read `merge_method`,
   `merge_trains_enabled`, `merge_train_enforcement`,
   `only_allow_merge_if_pipeline_succeeds`,
   `only_allow_merge_if_all_discussions_are_resolved`, and
   `approvals_before_merge` from the returned JSON. Check applicable
   approval rules on the MR. Stop if a request fails or any required
   setting cannot be verified.
   Satisfy anything they require (e.g. approvals). If `merge_method` is no
   longer `merge`, stop and report it rather than guessing.

   `merge_trains_enabled` selects the path from here on. Say which state
   you read. With trains on, the train pipeline runs the full set of
   test and e2e jobs, and section 6 queues the MR through auto-merge.
   Report `merge_train_enforcement` and `max_pipelines_per_merge_train`;
   whatever they read, queue only through auto-merge. With trains off,
   the ready pipeline below is the last run before the merge, and
   section 6 sets auto-merge on it as soon as it has started. In both
   states nobody waits for CI: GitLab does.

   The CI rules cannot read the setting. They read `MERGE_TRAINS` in the
   target branch's `.gitlab-ci.yml`
   (`git show <remote>/<target>:.gitlab-ci.yml`), which a project CI/CD
   variable of the same name overrides. `on` goes with trains on and
   `off` with trains off. If they disagree, report it and go by the jobs
   that ran: with the variable `on` and trains off, no pipeline before
   the merge runs the test and e2e jobs unless the MR has `ci:full`.

   `only_allow_merge_if_pipeline_succeeds` ("Pipelines must succeed")
   should be true. If it is false, report it: auto-merge still waits for
   the pipeline, but anyone can then merge an MR whose pipeline failed or
   is missing, so **Verify the run** below is the only other check.

4. **Ready pipeline.** Check the latest pipeline on the target branch.
   When the target is `develop` and an MR from it is open (a promotion:
   `glab mr list -R onetimesecret/onetimesecret --source-branch develop`),
   a push to `develop` starts no branch pipeline: check that MR's
   latest pipeline as well. The branch pipeline that started before the
   promotion opened still reports on its own commit.
   A canceled `develop` pipeline was overtaken by a newer merge. It is
   not a failure: read the newest one that finished or is running.
   If either failed because of a merge, the repair is a revert MR for that
   merge (`CONTRIBUTING.md`, "When `develop` fails"); do not merge or
   queue this MR until the revert merges. Coordinate with other MR owners
   as described in `AGENTS.md`. When authorized to merge and the review
   checks pass, mark the draft ready with
   `glab mr update <iid> -R onetimesecret/onetimesecret --ready`.
   A draft pipeline covers lint and build. Ready adds applicable smoke
   checks. The full set of test and e2e jobs selected by the paths runs
   in the train while trains are on, and in the ready pipeline while
   they are off. Marking an MR ready starts no pipeline. Inspect the
   MR's pipelines for a matching run created after it became ready.
   Reuse it, including when queued or running.

   With trains on, only request `ci:full` when earlier coverage is
   needed. Before starting one, including by pushing to a ready MR with
   that label, wait for any other full MR run in the batch to finish.
   Apply the label before creation. The two train slots are separate.
   With trains off, a ready MR needs no label for the full set.

   If the required run is missing on the current head, start it with
   `.agents/skills/merge/start-ready-pipeline.sh <iid>`. The script also
   cancels the pipeline that the draft left queued or running, if that
   has a `draft-gate` job. GitLab does not: its auto-cancel skips a
   pipeline on the same commit. If the run was started another way, run
   the script too: it starts no second one if the head has a run that is
   queued, running or passed and was created since the MR became ready,
   since its target branch last changed and since it last got a label
   that the CI rules read (`ci:full`, `ci:auth`). It does start one after
   a failed run, so inspect the failed jobs first. If it stops because it could not read an answer from
   GitLab, run it again. Without the script, use **Run pipeline** on the
   MR's Pipelines tab, then cancel the older pipeline there if it has a
   `draft-gate` job. Never cancel one without that job: it can be a full
   run. The script leaves it alone and names it.
   For early full runs, capture the trigger, source SHA and pipeline ID
   in the owner session and verify the actual jobs.

5. **Verify the run.** Identify an applicable MR pipeline for the reviewed
   source SHA. Reuse successful full results under **CI reuse when the
   target advances** below. For a detached MR pipeline, match its SHA
   to the reviewed source SHA. For merged results and trains, verify this
   MR's ref and check the pipeline
   commit's `parent_ids` for the exact source SHA with
   `glab api projects/onetimesecret%2Fonetimesecret/repository/commits/<pipeline-sha>`.
   An unrelated branch pipeline or external review check cannot satisfy
   this step. If the head changes, review the new changes and repeat the
   checks before merging or queueing.
6. **Let GitLab wait.** With trains on, require a successful MR
   pipeline for the verified revision before requesting auto-merge:
   check lint, build and applicable smoke checks, or the full suite with
   `ci:full`. With trains off, do not wait for the result. Confirm only
   that the ready pipeline will run the full suite, then go on to
   section 6, where auto-merge waits for it. List the jobs with
   `glab api projects/onetimesecret%2Fonetimesecret/pipelines/<pipeline-id>/jobs --paginate`
   and confirm that the `test` and `e2e` stages have the jobs the MR's
   paths select (`.gitlab/ci/rules.yml`), whatever their status. The
   `container-e2e` jobs in the `e2e` stage are outside this check: in a
   merge request they are manual and allowed to fail
   (`container-e2e-checks` in `.gitlab/ci/rules.yml`), so one with no
   result is not a missing result and does not need to be started. A
   pipeline created while the MR was a draft has none of them. While
   trains are off it also stays blocked on its `draft-gate` job. Do not
   start that job: request a new pipeline as in **Ready pipeline** above.
   With trains off, GitLab drops auto-merge when that pipeline fails;
   coming back to the MR and finding it open starts the diagnosis below.
   Diagnose a failed train before queueing again. With trains on, monitor
   existing queue entries and follow GitLab's replacement train pipelines.
   Stop on missing, skipped or unverifiable required results or a
   cancellation with no applicable successful run or replacement. Inspect
   failed jobs before retrying. Compare examples and logs with the tested
   target revision. For a confirmed transient failure, retry only the
   affected job when GitLab permits it. Record
   the original job, incident evidence and retry result separately. For a
   failing Ruby example, first run `tests/lanes/run --only <path>:<LINE>`.
   Fix in-scope causes, run the affected lane, push related fixes
   together and repeat the checks.

### CI reuse when the target advances

A newer `develop` commit alone never justifies manually rerunning full CI.
When the reviewed source SHA is unchanged, keep the passing full MR run
if the intervening target changes are compatible. The tested base does
not have to equal the current target SHA.

1. Verify that the selected pipeline tested the exact reviewed source SHA
   as described above. Confirm that the successful run covered the required
   jobs. A run lacking required test or e2e coverage, or a run for an older
   source SHA, cannot supply this evidence.
2. Review changes from the tested base to the current target for effects on
   the MR's behavior, dependencies, configuration, test environment and CI
   coverage. Resolve a specific uncertainty with focused checks. Record
   the tested source, pipeline ID, tested base, current target and the
   compatibility conclusion, including any checks and gaps.
3. If compatible, reuse the passing result and proceed with the authorized
   merge once review and required GitLab checks are satisfied. A target
   pipeline that is queued or running with no known failure adds no merge
   gate. Do not poll every intervening or superseded target pipeline to
   completion. The broken-target rule still applies to an observed failure.
4. If the source changes, review the new diff and verify required CI on
   that source SHA.
   If coverage is missing or invalid, obtain the missing required evidence.
   If an intervening change creates a concrete integration risk, record
   what the existing run does not establish and run the checks needed to
   resolve it. Request full CI only when that risk requires full coverage.
   For a confirmed runner failure, retry the affected job as above.

Do not push a target sync, change the source, cancel a valid run or start
a duplicate full run merely to refresh the tested base. With trains on,
GitLab may replace a train pipeline automatically; follow that replacement
and satisfy the train requirements without requesting duplicate full runs.
Never bypass project-required checks or change the merge-train setting.

## 6. Merge or queue, and monitor

1. Re-read the MR. Confirm the source SHA and target branch name still
   match step 5. If only the target commit advanced, apply **CI reuse when
   the target advances**. Do not require a freshly tested target SHA.
   If already merged, verify the outcome in step 7. If already queued,
   skip submission and monitor that entry. Before a new submission,
   recheck the latest target pipeline and apply the broken-target rule
   in step 5. A newer target alone is no reason to push a source update,
   repeat full CI or wait for an otherwise unrelated target run.
2. Set `iid` to the MR number and `sha` to its verified source SHA. Merge
   through the [GitLab API](https://docs.gitlab.com/api/merge_requests/#merge-a-merge-request),
   pinned to that SHA in both states.

   With trains on, request auto-merge, which queues the MR in the train:

   ```sh
   glab api --method PUT "projects/onetimesecret%2Fonetimesecret/merge_requests/${iid}/merge" \
     -f sha="$sha" -F auto_merge=true
   ```

   With trains off, request auto-merge on the ready pipeline verified in
   step 5 as soon as it has started, with the same command, and move on
   to other work. GitLab merges when that pipeline passes, and drops the
   request if it fails or if the head moves from `$sha`. Never merge
   directly to save time.

3. Confirm queueing or merge on GitLab. If rejected, report the error.
   With trains on, never fall back to an immediate merge. Monitor the MR
   and latest train pipeline by ID. Recheck the source on every
   replacement. If the MR leaves the train, inspect the reason before
   acting. Repeat step 5 for in-scope changes. Respect an explicit
   cancellation.
4. With trains on: if the train fails, diagnose the failure as in step 5.
   If the MR merges, confirm the successful train result for this
   revision and proceed to step 7. Report any unexpected merge or
   missing evidence. With trains off, come back to the MR once its
   pipeline has ended. If it merged, proceed to step 7. If it is still
   open, auto-merge was dropped: read why (a failed job, a new push) and
   return to section 5.

## 7. Confirm the result

1. `glab mr view <iid> -R onetimesecret/onetimesecret -F json`: `state` is
   `merged`; note `merge_commit_sha`.
2. `git fetch <remote>` and
   `git merge-base --is-ancestor <merge_commit_sha> <remote>/<target>`.
   Verify that the merge commit has the reviewed source as second
   parent. With trains on, verify also that the successful train commit
   has that second parent and the same Git tree as the merge commit. A
   preceding train entry can make their first parents differ. If either
   commit is unavailable locally, compare GitLab parent IDs and all
   paginated root tree entries. With trains off, record the tested base
   and target commit used for the merge separately when the target
   advanced. A different first parent or tree due to compatible target
   changes does not invalidate the passing MR result. Verify that the
   merge contains the reviewed source and the target changes covered by
   the compatibility review. Read the result of the target's pipeline for the merge
   commit (the promotion MR's pipeline while one is open, as in section
   5, **Ready pipeline**), and apply `CONTRIBUTING.md`, "When `develop`
   fails", if it fails. If a newer merge canceled that pipeline, say so
   and do not restart it or wait for the next one. Report a pending
   post-merge run separately from the successful MR run; it is not a
   pre-merge gate. Report any missing evidence or mismatch.
3. If the local target branch exists, has no unique commits, and the working
   tree allows it, switch to it and `git merge --ff-only <remote>/<target>`.
   Otherwise leave local branches alone and say why.
4. Report the merge request URL, the merge commit SHA, the target branch, and
   the checks that passed. Do not sync GitHub; mirroring between
   GitHub and GitLab is outside this workflow.

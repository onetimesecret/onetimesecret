# Comparing ten Ruby merge requests

Use the [review workflow](../../CONTRIBUTING.md#review-rounds-and-the-gitlab-merge-train)
for every MR. The comparison runs alongside delivery. One coordinator reads
GitLab and existing session evidence hourly. Owners can keep working in
their current sessions. Collection requires no project changes or CI runs.

## Freeze the comparison before looking at outcomes

The baseline is the [December pilot](https://gitlab.com/onetimesecret/onetimesecret/-/blob/832e84274a15be53fc948d5ade228465bc3768b5/docs/planning/2026-1216-ruby-mr-pilot-comparison.md)
and its [workbook](https://gitlab.com/onetimesecret/onetimesecret/-/blob/832e84274a15be53fc948d5ade228465bc3768b5/docs/planning/2026-1216-ruby-mr-pilot.xlsx).
Keep all ten MRs for the overall comparison. Use only matching jobs for
the timing comparison.

The next window opened on 16 December 2026 at 08:45:30.298903 UTC on
`develop` at `5881bc1315df01983d301075f8d4a0463bbd00c6`. The CI fingerprint
was `acf4257e8b83d961`. Four additional group runners appeared paused
relative to the final baseline sample. Keep that capacity difference
visible even for identical CI files.

1. Page through GitLab MRs targeting `develop` from the cutoff on every
   refresh. Include work merged between checks. Enroll in creation order,
   breaking ties by IID. A changed `.rb` file under `apps/`, `lib/`,
   `spec/`, `tests/` or `try/` qualifies. Check both sides of renames.
   Preserve positive path evidence across pushes.
2. Track the first ten eligible MRs. Include slow, failing and unreviewed
   work. List earlier open work as carryovers with its own review and CI
   data. Record closures and retargets separately and fill those places in
   order. Keep later candidates on file.
3. Fingerprint the tested revision of each pipeline and each first-parent
   change on `develop`. Map `.gitlab-ci.yml` and each immediate entry of
   `.gitlab/ci/` by full path to Git object ID, including subtree IDs. Use
   the first 16 hex digits of SHA-256 over Python's
   `json.dumps(mapping, sort_keys=True).encode()`. Check includes and any
   custom CI path. Equal fingerprints can select different jobs.
4. Use one CI version per window. Keep mixed-version MRs outside the
   matched ten. An unknown version needs investigation. If target CI
   changes before ten finish, report the break, retain the earlier sample
   and start a separate window at the change. Preserve carryovers across
   the boundary. Record project, schedule, runner and coverage changes
   with timestamps and uncertainty. Recheck job definitions after drift.
5. Count a merge once GitLab shows it on `develop`, MR pipelines have
   settled and a successful full train matches the final source parent
   and merge tree. Check the Ruby jobs selected by that revision. A
   synthetic first parent can differ. Keep missing proof visible until
   resolved. Never substitute another MR for a verification gap.

## Evidence to retain

| Measure | Evidence and counting rule |
| --- | --- |
| Review time | First substantive published GitLab review note ID and UTC time through merge, once per MR. Exclude requests, acknowledgements, bot status and readiness changes. Show the number measured, note reviews published after queueing and report sensitivity to those late starts. |
| Checks and first signal | Tested SHA, focused and full lane outcomes, pre-fix failures, and any paired Garden case with both revisions and digests. Record where and when the symptom first appeared if known. |
| Pipelines and queueing | MR ref, pipeline ID, tested SHA, parents, draft or ready history, train, actual jobs and every attempt including retries. Preserve zero waits and leave absent `queued_duration` unknown. Report coverage, median and p95 in seconds. Match exact CI fingerprint, pipeline kind, job name and requested tag set. |
| Cancellations and retries | Sum measured job durations in canceled pipelines, including finished jobs. Group runner-minutes by source update, target replacement, manual action, other and unknown. Distinguish restarts, failed train ejections, manual removals, incidents and same-commit retries. |
| Full runs | Join a verified owner action to the exact source SHA, pipeline ID and actual full jobs. Measure overlap from creation through finish, including queued time. Exclude drafts, smoke runs and trains. Report a lower bound for confirmed agent work and mark missing participation unknown. |
| Capacity | Track runner availability, routing, train limits and observed overlap of waiting heavy auth jobs with generic work on eligible runners. Check runner IDs and missing timings before attributing delays. |
| Coverage and regressions | Compare examples and logs with the tested target. Separate new failures, inherited failures, similar symptoms, runner failures and unknowns. Check the resulting target pipelines and actual nightly job IDs, attempts and results for container E2E, install, boot and register checks. Record missing jobs, quarantines and follow-up fixes. |

Keep session identifiers local. Save only the evidence needed to verify a
check or trigger. A username, branch name or monitoring session cannot
identify the agent that started a pipeline. Leave missing observations
unknown. Keep the raw ledger independent of the generated workbook.

## At ten verified merges

Reconcile merge proofs, review links, job counts and configuration history
with GitLab. Publish overall totals and matched samples side by side in the
comparison and workbook. Show exclusions, sample sizes, coverage changes
and unresolved causes. Report carryovers separately. State which outcomes
remain unmeasured. Review the two train slots and runner contention only
after checking comparable waits, canceled work and regressions. Record
recommendations separately from any decision to change GitLab settings.

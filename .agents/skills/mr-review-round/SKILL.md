---
name: mr-review-round
description: >-
  Coordinate OneTimeSecret GitLab MR review, local fixes, QA Garden checks
  and CI handoff, including when resuming work in an existing session.
---

# Review a change through its next push

Read [Review rounds and the GitLab merge train](../../../CONTRIBUTING.md#review-rounds-and-the-gitlab-merge-train).
Stay within the user's permissions for publishing, deploying, pushing and
merging. A private review ends with findings in chat.

1. Identify the MR owner, target, source SHA, existing checks and any
   active train entry. Reuse verified evidence on that revision. One
   session owns pushes, pipeline requests and monitoring. Reviewers give
   findings to that owner. Continue existing sessions in place.
2. Review the actual diff and unresolved discussions. When publication is
   authorized, post substantive findings or the reviewed scope and verdict
   promptly. Capture the note URL and SHA in the owner session. If an
   earlier substantive note exists, preserve its URL and time. Exclude
   requests for review, status updates and draft transitions.
3. Reproduce a reported failure on the relevant revision. For Ruby use
   [the lane runner](../../../AGENTS.md#running-tests) in a test checkout.
   Record which new examples failed before the fix and any gaps. Run the
   affected lanes before batching related commits into a push. Keep races
   and controlled failures in these tests.
4. For boot, upgrades and deployment configuration, compare the same QA
   Garden case on a pinned baseline and candidate before extra full CI.
   Verify the deployed image independently of matrix `--ref`. Record both
   SHAs and digests, non-sensitive case inputs, UTC time, outcomes and the
   first observed failure. If unavailable, report the gap.
5. Keep work in draft during iteration. Read `merge_trains_enabled`
   from the project, and check the target and any queued entries, before
   requesting CI. With trains on, use the ready run for applicable smoke
   checks and the train for routine full coverage. Coordinate one early
   full run at a time per batch, including pushes to ready MRs already
   labeled `ci:full`. With trains off, the ready run is the full run and
   the last one before the merge: mark the MR ready once, start its
   pipeline with `.agents/skills/merge/start-ready-pipeline.sh <iid>`,
   which also cancels the draft's leftover one if that has a `draft-gate`
   job, and treat each later push to it as another full run. Record why,
   the actual triggering action, source SHA, UTC time and pipeline URL
   together in this session. Confirm the full jobs ran. Keep session
   identifiers local.
6. Report the tested SHA, commands, results, missing checks and any
   unresolved findings. Leave a queued source alone when only the target
   advances. For an authorized merge, continue with the
   [merge skill](../merge/SKILL.md). The
   [comparison coordinator](../../../docs/development/ruby-mr-comparison.md)
   collects evidence from existing activity.

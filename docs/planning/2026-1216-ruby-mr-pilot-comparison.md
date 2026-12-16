# Ten-MR Ruby pilot comparison

**10/10 verified on develop.** Data collected at 16 Dec 08:01:24 UTC. The pilot retained the first ten qualifying Ruby MRs opened after !5138. Each pilot MR has a successful merge train for its final source revision.

The [workbook](./2026-1216-ruby-mr-pilot.xlsx) contains the final MR ledger, queue data, pipeline and job snapshots, runner watch, and configuration history.

## Results

| Measure | Previous ten Ruby MRs | Pilot ten Ruby MRs |
|---|---:|---:|
| Merged | 10 | 10 |
| Median from first substantive published review to merge | 188.15 min (n=10) | 48.25 min (n=4) |
| MR and train pipelines | 45 | 43 |
| Canceled pipelines | 18 | 7 |
| Job attempts with queue time | 1,327/1,680 | 528/537 |
| Median measured job wait | 1.7 s | 5.8 s |
| 95th-percentile measured job wait | 1,283.8 s | 669.7 s |
| Longest measured job wait | 12,795.6 s | 3,953.5 s |
| Runner minutes in canceled pipelines | 680.96 | 384.95 |
| Runner minutes from source replacements | 202.98 | 384.95 |
| Runner minutes from target replacements | 477.98 | 0.00 |
| Runner minutes with unknown cancellation cause | 0.00 | 0.00 |
| Canceled job attempts | 465 | 56 |
| Manual removals | 2 | 0 |
| Train runs and restarts | 12 runs, 9 restarts | 14 runs, 4 restarts |
| Failed-pipeline train removals | 1 documented | 0 documented |
| Repeated job attempts | 2 | 5 |
| Failed job attempts | 69 | 5 |
| Runner-system failure attempts (GitLab) | 0 | 4 |
| New job failures verified | 4 | 0 |
| Failed attempts with unresolved attribution | 64 | 1 |
| Peak confirmed full agent MR pipelines | Unknown | Unknown |

The baseline had 18 canceled, 16 failed and 11 successful pipelines. The pilot had seven canceled and 36 successful pipelines. The failed baseline train removal was recorded on !5123. The baseline had one similar target symptom and 64 failed attempts outside the confirmed-new and similar-target classifications. Cancellation totals sum execution time across jobs in canceled runs, including completed jobs. Local mutation tests are pre-merge coverage evidence. [!5123 train removal](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5123#note_4487485803)

Published review timing was available for 4 pilot MRs. The !5150 review was published about one minute before merge, after the train was already running. Excluding that late timestamp gives 76.70 minutes (n=3). Private reviews, readiness events and bot status messages are excluded. The pilot verified 15 local check receipts across 9 MRs, with partial coverage on !5146 and no matching session found for !5139. The baseline has no verified session receipts in this dataset. The collector excluded 1 verified !5155 push receipt from full-run concurrency because it triggered a ready smoke pipeline. Peak agent full-run concurrency remains unknown for both groups. GitLab was configured for two concurrent train pipelines. [!5150](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5150#note_4496552865), [!5151](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5151#note_4495903708), [!5153](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5153#note_4496015962), [!5155](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5155#note_4496247010)

## Queueing and CI

| Measured queue waits | Previous ten | Pilot ten |
|---|---:|---:|
| Train median | 268.7 s (n=251) | 66.1 s (n=304) |
| Train 95th percentile | 984.3 s (n=251) | 636.1 s (n=304) |
| Draft median | Unknown | 3.6 s (n=71) |
| Ready median | Unknown | 3.1 s (n=153) |
| `heavy-long` median | Unknown | 423.9 s (n=24) |
| `light` median | 7.1 s (n=277) | 2.7 s (n=196) |
| `light linux-amd64` median | 100.8 s (n=6) | 3.5 s (n=3) |
| `light-docker` median | 167.6 s (n=89) | 102.2 s (n=98) |
| `light-docker linux-amd64` median | 894.4 s (n=5) | 222.3 s (n=4) |
| `saas-linux-medium-amd64` median | 0.3 s (n=362) | Unknown |
| `saas-linux-small-amd64` median | 0.1 s (n=220) | Unknown |
| `selfhosted` median | 605.6 s (n=335) | 71.9 s (n=203) |

The strict like-for-like test used CI-file fingerprint, pipeline kind, job name and exact requested runner tags. It found 0 shared groups with queue times. The runner-tag rows above mix different jobs and versions. All 33 ordinary baseline MR pipelines lack reliable readiness classification. The only shared CI fingerprint, `bf876e56d081f3ec`, covers three baseline trains and the !5139 draft. The samples cannot isolate the workflow effect from CI and runner changes. See the Pipelines and Queues worksheets for the underlying samples.

Nine MRs had a passing ready run before their successful train. Every one of those trains added nine Ruby lane jobs absent from the last ready run, including unit, API, billing and simple. The three auth changes !5147, !5153 and !5155 added eight auth and browser job instances each. !5155 added four more applicable checks. !5139 went from draft to a 24-job train with no separate ready run. It was also the only pilot train with the three container E2E image lanes. The subsequent nine used the new rules that put those lanes on the nightly schedule, with optional manual selection for matching MR paths. The nightly also includes the install and boot checks and register scan. Zero nightly executions were visible by the cutoff, so nightly execution coverage remains unverified. [CI rules change](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5141/diffs)

### Changes during the measurement

| When (UTC) | Change | What was observed |
|---|---|---|
| 15 Dec 13:28 | GitLab’s generic successful-pipeline merge check changed from on to off | Audit event 6577706388. Train rules and team workflow are separate. |
| 15 Dec 13:45 | [!5134](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5134) changed draft CI | The baseline spans the change. Drafts then cover lint and build. |
| 15 Dec 14:48 | Protect develop from direct pushes | Audit event 6578662653. Later samples show Maintainers may merge and the train is enforced for all users with two pipeline slots. |
| 15 Dec 14:48 | The daily develop schedule was created | Schedule 4627303, 10:17 UTC. Creation time does not verify a run. |
| 15 Dec 16:27 | [!5137](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5137) changed auth lanes | Added a 25-minute timeout and separate routing. Actual `heavy-long` jobs appear in !5128’s train and in !5147, !5153 and !5155. |
| 15 Dec 18:49 | [!5128](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5128) narrowed translation paths | The !5139 draft and train had different CI fingerprints. |
| 15 Dec 18:49 | [!5140](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5140) updated workflow documentation | The prior 18:33 sample already had enforced trains and two slots. Activation time is unknown. |
| 15 Dec 18:48–19:43 | Two light runners changed to paused across the sample window | No cohort run overlapped the sampling window. The exact pause times are unknown. |
| 15 Dec 21:00 | [!5139](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5139) quarantined two tests | Applied to develop without changing the tracked CI files. !5147 restored one of the two with new deterministic coverage. |
| 15 Dec 21:51 | [!5144](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5144) promoted develop to main | Its jobs were watched as runner activity. The promotion did not change develop’s CI. |
| 15 Dec 22:03 | [!5141](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5141) changed CI gates | Selected heavy checks moved to trains, with a `ci:full` option. Selected scripts gained a retry. Some environment checks moved to nightly or manual. A published merge note reports a brief bypass with no independent audit entry for those switch times. |
| 16 Dec 01:13 and 05:07 | [!5142 on develop](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5142) and [!5154 on main](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5154) routed TypeScript lint through `RUNNER_MEDIUM` | Observed TypeScript lint still requested `light-docker` and ran on runner 61386169. !5154 is outside the Ruby cohort. |
| 16 Dec 05:17–05:35 | Runner 61463193 was observed paused | The target smoke job timed out before running tests on this runner. The retry passed on runner 61384549. The sample does not establish who paused it or when. |
| 16 Dec 06:05–06:14 | The runner resumed accepting train jobs and the team reported a host restart for higher-priority work | Four attempts on !5155 train 3205867688 failed at the runner. Subsequent source updates explain the train cancellations. |

The sampled project settings show train enforcement for all users, two train slots and no skipping. A total of 38 of 43 pilot pipelines used the final tracked CI version. !5139 crossed the translation-rule change, and !5146 and !5147 crossed the !5142 CI version change between draft or ready and train. The pipeline ledger identifies the affected pipeline IDs. The coordinator made no GitLab settings or CI changes. The workbook’s Changes and Settings worksheets record the observation times and reported values.

## Runner watch outside the cohort

- [!5141](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5141) used 113 job attempts across 4 pipelines, with 20.32 runner-minutes in a source-canceled run. The first `api-docs-diff` attempt returned HTTP 429, and the retry passed. [Failed job](https://gitlab.com/onetimesecret/onetimesecret/-/jobs/19013135121) · [Retry](https://gitlab.com/onetimesecret/onetimesecret/-/jobs/19013286395)
- [!5144](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5144) used 171 attempts across 3 pipelines. 426.57 of 668.73 runner-minutes were in canceled runs, including a source replacement and a manual train removal. Its image build on runner 61386169 overlapped three measured !5139 waits requesting `light-docker`. GitLab runner IDs matched for those four jobs. The watch found no measured overlap for !5141 and three distinct shared-tag waits for !5144. These are timing observations without a measured delay attributable to either MR. See the Runner watch worksheet for the individual pipeline groups.

## Carryover from #4052

[!5091](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5091) was opened 14 Dec at 02:41 UTC, before the 15 Dec 14:18 UTC intake cutoff. It still passed review and merged under the pilot workflow. The cohort excludes one real delivery run and its queueing and verification evidence. The separate carryover record preserves 33.48 minutes from scored review to merge and 67 timed attempts across four successful post-cutoff MR and train pipelines. Its earlier failed MR run had 34 untimed attempts. The creation cutoff keeps its earlier CI work outside the ten-MR comparison. [Scored review](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5091#note_4495938468) · [Successful train](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205559787)

Issue #3896’s scoped test coverage merged as !5151, and #3981 merged as !5153. The #4042 session ran the reported seed and alternate ordering on current develop without reproducing the billing failure. It opened no MR.

## Final verification

GitLab shows all ten merges on develop. Every final merge and its successful train share the source parent and the full Git tree. Three trains used a preceding synthetic merge as their first parent.

| MR | Merge into develop | Train |
|---|---|---|
| [!5139](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5139) | [`970f98d7fb`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/970f98d7fb8a0438e1c326fc9892affccdf3b714) · 15 Dec 21:00:15 UTC | [3204286933](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3204286933) |
| [!5146](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5146) | [`4501b1408e`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/4501b1408e321c9157d0ea4dac9b0af2741b0e16) · 16 Dec 01:50:12 UTC | [3205236793](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205236793) |
| [!5147](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5147) | [`f7c718a87f`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/f7c718a87f84199fd9e3dae0b3aa67f815f1a72b) · 16 Dec 01:50:11 UTC | [3205229360](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205229360) |
| [!5148](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5148) | [`15e88f7c9d`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/15e88f7c9d77e16e1aeb06b91e926689ed53f324) · 16 Dec 02:27:12 UTC | [3205343006](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205343006) |
| [!5149](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5149) | [`b77bdb0d36`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/b77bdb0d36a114caa7190e7c027bdfc777ddae11) · 16 Dec 02:34:29 UTC | [3205357151](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205357151) |
| [!5150](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5150) | [`5b70bb90e4`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/5b70bb90e483e27eab9ee3105b97377b60bbe315) · 16 Dec 06:14:03 UTC | [3205858430](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205858430) |
| [!5151](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5151) | [`2762ab7c91`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/2762ab7c9179e76861fb2d6c351cdbf63d1913a9) · 16 Dec 03:46:17 UTC | [3205531977](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205531977) |
| [!5152](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5152) | [`fa0b199fb2`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/fa0b199fb26fbfec61310a192b991a30c5fe6cb5) · 16 Dec 04:16:57 UTC | [3205560237](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205560237) |
| [!5153](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5153) | [`b4594e131e`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/b4594e131e82c25f8778c6ba03abbc0c149e63ae) · 16 Dec 05:15:34 UTC | [3205698506](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205698506) |
| [!5155](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5155) | [`5881bc1315`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/5881bc1315df01983d301075f8d4a0463bbd00c6) · 16 Dec 07:53:27 UTC | [3206153468](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3206153468) |

The !5150 review corrected a strict-mode example that previously passed because of an unrelated pricing warning. Disabling the entitlement check caused both omission examples to fail. Removing the fixture entitlement caused the legacy-plan example to fail. The final source passed the billing lane with 451 tryouts and 1,977 RSpec examples, including 2 documented pending examples, and the billing integration lane with 70 tryouts and 89 RSpec examples. The MR adds catalog validation feedback. This pilot did not establish the staging root cause. [Review and test plan](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5150)

GitLab removed !5150 from its first train after a source update applied the same patches to a newer base. The first train used 3.11 runner-minutes before cancellation. The new SHA required fresh local checks, a new ready pipeline and a new train entry. [Source-update removal](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5150#note_4496422455) · [Final train](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205858430)

The first smoke failure on the !5150 train surfaced in the unchanged frontend MFA suite. The focused file passed all 45 tests locally and the smoke job passed when retried on the same train commit. On !5155, the team attributed four runner-system failures to a host restart for higher-priority work. Three sampled traces showed SSH tunnel EOF while waiting for Docker. Separate source updates canceled three !5155 trains after 359.47 runner-minutes. The final train passed all 32 jobs on the first attempt, and !5155 merged at 07:53:27 UTC. Its subsequent develop push was still running at the final check and is outside the cohort pipeline totals. Its preceding ready run passed all 11 jobs. The exact source passed the 29 targeted domain-anchor examples and the full unit lane with zero failures and 13 pending RSpec examples. The MR description identifies the QA Garden localhost configuration case as an earlier signal. The original Garden run revision and timestamp were unavailable. [!5150 smoke retry](https://gitlab.com/onetimesecret/onetimesecret/-/jobs/19024034724) · [!5155 context](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5155) · [Develop push](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3206207303) · [Interrupted train](https://gitlab.com/onetimesecret/onetimesecret/-/pipelines/3205867688)

The five failed pilot job attempts consist of the four runner-system failures and one transient-looking MFA console assertion whose underlying cause remains unresolved. The baseline records 42 quota failures, 26 script failures and one timeout. Four baseline failure attempts have evidence of a new symptom and one had a similar target symptom. These counts describe observed CI failures with different coverage and attribution, with no measured post-merge regression rate. !5139 quarantined two flaky checks. !5147 restored the signup timing coverage with a deterministic replacement. The invitation-browser quarantine remains. The target-branch runner incident after !5153 occurred before smoke tests started and is tracked separately. [Quarantine](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5139) · [Signup timing replacement](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5147)

## Recommendation

Keep one owner per MR and the two-slot train limit. Run focused checks locally, batch related fixes, and use the full train for routine merges. Avoid updating a queued source merely to match an advancing target. Keep one coordinated full MR run at a time when a change requires that evidence before queueing. Check develop before entering the train and compare failed examples with that tested base. Record a runner incident and its retry separately.
Track the next comparable group under a stable CI version. Record the first substantive review in GitLab, attribute full-run starts to their owner session, and verify the actual nightly coverage. Keep carryovers in a separate table so changes already in flight contribute evidence without changing the cohort.

Use QA Garden for a pinned candidate and baseline when a change concerns boot, upgrade or deployment configuration. Record the two revisions, case result and first observed failure before opening a full MR run. Retain lane-runner tests for controlled failures and races. The pilot lacked the Garden run receipts needed to estimate time saved. Revisit the train limit after a matched comparison. During the pilot five generic self-hosted jobs occupied the only runner that could also take four waiting heavy auth jobs. Measure that competition before trying a dedicated slot. [Review rounds and the GitLab merge train](../../CONTRIBUTING.md#review-rounds-and-the-gitlab-merge-train)

## Cohort membership

Baseline — [!5124](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5124), [!5136](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5136), [!5086](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5086), [!5123](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5123), [!5121](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5121), [!5118](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5118), [!5120](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5120), [!5070](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5070), [!5061](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5061), [!5057](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5057).
Pilot — [!5139](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5139), [!5146](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5146), [!5147](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5147), [!5148](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5148), [!5149](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5149), [!5150](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5150), [!5151](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5151), [!5152](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5152), [!5153](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5153), [!5155](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5155).

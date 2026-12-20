# Develop replay · December 12, 2026

Start with **one group**. Each row in the [manifest](series.txt) begins
at [develop c4d3c86188](https://gitlab.com/onetimesecret/onetimesecret/-/commit/c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15).
The 39 patch files represent 13 independently applicable groups. Several
are tests or corrections to an earlier proposal. The [register](README.md)
records what was observed. The [ledger](REVIEW.md) records what changed
after review. No change here was pushed or applied to develop.

## Where to start

1. **Receipt state.** A failed read could leave the previous action
   available or show a deletion notice. A late response could replace
   the destination during navigation. Review [D026](D026.md) and
   [D044](D044.md) first. The cancellation behavior is a proposal.
   [D035](D035.md) concerns synthetic identity mismatches only.
2. **Recipient copy.** In both layouts a rejected clipboard write
   announced success. [D039](D039.md) shows the browser controls.
   [The review](D033-review.md) covers Markdown source and retry.
3. **Custom navigation.** Two guest headers showed links despite the
   installation setting. [D045](D045.md) isolates that setting from the
   receipt layout prop. The remaining route question is D048.

The build, type checks, frontend suite and final serial Ruby lane passed
on the combined copy. [Results and limits](#results-and-limits) include
the earlier failures, retries, skipped and pending cases. These checks
used synthetic data. No live customers or deployed settings were involved.

Keep the whole evidence directory when copying. The directory's ignore
exception includes the [manifest](series.txt) alongside the patches.
The [service retry notes](BLOCKED.md) are included. The original handoff
was local to the investigation. The outcomes are also recorded below.

## Review a group

Follow the [replay setup](README.md#replay) to copy `docs/develop` to
`tasks/develop` in a disposable test checkout of that commit.
The [verifier](checks/verify_series.py) uses temporary Git indexes
and objects. Its default mode checks every group separately, then checks
them together. It never checks out the candidates. Export mode reapplies
its single consolidated diff to another temporary index and compares the
two Git trees before printing it.

```sh
test -f .test-mode || exit 1
python3 tasks/develop/checks/verify_series.py
python3 tasks/develop/checks/verify_series.py --patch copy | git --no-pager apply --stat -
```

For a clean review copy only, apply the group you want to exercise.
Choose the name in the first column below. The case reports include
negative controls for reproducing the behavior **before** applying it.

```sh
set -o pipefail
test -f .test-mode || exit 1
python3 tasks/develop/checks/verify_series.py --patch copy | git --no-pager apply --check -
python3 tasks/develop/checks/verify_series.py --patch copy | git --no-pager apply -
```

| Group | Start here | Decision or limit |
|---|---|---|
| `receipt` | [D025](D025.md), [D032](D032.md), [D042](D042.md) | Covers first render, late responses and pending navigation. [D035](D035.md) checks an identity mismatch seen only with synthetic responses. |
| `copy` | [D033](D033.md), [D039](D039.md) | Both recipient layouts. Includes [D038](D038.md) for timer cleanup. Two English messages still need translation review. |
| `history` | [D036](D036.md) | Consumed sign-in banners on the first Back. |
| `navigation` | [D045](D045.md) | Honors the installation switch on two guest header paths. The route prop remains separate. |
| `masthead` | [D029 review](D029-review.md) | Correct the missing sign-in name and fallback label. Includes the displaced-image correction. |
| `footer` | [D034](D034.md) | Fixes labels. [D043](D043.md) records the separate attribution decision. |
| `origins` | [D037 review](D037-review.md), [D041](D041.md) | Optional host choice for old shares when domains are disabled. Test-only changes for the normal enabled case can be taken alone from [D028](D028.patch). |
| `preview` | [D024](D024.md) | Regression coverage only. The original behavior was already corrected. |
| `generation` | [D006](D006.md), [D022](D022.md) | Omitted wrapper only. Does not settle null or length coercion. |
| `linking` | [D003](D003.md) | Synthetic SSO form responses. Include the separate [mounted checks](checks/LinkSsoResponses.spec.ts) for replay. |
| `mfa` | [D007](D007.md), [D020](D020.md) | Input and message-state tests use mocked responses. |
| `dns` | [D004](D004.md), [D018](D018.md) | Includes the conditional [D012](D012.md) experiment and [D021](D021.md) test correction. No live provider data. |
| `upload` | [D013](D013.md) | English change only. See [D014](D014.md) and [the additional check](checks/DevelopBranding.spec.ts). |

## Combined check

This interaction check includes conditional proposals. Review each
group on its own merits. At the end of this pass four patch files were
outside the manifest. Later standalone checks such as [D051](D051.md)
have their own replay instructions.
[D002](D002.md) was superseded, [D005](D005.md) depends on it,
[the watchdog delay](checks/watchdog-delay.patch) is diagnostic, and
[D047](D047.md) is a later supplement. The [resolver timing check](D046.md)
also runs separately. The [earlier replay](REPLAY.md) covers the first
14 files in their original order.

Use a **fresh disposable copy** with no pre-existing edits. Repeat the
[replay setup](README.md#replay) there. Use the repository Ruby and
pnpm versions. Run `OTS_SETUP_SKIP_BROWSERS=1 bin/setup --test` when
the checkout needs test mode. Browser probes require separately installed
Playwright engines.

```sh
(
set -eo pipefail
test -f .test-mode
git --no-pager diff --quiet
git --no-pager diff --cached --quiet
python3 tasks/develop/checks/verify_series.py
python3 tasks/develop/checks/verify_series.py --patch combined | git --no-pager apply --index -
git --no-pager diff --cached --check
python3 tasks/develop/checks/verify_series.py --compare
)
```

The group export checks all passed on bare develop. Use the combined
export above when evaluating everything. Applying individual exports
sequentially can fail because two of the header groups edit the same
file and generating a diff adds context. The combined export applies the
original increments in order before creating one validated diff. The
comparison checks the working files at paths in the combined tree. It
ignores other files and the caller's staging area. Check the index with
`git --no-pager write-tree` in the disposable copy. The expected combined
tree is `bb060b1cbd737c1aaacd56412cf97e3e159a7e61` across 67 changed paths.
The 39 patch files and six standalone frontend checks matched the tested
copy byte for byte. The six checks and generated build outputs are
separate from the Git tree. The [D047 follow-up](D047.md) was tested
separately after the masthead group, outside this 39-file series.

## Validation commands

```sh
test -f .test-mode || exit 1
export PATH="$HOME/Library/pnpm/.tools/pnpm/11.10.0/bin:$PATH"
for file in DevelopBranding LinkSsoResponses RecipientSelection FeedbackRoutes HeaderOverrides
do
  cp "tasks/develop/checks/$file.spec.ts" src/tests/components/
done
cp tasks/develop/checks/FooterVisibility.spec.ts src/tests/shared/components/layout/
unset API_V3_SCHEMA_CAPTURE_DIR SENTRY_AUTH_TOKEN SENTRY_DSN VITE_SENTRY_DSN VITE_BASE_URL VITE_ADDITIONAL_SERVER_ALLOWED_HOSTS SPOTNOTE_ENABLED
pnpm run build
pnpm run type-check:tests
pnpm run type-check
pnpm exec vitest run --maxWorkers=2 --reporter=dot
```

```sh
test -f .test-mode || exit 1
tests/lanes/run unit \
  --only apps/api/v1/spec/controllers/index_spec.rb \
  --only apps/api/v1/spec/controllers/show_receipt_recent_spec.rb \
  --only apps/api/v1/spec/controllers/receipt_hsh_v1_compat_spec.rb \
  --only tasks/develop/checks/lifespan_types_spec.rb \
  --only tasks/develop/checks/lifespan_write_arguments_spec.rb
tests/lanes/run full-sqlite \
  --only apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb:208 \
  --only apps/api/v1/spec/controllers/receipt_hsh_v1_compat_spec.rb
tests/lanes/run simple \
  --only tasks/develop/checks/creation_spec.rb \
  --only tasks/develop/checks/creation_options_spec.rb \
  --only tasks/develop/checks/generation_lengths_spec.rb \
  --only tasks/develop/checks/receipt_responses_spec.rb \
  --only tasks/develop/checks/receipt_identity_spec.rb \
  --only apps/api/domains/spec/integration/simple/domain_sender_config_spec.rb:478 \
  --only spec/integration/simple/rhales_migration_spec.rb \
  --only spec/integration/all/routes_spec.rb:47
tests/lanes/run unit
```

Run a serial comparison independently when a lane fails or a service
times out. The earlier negative controls in the case reports intentionally
return nonzero. Run those individually before their corresponding fixes.

```sh
test -f .test-mode || exit 1
tests/lanes/run unit --workers 1
```

The separate browser drivers inject synthetic values. Their case pages
give the required baseline order, including intermediate states. To run
only the proposed behavior on a built combined copy, use these commands.
All 32 scenarios passed together in the final copy.

```sh
test -f .test-mode || exit 1
node tasks/develop/checks/receipt_frames.mjs D027 chromium webkit
node tasks/develop/checks/signin_history.mjs D015 chromium webkit
node tasks/develop/checks/recipient_copy.mjs D033 chromium webkit
node tasks/develop/checks/guarded_receipt.mjs D042 chromium webkit
```

| Check | Result |
|---|---|
| [D027](D027.md) | Previous receipt at mount in two browsers, absent in sampled frames. Six revised scenarios passed. |
| [D036](D036.md) | Back reproduced the consumed sign-in message. Six revised scenarios passed. |
| [D039](D039.md) | Both layouts announced a failed copy as successful. Eight revised scenarios passed. |
| [D044](D044.md) | Both forms could displace an accepted navigation. Twelve revised scenarios passed including in-place and cancellation controls. |

## Results and limits

The checks below overlap. Do not add them to the individual case counts.

- The first full Vitest run failed three CLI checks. A direct synthetic
  diagnostic returned `EPERM` opening the local tsx IPC socket. All three
  passed once the runner could use the socket. A full run before D042
  and D045 passed 12,897 tests. The final run passed **12,929 tests**
  across 561 passing files, with two expected failures, 75 skips and
  six to-do cases. One test file was skipped. The build and both type
  checks passed on the final copy.
- The mounted API, settings and rendering selection passed all 212
  examples (seed 361). The controller, serializer and lifetime selection
  passed all 118 (seed 9738). The V1 link and serializer selection had
  two Valkey skips (seed 24955). All 110 then passed on the same copy
  (seed 20907). See the [review](D037-review.md).
- The first full unit run had one failure in 18,054 RSpec examples, with
  22 pending, and one failed Tryouts case among 8,552. [D046](D046.md)
  records the intermittent resolver timeout. The first serial rerun
  passed the three RSpec groups with 13 pending (seeds 32590, 20990
  and 3934). Tryouts passed 8,551 cases and reported one different error,
  a connection timeout on the local test port. The focused retry below
  passed 79 cases without edits.

```sh
test -f .test-mode || exit 1
tests/lanes/run --only try/unit/session/sidecar_try.rb:580
```

The final **serial unit run passed**. Tryouts reported 8,552 passes in
368 files. The three RSpec groups reported 18,054 examples, zero failures
and 16 pending (seeds 26713, 38163 and 36118). Three of those 16 were
skipped after local Valkey availability checks. Those three passed in
the following focused run (seed 60502). The other 13 remain pending.
The retry does not change the full run's count. No service settings
or application timeouts were adjusted.

```sh
test -f .test-mode || exit 1
tests/lanes/run unit \
  --only apps/web/auth/spec/operations/ensure_default_workspace_federation_same_second_spec.rb:96:141 \
  --only apps/web/auth/spec/operations/ensure_default_workspace_federation_spec.rb:669
```

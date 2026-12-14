# D037 review · Align V1 burn links with receipt reads

The [candidate](D037-candidate.patch) applies after [D028](D028.patch) and
the [D037 characterization](checks/D037-domains-disabled.patch). The
application base was `c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15`.

## URL-R1 · Reproduced on synthetic shares

[ShowReceipt](../../apps/api/v1/logic/secrets/show_receipt.rb#L167) and
[ShowSecret](../../apps/api/v1/logic/secrets/show_secret.rb#L138) choose
the site host when `features.domains.enabled` is false. The
[burn logic](../../apps/api/v1/logic/secrets/burn_secret.rb#L108) makes
the same choice inside `success_data`. The [HTTP action](../../apps/api/v1/controllers/index.rb#L198)
does not call that method. It sends the receipt directly to
[receipt_hsh](../../apps/api/v1/controllers/class_methods.rb#L238), which
builds its own URL using the stored share domain when present.

On the unchanged code the characterization passed four of four. Changing
only the expected burn origin to the site made both tenant examples fail.
Both empty-domain controls still passed. These results covered both values
of `public_host_rewrite`.

## URL-R2 · Proposed behavior

Use the [current domain setting](../../apps/api/v1/logic/base.rb#L80) already
available to the burn action. Pass it to the serializer when computing the
two nested URL fields. This preserves the bare `share_domain` and the full
`/receipt/<identifier>` path. It changes neither the feature setting nor the
stored receipt. The test switches settings in memory and puts them back
after the example.

| Stored domain | Enabled burn | Disabled burn on develop | Disabled burn proposed | GET when enabled again |
| --- | --- | --- | --- | --- |
| Tenant | Tenant | Tenant | Site | Tenant |
| Empty | Site | Site | Site | Site |

Site is the synthetic configured origin `https://127.0.0.1:3000`.
The disabled GET before and after the burn, and the independent reveal,
used that site in every case. Both `metadata_url` and `receipt_url`
matched within each reply.

This is a consistency proposal. I found no accepted specification selecting
the origin for a share that predates disabling the feature. The
[changelog](../../CHANGELOG.rst#L179) describes the enabled case only.
The [earlier audit](../../docs/security/audits/request-host-authority-audit-2026-10-05.md#L79)
describes an earlier receipt-read result. The mounted controls test the
pinned implementation.

## URL-R3 · Other callers and limits

The [serializer examples](../../apps/api/v1/spec/controllers/receipt_hsh_v1_compat_spec.rb#L76)
expect a supplied nonempty domain by default and honor an explicit URL.
The [recent receipts action](../../apps/api/v1/controllers/index.rb#L151)
also uses this serializer without a URL override. [D041](D041.md) later
confirmed the stored host in disabled mode with synthetic new and burned
receipts. Its six controller examples do not exercise each HTTP alias.
Creation, access checks, routing and V2/V3 stay unchanged. No live
requests or real records were used.

## Replay

Use a fresh test copy of the pinned revision with these files in
`tasks/develop`. Run the negative control separately since it should fail.

```sh
export PATH="$HOME/.rbenv/versions/3.4.13/bin:$HOME/Library/pnpm/.tools/pnpm/11.10.0/bin:$PATH"
test -f .test-mode || exit 1
git --no-pager apply --index tasks/develop/D028.patch
git --no-pager apply --index tasks/develop/checks/D037-domains-disabled.patch
tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb:272
git --no-pager apply --include=apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb tasks/develop/D037-candidate.patch
tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb:272
```

```sh
git --no-pager apply --exclude=apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb tasks/develop/D037-candidate.patch
tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb:208 \
  --only apps/api/v1/spec/controllers/receipt_hsh_v1_compat_spec.rb
```

| Ruby 3.4.13, full SQLite lane | Seed | Passed | Failed | Pending |
| --- | ---: | ---: | ---: | ---: |
| Original characterization | 52831 | 4 | 0 | 0 |
| New expectation only | 11727 | 2 | 2 | 0 |
| Candidate before formatting | 30002 | 110 | 0 | 0 |
| Final candidate, S10 rewrite-on skipped after local Valkey timeout | 61799 | 109 | 0 | 1 |
| Final retry, Valkey checks skipped | 31343 | 95 | 0 | 15 |
| Last retry, Valkey checks skipped | 26503 | 92 | 0 | 18 |
| Combined series, two Valkey skips | 24955 | 108 | 0 | 2 |
| Combined series, complete retry | 20907 | 110 | 0 | 0 |

Seed 61799 ran all four D037 cases and the enabled controls. Seed 31343
ran the rewrite-on S10 case that 61799 skipped. All 110 examples passed
across the final runs. Local Valkey availability checks prevented a single
complete run after formatting in the author's copy. A separate
[combined replay](PASS2.md) exercised all 110 together, with no
pending examples. The cause of the earlier skips remains unknown.
See [the blocker](BLOCKED.md).

## Controller coverage

**URL-R4.** The success double in the separate V1 controller spec lacked
`domains_enabled`. With the candidate applied the previously unselected
example failed at line 379 (seed 16119). The [test increment](D037-controller.patch)
supplies false and checks that the serializer receives it. All 22 examples
in that file passed (seed 28032). The combined unit selection including
[D041](D041.md) then passed 118 examples (seed 9738).

```sh
tests/lanes/run unit --only apps/api/v1/spec/controllers/index_spec.rb:379
git --no-pager apply tasks/develop/D037-controller.patch
tests/lanes/run unit --only apps/api/v1/spec/controllers/index_spec.rb
```

**URL-R5.** The existing URL override is available for individual receipt
reads. The burn action computes a URL only inside its larger success
payload. Passing the setting separately preserves the serializer's empty
host handling without constructing that payload. [D041](D041.md) follows
the additional recent-list caller identified during review.

The full-sqlite command selects 36 link examples and 74 serializer examples.
The separate 118-example unit run also includes the lifetime checks.
Apply the recent-list probe and increment in [D041](D041.md) before running
the selection below.

```sh
test -f .test-mode || exit 1
tests/lanes/run unit \
  --only apps/api/v1/spec/controllers/index_spec.rb \
  --only apps/api/v1/spec/controllers/show_receipt_recent_spec.rb \
  --only apps/api/v1/spec/controllers/receipt_hsh_v1_compat_spec.rb \
  --only tasks/develop/checks/lifespan_types_spec.rb \
  --only tasks/develop/checks/lifespan_write_arguments_spec.rb
```

RuboCop returned 1 with 206 offenses across the three files, none on
the changed lines. Git whitespace, forward-application against the
characterization index and reverse-application checks passed. Tests ran
in the author's D029 test copy, with unrelated frontend changes present.
The saved diff includes only the V1 controller, serializer and matrix spec.

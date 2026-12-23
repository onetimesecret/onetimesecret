---
id: "015"
status: accepted
title: "ADR-015: Per-Domain Validation Strategy Override"
---

## Status

Accepted

## Date

2026-06-30

## Context

`features.domains.validation_strategy` (`etc/defaults/config.defaults.yaml:504-509`)
is the only place a validation strategy is selected, and it is install-level:
one value for the entire deployment. The motivation for moving off
Approximated as the sole strategy is cost (hundreds/month and growing since
custom domains shipped on free plans) and TLS-termination control (we now
run Approximated's proxies ourselves, in-jurisdiction, for compliance) — not
a feature gap in Approximated itself, which still works well and is the
right choice for some environments. The team wants to cut over
incrementally per regional environment rather than a single global
switchover, and self-hosted installs need a path that doesn't require a
paid third-party account at all.

Research note (see `docs/specs/domain-validation/domain-validation-policy.md`, Issue 2): the
verified evidence pool — Cloudflare for SaaS, Fly.io, CA/Browser Forum —
contains no precedent for per-tenant-domain strategy selection; all
describe single-backend systems from the customer's perspective. This
decision is recorded as an internal cost/migration-economics call, not an
externally-validated best practice. No citation is asserted for "why
per-domain"; the "how" below follows the existing strategy interface, which
needs no reshaping.

## Decision

Add a `validation_strategy` field to `CustomDomain`, nullable. Resolution
order in `Strategy.for_config`: `custom_domain.validation_strategy` if set,
else the install-level `features.domains.validation_strategy` default. The
field is **not** user-facing — no UI control is required for this decision;
it is set by an operator (CLI, admin tooling, or a migration script) per
domain or per regional batch.

This requires `Strategy.for_config` (and its current call sites) to accept
an optional `CustomDomain` instance, not just the global config object,
falling back to current global-only behavior when no domain is passed or
the domain has no override — existing behavior is unchanged for installs
that never set the per-domain field.

`lib/onetime/cli/domains/doctor_command.rb` already audits per-domain
state; extend its output to show effective strategy (override or
install-default) per domain so operators can verify a migration batch
landed correctly without grepping Redis.

## Trade-offs

- **We lose**: the simplicity of a single global toggle — strategy now has
  two possible sources, and debugging "why is this domain using strategy X"
  requires checking both.
- **We gain**: incremental, reversible regional cutover off Approximated
  with no big-bang switch; self-hosted installs get a path to a
  paid-third-party-free strategy without forcing existing Approximated
  customers to move.
- **Risk**: per-domain divergence complicates support/debugging. Mitigated
  by extending the existing doctor command rather than building new
  tooling.

## Implementation notes

Added 2026-11-30, when the decision was implemented. Where these differ from
the text above, these describe the code.

- **Values.** Only `approximated` and `caddy_on_demand` (alias `caddy`) count
  as a domain's own strategy (`Features::OVERRIDABLE_STRATEGIES`). A stored
  `passthrough`, alias of it, or unknown value is ignored and the install
  strategy applies. `passthrough` checks nothing, so per-domain it would
  switch ownership proof off for one name.
- **Installs that honor it.** Only an install whose own strategy is
  `approximated` or `caddy_on_demand`. On a `passthrough` install, or one
  whose strategy cannot be built, every stored value is ignored: the
  customer pages there have no verification screen, and an install that
  cannot build its strategy must fail closed for every domain alike.
- **Copies held by other code.** A full save of a record writes the value
  its copy holds. Verification and the scheduled refresh, which hold records
  for minutes, re-read the field before they pick the strategy
  (`CustomDomain#reload_validation_strategy!`), and what they store does not
  include it.
- **Resolver.** `Strategy.for(custom_domain)` and
  `Strategy.for_config(custom_domain)`. `Features.override_strategy_name` and
  `Features.effective_strategy_name_for` answer by name.
  `CustomDomain#serving_authorized?` and `#ownership_proven?` follow the
  domain's effective strategy.
- **Writer.** `Operations::Domains::SetValidationStrategy` is the only writer,
  behind `bin/ots domains strategy DOMAIN... [--set NAME | --clear] [--file F]
  [--apply]`. It is a dry run without `--apply` and records a
  `domain.validation_strategy.set` audit event. It writes the strategy field
  and nothing else: `ownership_verified`, the TXT fields, `resolving` and the
  stored `vhost` are kept. It refuses to set a strategy on a `passthrough`
  install, and refuses a move onto `caddy_on_demand` for a verified domain
  with no TXT pass on record unless `--allow-unconfirmed` is given.
- **Doctor.** `bin/ots domains doctor` reports a count per effective strategy
  and each domain that has its own, and flags a stored value that is ignored.
- **API.** `details.cluster` for one domain names the strategy in effect for
  it. The domain record adds `validation_strategy` and
  `validation_strategy_overridden`. The DNS widget token endpoint takes the
  domain's name and answers for its strategy.
- **Cleanup.** The `remove_orphaned_approximated_vhosts` chore decides per
  domain: it never touches a domain whose effective strategy is
  `approximated`. Removing a domain that was moved off `approximated` also
  deletes the vhost it left there.
- **ACME permission endpoint.** Unchanged, and not tied to a strategy: it
  answers yes for any domain that is authorized to be served and ready. The
  install's own Caddy already issues certificates for domains pointed
  straight at it while the install strategy is `approximated`, so limiting
  the answer to `caddy_on_demand` domains would stop those renewals.

---
id: "054"
status: accepted
title: "ADR-054: Configured hosts are matched by name"
---

## Status

Accepted. Narrows what `DomainStrategy` classifies `:invalid`. No earlier
record is superseded in full. The parts of earlier records and code that
conflict are listed under [What this supersedes](#what-this-supersedes).

## Date

2026-12-16

## Context

`DomainStrategy` classified every host, configured or not, through the
Public Suffix List (PSL). A configured host the PSL does not list, such as
`localhost`, `onetime.test` or an IP literal, could not be parsed. An
unparseable primary host disabled the domains feature in the class state,
while the runtime flag stayed on, so every request classified `:invalid`.
`Rack::DetectHost` also never detects `localhost` or an IP literal, so such a
host reached classification as no host at all.

`:invalid` is not an operator host
([ADR-024](adr-024-custom-domain-auth-override-resolution.md#operator-defaults-require-positive-classification)),
so sign-in and sign-up took the tenant default-off branch on the operator's
own host. QA Garden gate 4 found this as case-domains-on-localhost in
v0.27.0-rc1: simple mode, `DOMAINS_ENABLED=true`, `HOST=localhost`, and both
gates closed with sign-up open.

The PSL answers one question: where a foreign name's registrable domain
begins. It does not say whether a name is the deployment's own host. The
deployment already knows its own hosts, because the operator configured them.

## Decision

Recognise a configured host by exact name and, for an anchor, by name
suffix, whatever form the name takes. Use the PSL only for hosts the
deployment does not own.

1. **Anchors** (`site.host`, `features.domains.default`) may be a PSL name, a
   special-use name, or an IP literal. Special-use names are `localhost` and
   `*.localhost` (RFC 6761), `*.test` and `*.example` (RFC 2606), `*.local`
   (RFC 6762), `*.home.arpa` (RFC 8375) and `*.internal` (reserved by ICANN
   for private use). No public registry delegates them, so no one else can
   hold them. A special-use name or IP literal that the PSL cannot parse
   becomes a `ConfiguredHost`, matched by name.
2. **Matching.** A request host equal to any configured host classifies
   `:canonical`. A request host under a special-use anchor name, such as
   `acme.localhost` under `localhost`, classifies `:subdomain`. An IP literal
   has no subdomains. PSL names keep their existing arms, including the
   `www.` tolerance and the peer and parent sweeps.
3. **Unknown hosts stay `:invalid`.** A special-use name or IP literal that
   nobody configured has no match and classifies `:invalid`, as before.
4. **Link domains stay public.** A `features.domains.link_domains` member is
   a host for links sent to other people, so it must be a PSL name, and
   `Onetime::Config.validate_link_domains!` keeps judging it that way. A
   special-use pool member is skipped and logged, as before.
5. **Bad configuration stops the boot.** A malformed name or an unknown TLD,
   such as `go.acme.cmo`, is neither a PSL name nor special-use. With the
   domains feature on, `Onetime::Config.validate_domain_anchors!` rejects it
   as either anchor and names the setting, judged by the same
   `Parser.parse_configured`. Before this check a bad primary left the
   feature on at runtime with no canonical set, so every request classified
   `:invalid` and the sign-in and sign-up gates closed; a bad secondary
   anchor was dropped, with the same result on that host. With the feature
   off the anchors are not parsed and not checked.
6. **Detection is unchanged.** `Rack::DetectHost` keeps rejecting
   `localhost` and IP literals for every consumer that reads the detected
   host. When it detects no host, `DomainStrategy` reads the `Host` header
   and uses it only when it is a single value that names a configured host
   exactly; a doubled `Host` (#4517) is not read. That request
   classifies `:canonical`, and the detected host stays empty for the admin
   host gate, origin checks and the other consumers.
7. **No custom-domain read** for a `ConfiguredHost` match. `CustomDomain.valid?`
   requires a PSL name, so no record can carry one of these names.

## What this supersedes

- The behaviour that a PSL-unparseable primary host disables the domains
  feature. A special-use name or IP literal is now matched by name, and a
  malformed or unknown name stops the boot.
- The behaviour that an IP-literal `site.host` is skipped from the parsed
  canonical set. It is now a `ConfiguredHost`.
- In [ADR-050](adr-050-request-host-authority.md#organization-scope-on-a-host-that-detection-rejects),
  the classification of a request whose `Host` detection rejects, when that
  `Host` names a configured host. It now classifies `:canonical`. The
  organization scope rule in that section stands: the scope is empty, as for
  any canonical host. A rejected `Host` that names no configured host is
  unchanged.

ADR-024's rule that only `:canonical` and `:subdomain` inherit the operator
defaults stands. This record gives the operator's own host the positive
classification that rule asks for.

## Trade-offs

- **We gain**: a local or private deployment on `localhost`, an IP, or a
  `.test` or `.internal` name classifies its own host correctly with domains
  enabled, so sign-in, sign-up and the operator defaults behave as they do
  on a public host.
- **We lose**: the PSL as a single parse path for every configured host.
  Configured hosts now come in two kinds, PSL domains and name-matched
  hosts, and the classifier must keep both in mind.
- **Risk**: the special-use list is fixed in code. A private suffix outside
  it, such as `.corp` or `.lan`, is an unknown TLD and stops the boot when
  the domains feature is on. Adding one is a code change.
- **Risk**: a production install configured with `localhost` or an IP now
  serves domains-enabled behaviour on that host instead of failing closed.
  That host is the operator's own configuration, so this is the intended
  answer.

## Related

- [ADR-024: Custom-Domain Auth Override Resolution](adr-024-custom-domain-auth-override-resolution.md)
- [ADR-050: Request-Host Authority at the Rack Boundary](adr-050-request-host-authority.md)
- `lib/onetime/middleware/domain_strategy.rb`: `Parser.parse_configured`,
  `ConfiguredHost`, `Chooserator.configured_host_strategy`,
  `DomainStrategy#configured_host_header`
- `try/integration/middleware/domain_strategy/configured_hosts_try.rb`

## Implementation Notes

### A forwarded host that detection refused (2026-12-22)

Decision 6 has `DomainStrategy` read `Host` when `Rack::DetectHost` detects
no host. One request with no detected host is left out. When
`Rack::DetectHost` refuses a trusted `X-Forwarded-Host` because it has
userinfo in it, it does not continue with `Host`
([ADR-050](adr-050-request-host-authority.md#organization-scope-on-a-host-that-detection-rejects)).
`DomainStrategy` does not read `Host` for that request either, and the
request classifies `:invalid`.

`Rack::DetectHost` publishes the refusal in the request env, under
`Rack::DetectHost.forwarded_host_refused_field_name`, so the two cases of no
detected host can be told apart. The host it detects is the same as before.

# Per-Domain SSO Configuration

This document describes the per-domain SSO configuration system and the conditions required for the SSO configuration tab to appear in organization settings.

## Overview

SSO configuration is bound to individual custom domains, not organizations. This enables multi-IdP configurations where different domains owned by the same organization can use different identity providers.

## Prerequisites

The SSO tab is controlled by the `manage_sso` entitlement and organization SSO
feature flag. Enable organizations and per-domain SSO, then restart the auth
application so its provider routes are registered:

```bash
export ENABLE_ORGS=true
export ORGS_SSO_ENABLED=true
```

The organization must also have the `manage_sso` entitlement. The following
configuration keeps that entitlement current.

## Configuration Layers

### 1. billing.yaml

The `manage_sso` entitlement must be defined in two places:

**Root-level entitlements section** (defines valid entitlement keys):

```yaml
entitlements:
  manage_sso:
    category: advanced
    description: Single sign-on configuration and management
```

**Plan entitlements array** (assigns entitlement to plan):

```yaml
plans:
  identity_plus_v1:
    entitlements:
      - create_secrets
      - view_receipt
      - api_access
      - custom_domains
      - manage_sso      # Must match root-level key exactly
      - custom_branding
```

### 2. Publish and Materialize the Catalog

After updating `billing.yaml`, use the combined catalog sync. It pushes the
catalog to Stripe, refreshes the Redis plan cache, and materializes the updated
entitlements on organizations:

```bash
# Preview the complete sync
bin/ots billing catalog sync --dry-run

# Push, pull, and materialize
bin/ots billing catalog sync
```

The Stripe Product metadata should contain:

```
entitlements: "create_secrets,view_receipt,api_access,custom_domains,manage_sso,custom_branding"
```

For an existing organization, verify the effective entitlement with the
supported diagnostic rather than inspecting a cache key directly:

```bash
bin/ots billing diagnose --org <organization-extid> --entitlement manage_sso
```

### 3. Organization Assignment

The organization must be subscribed to a plan that includes `manage_sso`.
Catalog sync materializes the plan's effective entitlements on the organization:

```ruby
# Backend: lib/onetime/models/features/with_entitlements.rb
org.entitlements  # Returns effective entitlements
org.can?('manage_sso')  # Returns true/false
```

## Data Flow

### Entitlement Resolution (Tab Visibility)

```
billing.yaml
    │
    ▼ bin/ots billing catalog sync
Stripe Product Metadata → Redis Plan Cache
    │
    ▼ materialize entitlements
Organization Entitlements
    │
    ▼ org.entitlements
Organization API Response
    │
    ▼ can(ENTITLEMENTS.MANAGE_SSO)
SSO Tab Visibility
```

### Login Flow (Runtime)

**Prerequisite:** The organization must have a verified custom domain with SSO
configured. Verification may come from the domain ownership check or an
operator override. Unverified domains do not advertise tenant SSO or inject
tenant provider credentials (see
[Unverified domains](#unverified-domains) below).

```
User visits https://{custom-domain}/signin
    │
    ▼
POST /auth/sso/{provider}
    │
    ▼
Public host headers → DetectHost → display domain → CustomDomain::SsoConfig
    │
    ▼
Inject domain credentials into OmniAuth strategy
    │
    ▼
Redirect to domain's IdP
    │
    ▼
IdP callback → tenant validation → session created
```

Resolution chain (`apps/web/auth/config/hooks/omniauth_tenant.rb`):

| Step | Lookup | Result |
|------|--------|--------|
| 1 | Public host headers, resolved by `DetectHost` | `env['onetime.display_domain'] = secrets.acme.com` |
| 2 | `CustomDomain.load_by_display_domain(display_domain)` | CustomDomain record |
| 3 | `custom_domain.identifier` | Domain identifier |
| 4 | `CustomDomain::SsoConfig.find_by_domain_id(domain_id)` | SSO credentials |
| 5 | Shared availability checks | Verified ownership and an enabled, permitted SSO configuration; an unverified domain is refused here (below) |
| 6 | `domain_config.to_omniauth_options` | OmniAuth strategy injection |

A record that cannot produce usable options — today only a `saml` record with
an unreadable or unusable trio, including an expired certificate — is refused
at step 6: the hook logs `omniauth_tenant_config_unusable` at error level,
clears the pending tenant context and redirects to
`/signin?auth_error=sso_config_unusable`. It never falls back to platform SSO
for that request, because the tenant context stored a moment earlier would
still stamp the callback as validated for the domain.

#### Unverified domains

Under a validation strategy that checks ownership (`approximated`,
`caddy_on_demand`), a custom domain whose ownership is not verified is not
served at all: every request to its host, including the sign-in page, the SSO
routes and the SAML ACS URL, answers 404 before any sign-in code runs
(`CustomDomain#served_as_tenant?`). The tenant sees the domain's state on the
SSO settings form, described below.

The refusal described next applies where such a host is served: under
`passthrough`, where registration is the basis for serving but SSO still
needs a verify call to mark the domain verified, and under any strategy while
the operator sets `features.domains.serve_unverified`. Under `passthrough`, where
the verified-email-domain rule is on, a verified domain still creates no
accounts until a Colonel overrides its verification (see
[Verified email domains](#verified-email-domains)).

When a domain's SSO configuration is enabled and permitted but the domain's
ownership is not verified yet, the hook refuses SSO at step 5: it logs
`omniauth_tenant_domain_unverified` at warn level, clears any pending tenant
context and redirects to `/signin?auth_error=sso_domain_unverified`. This
applies to every SSO route on the domain and every phase (request, callback
and the SAML `/metadata` sub-path), and it never falls back to platform SSO.
A sign-in started while the domain was verified cannot complete while
verification stays lapsed: a callback that reaches the hook is refused, and
the pending tenant context is dropped. A SAML response POSTed to the ACS URL
after the lapse is answered 404 before the hook runs, because the SAML
callback route needs a verified domain. That POST carries no cookies, so it
cannot drop the pending context the way the hook's refusal does. If the
domain verifies again while the IdP's response is still valid, resubmitting
that response from the same browser can still complete the sign-in as the
tenant flow, with every tenant check applied. Closing that gap is tracked
in #4610. The sign-in page offers no SSO button on such a domain, platform
providers included. A domain with no sign-in settings of its own,
where SSO is the only method, offers no sign-in or signup route at all until
it verifies, so its SSO routes answer 404 before this refusal is reached.

The refusal keys on the domain record, not on how the host is classified. If
the operator moves `site.host` onto a host that still has an unverified
custom-domain record with enabled, permitted SSO, platform SSO on that host is
refused the same way. Delete the stale record or verify it.

The SSO settings form still shows the callback URL (and, for `saml`, the SP
EntityID and ACS URL) for an unverified domain, with a notice that SSO on the
domain is off until it is verified and that verification does not change the
values. They can be registered at the IdP before verification completes;
the refusal means the IdP never receives any other value in the meantime.
Whether a value is final does not depend on verification. The SAML values
the API returns for a saved configuration reflect route overrides. The OIDC
and Entra callback URL, and the SAML values shown before the first save, are
previewed in the browser from the domain host with `https` and the default
route, so they can differ from the real URL when an operator overrides the
route name or runs without SSL (#3932). This holds on a verified domain too.

A domain whose sign-in settings withhold SSO is not waiting on verification,
since verifying it would not turn tenant SSO on. It is treated like any other
domain without active tenant SSO, including platform fallback when that is
allowed.

For `saml`, step 6 is followed by per-request injection of the tenant SP
identifiers derived from the request's public host (`strategy.full_host`):
the ACS URL and the SP EntityID (see
[SAML 2.0 for a custom domain](#saml-20-for-a-custom-domain)). Platform SAML,
by contrast, keeps both identifiers pinned and is never offered as a custom-domain
fallback, even on verified domains. The tenant context is
stored in the session only on the request phase; the strategy's `/metadata`
sub-path resolves the tenant's options but does not start a sign-in.

### Tenant callback validation

During the request phase, `omniauth_setup` stores the initiating custom-domain ID
and public host in the session. At the start of the callback, the tenant hook:

1. consumes the pending tenant context;
2. resolves the custom domain from the callback's public host;
3. requires its identifier to equal the initiating domain ID;
4. reads the SSO configuration again and requires that it is still available and
   has the credentials that the request to the provider used;
5. enforces the tenant SSO email-domain policy; and
6. stores the validated domain ID in
   `session[:validated_omniauth_domain_id]` for downstream hooks.

A mismatch returns `403 tenant_mismatch`. Missing or unreadable tenant
configuration and malformed or disallowed asserted email addresses also fail
closed. An empty SSO email-domain allowlist is the configured allow-all case,
which admits any address the IdP authenticates; where the
[verified-email-domain rule](#verified-email-domains) is on, a new account
is still created only inside a proven domain. With an allowlist
configured, an Entra ID token that carries `xms_edov: false` (Microsoft has
not verified that the tenant owns the email's domain) is refused as
`domain_not_allowed` even when the domain is listed (#4735).

Step 4 is there because a provider can take its time to answer. When SSO was
deleted, disabled or withheld for the domain in the meantime, the sign-in ends
with `sso_not_configured`. When only the verification of the domain lapsed, it
ends with `sso_domain_unverified`, or with a 404 on a domain that has no other
sign-in method. When the credentials were saved again, or the configuration was
deleted and created again, it ends with `sso_failed`, and a new sign-in works.
For OIDC and Entra ID the SSO settings form saves the client ID with every
change, so any save there has this effect on a sign-in that is under way. The log
event is `omniauth_tenant_config_not_current`, except for a lapsed verification,
which has the events it has at the start of a sign-in. The organization join
makes the same check again before it adds a member.

This validation proves that the SSO transaction was initiated and completed for
the same custom domain. It does **not** prove that an existing authenticated
account session was established for, or is authorized to act on, that tenant
surface.

### Verified email domains

Tenant SSO can be limited to creating accounts only for addresses whose
domain the organization has proven it owns (#4734, RISK-2026-10-10-01). The
rule is opt-in. It is off unless one of two settings turns it on:

| Setting | Set by | Applies to |
|---|---|---|
| **Require proven email domains** (`require_verified_email_domain` on the SSO record) | The organization, on the domain's SSO settings form or through `PUT` / `PATCH /api/domains/:extid/sso` | That custom domain |
| `SSO_REQUIRE_VERIFIED_EMAIL_DOMAIN=true` (`full.sso.require_verified_email_domain`) | The operator, in the install's environment | Every custom domain. A domain's own setting cannot turn it off |

The SSO record reports which one is in effect as
`verified_email_domain_requirement`: `install`, `domain` or `null`. On the
settings form the toggle reads on and is locked while the install setting
applies. `bin/ots sso audit-email-domains DOMAIN` prints the same answer on
its `Rule:` line.

The default is off because proving an email domain is a separate step from
setting up SSO: the organization adds its email domain (often the apex, such
as `acme.example`) under Domains and completes a TXT check, or on a
`passthrough` install asks the operator for a Colonel override. The Domains
pages present that step as part of hosting secret links, so an organization
that only wants its people to sign in has no obvious reason to take it.

#### With the rule off

Sign-in through the tenant IdP creates an account for any address the IdP
asserts, provided the address passes the domain's allowlist and the
install's signup-domain policy (`ALLOWED_SIGNUP_DOMAIN`). The allowlist is
the only per-domain limit, and it cannot vouch for the address: the tenant
sets it, the tenant's IdP asserts the `email` claim it is compared with, and
no supported tenant provider vouches that the claim's domain belongs to the
tenant. Microsoft's claims guidance says never to use `email` for
authorization.

A tenant IdP can therefore create a verified account for any address that
has no OTS account yet, and the address owner's later password reset or
magic link on the canonical host shares that account with the tenant
identity. This is the exposure RISK-2026-10-10-01 records; the off default is
an [accepted-risk exception](../security/records/accepted-risk-exceptions.md)
with a review date. An address that already
has an account is not affected: tenant sign-in never links to an existing
account by email.

Each account created for an address outside the proven set logs
`omniauth_tenant_email_domain_unverified` at info level with
`outcome: allowed`, the custom domain and organization, the obscured address
and the asserted domain, so an operator can list them. Returning sign-ins
are not logged. When the domain's SSO record cannot be read to decide and
the install setting is off, creation is refused (`reason: no_sso_config`).

#### With the rule on

Tenant SSO creates an account only for an address whose domain the
organization has proven it owns.

The proven set is the organization's custom domains whose ownership rests on
evidence (`CustomDomain#ownership_proven?`). A domain counts when either is true
on the ownership axis
([ADR-016](../adr/adr-016-domain-validation-state-model.md)):

- a Colonel has overridden its verification to true (`verified_by_override`),
  under any validation strategy; or
- its ownership is verified (`ownership_verified`), the install's validation
  strategy checks the TXT record (`approximated`, `caddy_on_demand`), and a
  TXT check has passed since it was verified (`verified_confirmed_at`, the
  epoch of the last passing check, written only for a pass from such a
  strategy).

The verified flag alone is not evidence. A domain verified under
`passthrough`, or before v0.26.14 (when no pass was recorded), and not
checked since has the flag and no recorded pass. ADR-016 treats such a
domain as never confirmed after a move to `caddy_on_demand`, and
[ADR-049](../adr/adr-049-operator-managed-domain-authorization.md) says a
switch to either TXT strategy stops operator-policy authorization from
qualifying at once, before any refresh, and that the persisted flag may not
satisfy the check by itself. Such a domain counts only after
`bin/ots domains verify --all` or the scheduled refresh (`DomainRefreshJob`)
records a pass. Until then new
people at that domain are refused with `domain_not_allowed`; people whose
identity is already bound to an account keep signing in.
`bin/ots sso audit-email-domains DOMAIN` lists the organization's verified
domains that have no recorded pass under `No TXT pass:`.

The TXT challenge is placed under the name as entered, so a verified
`secrets.acme.example` proves that name and the names below it. It does not
prove `acme.example`. An organization whose people have `@acme.example`
addresses adds `acme.example` as a custom domain and completes its TXT check.
The serving axis plays no part: the name never has to point at this service,
and the domain can stay unused for links.

#### Passthrough installs

Under the `passthrough` validation strategy (the default) the verify call sets
`ownership_verified` for any name the organization registers, with no DNS
lookup. [ADR-049](../adr/adr-049-operator-managed-domain-authorization.md)
calls that operator policy "an authorization basis, not evidence that the
customer owns the hostname". Counting it would let any organization register
`victim.example`, press verify, and have its tenant IdP create accounts for
`@victim.example` addresses. So under passthrough a domain counts only after a
Colonel overrides its verification. Serving does not change: passthrough
still serves every registered domain (`CustomDomain#serving_authorized?`), and
tenant SSO on the domain still needs only the verified flag to be offered.

What a passthrough operator does for each organization that uses tenant SSO
with the rule on:

1. Confirm, outside this service, that the organization owns each name its
   people's addresses use: the tenant's custom domain itself and any other
   custom domain added only to prove an email namespace.
2. Override that domain's verification to true as a Colonel: on the
   domain's page in the admin area, choose Override Status and tick "Accept
   ownership by override" (shown while the domain is verified but not by
   override), or call `POST /api/colonel/domains/:extid/override` with
   `verified: true`. A later passthrough verify call leaves the override in
   place. A passing TXT check (after a move to a strategy that checks TXT)
   clears it, records the pass and keeps the domain verified; overriding
   back to false withdraws it.
3. Run `bin/ots sso audit-email-domains DOMAIN` for the tenant domain. Its
   header line `Proven by:` reads `Colonel override only` on passthrough, and
   rows reported `outside` are identities whose address no overridden domain
   covers.

Until step 2, with the rule on, a new person signing in through the tenant
IdP is refused with `domain_not_allowed` (no account is created), even at the
tenant's own custom domain. People whose identity is already bound to an account keep signing in;
each such sign-in logs `omniauth_tenant_email_domain_unverified` with
`outcome: signed_in`.

The gate runs in `before_omniauth_create_account`, so it applies exactly when
an account is about to be created. An identity already bound to an account
keeps signing in; while the rule is on, `hooks/login.rb` logs
`omniauth_tenant_email_domain_unverified` with `outcome: signed_in` for one
whose account address lies outside the proven set, so an operator can list
the accounts to review. Authenticated linking is not gated: it binds an
identity to the session's own account, which the asserted address plays no
part in choosing.

Identities bound while the rule was off can be listed with
`bin/ots sso audit-email-domains DOMAIN`, which reads every identity row
under the domain's own provider route and issuer and reports each whose
account address lies outside the proven set, including accounts that have
not signed in since. With `--unlink --confirm` it deletes those identity rows
and nothing else: the account, its credentials and its Customer record stay,
the address owner can still claim the account through a canonical-host
password reset, and the tenant identity can no longer sign in to it. A row is
unlinked only when the account's `signup_domain_id` names this domain and the
account is not from a password sign-up (which records the domain too),
because OIDC and Entra identity keys are shared by every configuration naming
the same IdP; other rows are reported for manual review. See the
[audit runbook](../runbooks/sso-tenant-email-domain-audit.md).

A refused creation redirects to `/signin?auth_error=domain_not_allowed`, the
same code as an allowlist refusal (configuration denials do not disclose the
configured domains), and logs `omniauth_tenant_email_domain_unverified` at
warn level with `outcome: refused`, the custom domain and organization, the
obscured address, the asserted domain, `required_by` (`install` or `domain`)
and a `reason`: `email_domain_unverified`, or `no_custom_domain` /
`no_organization` when the tenant record could not be loaded mid-flow.

With the rule on, the allowlist selects among proven domains. For a listed domain
the organization has not proven, sign-in creates no new accounts, though
people already bound to an account keep signing in; an empty list admits
every proven domain. Entra app assignment still decides who may
authenticate at the IdP; it is not evidence about the domain of the `email`
claim. Entra tenants
also confirm the two
[app registration settings](#entra-app-registration-settings) that keep an
unverified address out of the claim.

### Entra app registration settings

Two settings on the tenant's Entra app registration keep an address nobody
vouches for out of the `email` claim before it reaches the allowlist and the
verified-domain gate (RISK-2026-10-10-01, remediation R2). Neither is visible
in the discovery document and neither Test Connection nor the saved-
configuration check (the form's primary button: **Save and check**, **Check
and turn on** or **Check saved configuration**) holds a Graph permission on
the app registration, so a passing Entra discovery check, in either one,
lists them under "Confirm in the Entra app registration" instead of claiming
to have checked them. The tenant's Entra administrator confirms both.

**`removeUnverifiedEmailClaim`.** Microsoft Graph's
[authenticationBehaviors](https://learn.microsoft.com/en-us/graph/api/resources/authenticationbehaviors)
resource describes it as: "If `true`, removes the `email` claim from tokens
sent to an application when the email address's domain can't be verified."
Microsoft's [guide to the setting](https://learn.microsoft.com/en-us/graph/applications-authenticationbehaviors#prevent-the-issuance-of-email-claims-with-unverified-domain-owners)
says: "Today, the default behavior is to remove email addresses with
unverified domain owners in claims, except for single-tenant apps and for
multitenant apps with previous sign-in activity with unverified emails." A
single-tenant registration, the usual shape for a per-domain tenant, is
therefore not covered by the default and must opt in:

```http
PATCH https://graph.microsoft.com/v1.0/applications/{object-id}/authenticationBehaviors
Content-Type: application/json

{
    "removeUnverifiedEmailClaim": true
}
```

Read it back with `GET /v1.0/applications/{object-id}/authenticationBehaviors`.
With the setting on, a token for an address in a domain Microsoft has not
verified for the tenant carries no `email` claim, and the sign-in ends at
`/signin?auth_error=missing_email` (the
[Entra claim smoke test](../runbooks/sso-entra-claim-smoke-test.md) covers
that path). Without it, such a token reaches the allowlist with an address
only the tenant's directory vouches for; the verified-domain gate still
refuses account creation outside the proven set, but existing identities
sign in and the IdP-side signal is lost.

**`xms_edov` optional claim.** Microsoft's
[optional claims reference](https://learn.microsoft.com/en-us/entra/identity-platform/optional-claims-reference#v10-and-v20-optional-claims-set)
describes it as a "Boolean value indicating whether the user's email domain
owner has been verified", with the notes: "An email is considered to be
domain verified if it belongs to the tenant where the user account resides
and the tenant admin has done verification of the domain. Also, the email
must be from a Microsoft account (MSA), a Google account, or used for
authentication using the one-time passcode (OTP) flow. Facebook and SAML/WS-Fed
accounts **do not** have verified domains. For this claim to be returned in
the token, the presence of the `email` claim is required." Add it to the ID
token under Token configuration (or `optionalClaims.idToken` in the
manifest) so the claim is present. Reading an explicit `xms_edov: false` as
a verification hold is tracked separately (RISK-2026-10-10-02, #4735); until
that lands the claim is requested but not consulted.

Both settings concern the `email` claim's provenance at Microsoft. Neither
replaces the verified-domain gate above, which is what proves the address's
domain belongs to this organization, and neither is evidence of mailbox
control.

### Identity linking and surface isolation

Unauthenticated identity linking is platform-only. Of the three linking paths,
only the first is offered on tenant callbacks, under the controls in
[Requirements for authenticated tenant linking](#requirements-for-authenticated-tenant-linking-3849):

- the authenticated [Connected Identities panel](per-install-sso.md#connected-identities-authenticated-linking-from-account-settings);
- the [password interstitial](per-install-sso.md#sign-in-interstitial-password-challenge-linking); and
- [mailbox-proof linking](per-install-sso.md#mailbox-proof-linking-passwordless-accounts).

The trusted-IdP email-linking flag also has no effect on tenant callbacks. The
interstitial, mailbox-proof, and trusted-IdP paths require
`session[:validated_omniauth_domain_id]` to be `nil`; a validated tenant
callback sets it to the custom-domain ID.

A tenant administrator controls the tenant's IdP configuration and, in
practice, the identity assertions returned by that IdP. OTS therefore cannot
use a tenant assertion, including its email claim, as sufficient authority to
attach a tenant-issued identity to an arbitrary existing platform account.
Once attached, that identity becomes a credential for the account.

The platform connect path has a different trust boundary. The platform
operator controls the provider configuration, and a bind requires all of the
following:

1. an authenticated account session;
2. recent full re-authentication with a local credential, including every
   MFA factor the account requires, consumed single-use at initiation
   (`Onetime::Session::RecentReauth.satisfied?`, #4411);
3. an explicit `connect=1` initiation that creates a short-lived, single-use,
   server-side `sso_connect_intent` containing the session account ID and the
   surface the re-authentication was verified on; and
4. a callback classified as platform-originated, on the surface the intent
   records.

OAuth `state` binds the callback to the browser's SSO initiation. The connect
intent separately proves that the initiation was a **connect** operation for
that specific account. The callback consumes the intent atomically (`GETDEL`,
or GET+DEL in one transaction on older clients), compares it with the current
session account ID, and loads the target account from the session rather than
from the IdP-provided email.

Tenant callbacks run the same pipeline plus the tenant gates described below:

| Situation | Result |
|-----------|--------|
| Authenticated session with a valid connect intent, tenant callback | Bound by full tuple after the surface, enablement, exact-domain membership, and issuer gates pass. Refused: `identity_connect_conflict` for principal and ownership failures; `identity_connect_wrong_domain` for surface, enablement, membership, or issuer failures |
| Unlinked tenant identity whose asserted email matches an existing account, or a Customer record with no `accounts` row | `tenant_sso_link_unavailable` |
| Linked tenant identity whose `accounts` row names no Customer record, while a Customer record has the address of the row | `tenant_sso_link_unavailable` ([what the operator checks](switching-to-full-mode.md#before-you-link-an-existing-row)) |
| Linked OIDC or Entra identity whose account is not a member of the domain's organization and was not created on the domain | `sso_account_not_a_member` ([why](#linked-identities-of-non-members)) |

The surface refusal in the first row is defence-in-depth behind the host-bound
session (below): the auth router refuses a platform session on a tenant host
before any Rodauth route runs, so a tenant initiation from that browser records
no intent and its callback arrives anonymous, landing on the second row. A
session established on the tenant surface itself passes the router and the
surface check and proceeds to the enablement and membership gates.

The refused connect attempt has already consumed its `sso_connect_intent`. A
logged-in tenant callback without a valid intent is logged
`omniauth_connect_intent_absent` and takes the ordinary non-connect path:
existing-identity sign-in, or, for an unlinked identity, the email branches
(JIT creation subject to `before_omniauth_create_account`, or the second row).

The second message arises on an anonymous callback, so no membership state
changes it; the user-facing copy points to an organization-owner invite or
support. An account holder who already has an accepted, active membership for
the domain can sign in on the tenant host and link from Connected Identities.
That membership is the precondition the tenant Connect SSO flow requires
(below); it does not by itself link the identity.

#### Requirements for authenticated tenant linking (#3849)

**Implementation status:** enabled (#4427). `config/hooks/omniauth_connect.rb`
implements the shared callback pipeline, including session-account and
Customer status, surface binding, exact-domain membership, and full-tuple
ownership checks. `OmniAuthConnect.tenant_connect_enabled?` returns `true`. It
is retained as a single re-closable constant for incident response, not an
operator setting: there is no config key on purpose, and its value never
relaxes a gate. When closed, a tenant Connect that passes the session and
surface gates is refused with reason `tenant_connect_prerequisites_incomplete`
before the membership gate runs, so a closed constant binds nothing and writes
no `tenant_connect_membership_authorized` record. The Connected Identities
panel offers Connect for the tenant provider on custom domains (below). The
success/refusal regression matrix below is complete (#4436) and must stay
green.

Authorizing a tenant Connect requires two independent controls. Neither control
may be inferred from the IdP's email claim.

1. **Domain-scoped membership authorization.** The session account's
   `Customer` must have an active `OrganizationMembership` in the organization
   that owns the validated custom domain, and that membership must authorize
   the exact domain:

   ```ruby
   membership&.active? && membership.can_access_domain?(custom_domain)
   ```

   `can_access_domain?` permits either an organization-scoped membership or a
   membership whose `domain_scope_id` equals the custom domain's `objid`. A
   membership scoped to another domain in the same organization must fail.

2. **Tenant-surface-scoped session authority.** The authenticated session must
   itself be established on the same tenant surface, and the account holder
   must have re-authenticated there recently. `logged_in?` plus
   `session[:validated_omniauth_domain_id]` is insufficient: the first proves
   that some account is signed in, while the second validates the SSO
   callback's domain. Neither proves that the existing account session belongs
   to that tenant surface.

   **Decision (2026-09-12).** The standards establish requirements for
   authenticated linking and re-authentication, but they do not prescribe this
   host-local session design:

   - [NIST SP 800-63C-4 section 3.8.1, Account Linking](https://pages.nist.gov/800-63-4/sp800-63c/Federation/#account-linking)
     requires an authenticated session with the subscriber account for every
     linking function. It recommends authentication with an existing
     federated identifier before linking a new one.
   - [OWASP ASVS 5.0.0 requirement 7.5.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x16-V7-Session-Management.md#v75-defenses-against-session-abuse)
     requires full re-authentication before changing sensitive account
     attributes that affect authentication. OTS treats adding a tenant-issued
     login identity as such a change.
   - RFC 6265 section 4.1.2.3 specifies the delivery scope of a cookie without
     a `Domain` attribute. It does not require an application to record a
     tenant marker or authenticate on a particular host.

   OTS chooses the following additional controls to prevent a platform session
   from acquiring a tenant-controlled login method:

   - *Host-bound session.* The session cookie carries no `Domain` attribute
     (`lib/onetime/application/middleware_stack.rb`), so the browser returns it
     only to the host that set it. OTS must additionally record the
     establishing surface at login (the validated custom-domain ID for a
     tenant login, `nil` for the canonical host), treat a request whose
     resolved display domain does not match that record as unauthenticated,
     and require the recorded surface to equal the callback's validated domain
     ID. This marker and its enforcement are OTS controls, not RFC 6265
     requirements.
   - *Recent re-authentication.* Before creating the tenant Connect SSO intent,
     require full re-authentication with an existing local account credential
     within a short window. It must complete every MFA factor required by the
     account's normal local sign-in policy. A password can satisfy this only
     where that policy does not require another factor. A WebAuthn assertion
     can satisfy it only when its credential is usable from the tenant host and
     meets that policy's user-verification and MFA requirements. Rodauth's
     `password_grace_period` and `confirm_password` features are conventional
     primitives; neither is enabled today. Rodauth's `remember` feature is not
     enabled either: the remember-me checkbox extends the signed-in session
     itself (`Onetime::Session::RememberMe`, `lib/onetime/session/remember_me.rb`), so
     no session is restored from a stored credential without a login
     ceremony, and a remembered session's proof ages out like any other. The
     platform Connect path enforces
     this requirement as of #4411 (`Onetime::Session::RecentReauth::CONNECT_MAX_AGE`, 300s; see
     [per-install-sso.md](per-install-sso.md#recent-full-re-authentication-gates-the-intent-4411)).

   Email authentication is not an equivalent option for this requirement.
   [NIST SP 800-63B-4 section 3.1.3.1](https://pages.nist.gov/800-63-4/sp800-63b/authenticators/#out-of-band-authenticators)
   prohibits email for out-of-band authentication. OTS must not use an email
   link to satisfy this re-authentication gate; any future email-based
   exception would be an explicit OTS policy exception, not NIST AAL
   conformance.

   WebAuthn credentials are scoped to an RP ID. [WebAuthn Level 3 section
   5.5](https://www.w3.org/TR/webauthn-3/#dictdef-publickeycredentialrequestoptions)
   requires the requested RP ID to exactly equal the credential's RP ID. A
   passkey registered for the platform RP ID therefore cannot ordinarily be
   used from an unrelated tenant host, and a request for the tenant RP ID does
   not match that platform credential.
   Offer a password or a credential registered for the tenant surface as the
   fallback. Cross-domain passkey use requires an explicitly designed and
   supported [WebAuthn related-origins arrangement](https://www.w3.org/TR/webauthn-3/#sctn-related-origins), including a shared RP ID and its
   `.well-known/webauthn` configuration; it is not automatic. A tenant's
   declared related origins may name only the platform canonical host, a
   platform subdomain, or custom domains owned by the **same organization**;
   an entry naming another organization's custom domain is dropped at read
   time and logged, so it can never make that tenant's passkeys offerable
   here (#4421).

   The re-authentication is performed with the account's existing credential,
   never with the tenant IdP, so a tenant administrator cannot satisfy it by
   minting an assertion.

The second control prevents a platform session that happens to receive a valid
tenant callback from gaining a tenant-issued credential. Callback-domain
validation remains required, but it cannot substitute for session scoping.

The tenant Connect SSO flow must fail closed in the following authorization
order. The request phase remains in `hooks/omniauth.rb`. The shared wrapper in
`hooks/omniauth_connect.rb` consumes intent on entering
`before_omniauth_callback_route`, then calls the tenant validation hook in
`hooks/omniauth_tenant.rb`, then runs the account and binding gates. Consuming
before tenant validation also burns intent when that validation refuses.
This wrapper runs before the gem's cached-account and existing-identity
shortcuts; limiting these gates to `account_from_omniauth` would miss known
identities.

1. **Request phase.** Require an explicit tenant Connect SSO initiation.
   `connect=1` on an authenticated session writes the existing short-lived,
   account-bound `sso_connect_intent`; any non-connect initiation deletes a
   dangling one. An ordinary SSO sign-in must not enter the connect path.
2. **Callback route hook** (`before_omniauth_callback_route`). Validate that
   the callback corresponds to the custom domain that initiated it, enforce
   the tenant SSO policy, and stamp `session[:validated_omniauth_domain_id]`.
   This runs before account resolution.
3. **Consume the intent first.** The callback wrapper consumes the intent
   once (atomic `GETDEL`, before step 2), then compares it with the current
   session account ID after tenant validation, **before every gate below**. Only a present, matching intent
   enters steps 4 to 9; an absent, expired, or mismatched intent is not a
   connect at all and takes the existing non-connect path (logged
   `omniauth_connect_intent_absent`), exactly as on the platform surface.
   This is the order the platform path already uses: every refusal,
   including the tenant refusal, burns the nonce, so a rejected tenant
   connect can never leave an intent live for a later callback within its
   TTL.
4. Require an authenticated, open account loaded from the session
   (`_account_from_session`), never from the SSO email claim. This step owns
   account status on both surfaces: the Rodauth `open` status filter that
   `_account_from_session` applies, and `Customer#suspended?`. The `/auth`
   Roda router does not run `BaseSessionAuthStrategy`, whose per-request
   suspension refusal protects every Otto-routed app, and `SetSuspension`'s
   session sweep cannot see inside encrypted payloads, so a suspended
   customer holding a live session reaches the callback with no refusal
   between them and the bind unless this step refuses it. Steps 6 and 7 do
   not re-check it (**decision 2026-09-15**): `AuthorizeTenantConnect`
   judges the membership, not the principal, and the platform Connect path
   has the same exposure with no membership gate at all, so the check has to
   live in the shared step.
5. Verify that the authenticated session is scoped to that same tenant
   surface. The request surface must resolve, equal the surface recorded in
   the connect intent, and equal the surface recorded at login for this
   session (`Onetime::Session::Surface.matches_request?`). For a tenant
   callback that surface is `{kind: custom, id: validated domain id}`; an
   unvalidated callback on a custom host is never platform Connect. The
   intent's `at` must not be in the future and must be no older than
   `Onetime::Session::RecentReauth::CONNECT_MAX_AGE`. The re-authentication proof itself is not
   re-checked here: `Onetime::Session::RecentReauth.satisfied?` already consumed the full local
   proof at initiation, and consuming a second proof at the callback would
   deny every legitimate callback. This single-use, age-bounded intent
   carries that admission across the IdP round trip. For a tenant callback,
   `OmniAuthConnect.tenant_connect_enabled?` is checked next; a closed
   constant refuses with `tenant_connect_prerequisites_incomplete` before
   step 6 runs.
6. Load the validated `CustomDomain`
   (`CustomDomain.find_by_identifier(domain_id)`), its owning organization
   (`custom_domain.primary_organization`), the session account's `Customer`
   (`Customer.find_by_extid(account[:external_id])`), and the membership
   (`OrganizationMembership.find_by_org_customer(organization.objid,
   customer.objid)`). These are the lookups `hooks/login.rb`,
   `Auth::Operations::JoinDomainOrganization` and
   `Auth::Operations::BackfillTenantIssuer` already perform between them; do
   not introduce a parallel lookup keyed on `org_id` or `custid`. Any nil in
   that chain is a refusal; `can_access_domain?` already returns false for a
   nil domain.
7. Require both an active membership and
   `membership.can_access_domain?(custom_domain)`. Steps 6 and 7 are
   implemented by `Auth::Operations::AuthorizeTenantConnect` (#4413,
   `apps/web/auth/operations/authorize_tenant_connect.rb`): it takes the
   session account row and the validated domain ID, performs exactly the
   lookup chain above, and returns a frozen result whose `authorized?` is the
   only field the caller branches on. Every nil in the chain, an inactive
   row, a sibling-domain scope and a raised lookup are distinct refusal
   reasons, all logged as `tenant_connect_membership_refused`. The operation
   is side-effect free: it never creates, activates or re-scopes a membership
   and never touches `account_identities`. Its regression suite is
   `apps/web/auth/spec/integration/full/authorize_tenant_connect_spec.rb`.
8. Bind the new `(provider, issuer, uid)` identity only to the session account
   and log the successful connection. Do not use the returned email to select
   the account.
9. On any failed check in steps 4 to 7, refuse without falling back to
   email matching, a password interstitial, mailbox proof, or automatic
   `JoinDomainOrganization` membership creation.

Every refusal after step 3 occurs after the intent has already been consumed;
none of them may re-arm or preserve it.

The server-side gates are necessary but not the only change. The Connected
Identities panel (`src/apps/workspace/account/ConnectedIdentities.vue`) must not
infer that a tenant identity is already linked from either a matching route
name or a matching issuer. The rule in `src/shared/utils/sso-link-evidence.ts`:
on the platform surface, a provider whose route name matches a linked identity
is suppressed, because one route maps to one issuer there; on the tenant
surface, Connect is never suppressed, and the callback resolves the complete
tuple. This is a display heuristic, not a control; the server's full-tuple
ownership check is the authority. A platform and tenant can use the same
issuer with different OIDC clients; with
[OpenID Connect pairwise subject identifiers](https://openid.net/specs/openid-connect-core-1_0.html#SubjectIDTypes), the issuer provides a different `sub` value to each client.

**Decision (2026-09-12):** identities are keyed on `(provider, issuer, uid)`.
OpenID Connect Core 1.0 section 5.7 states that "the only guaranteed unique
identifier for a given End-User is the combination of the iss Claim and the
sub Claim." The panel cannot know the callback's `uid`, so it must keep
Connect available whenever equivalence is not already established. At the
callback, after the tenant, session, membership, and intent gates, resolve the
returned full `(provider, issuer, uid)` tuple: accept an existing tuple for the
session account as already connected, bind an unclaimed tuple to that account,
and refuse a tuple owned by another account. The `GET /auth/identities` payload
may display `issuer`, but it cannot safely drive this pre-callback
suppression.

The membership must exist before the bind. A successful tenant assertion must
not create the membership that is then used to authorize attaching that same
assertion as an account credential.

The login completing a successful tenant connect still runs the `after_login`
hook, which consumes the validated tenant domain id and calls
`Auth::Operations::JoinDomainOrganization` for any tenant login
(`hooks/login.rb`). Rodauth's `login_session` clears the Rack session before
`after_login` fires, so the id reaches that hook through a copy the tenant
callback hook carries on the Rodauth instance
(`consume_validated_omniauth_domain_id`, `hooks/omniauth_tenant.rb`); the
session key alone serves only the pre-login readers. That operation checks only
`organization.member?(customer)`,
not `can_access_domain?`, so on this path it returns `already_member` without
creating anything. It is not a substitute for the gate and must not be cited
as a reason to remove it: the gate runs before the bind, the join runs after
the login, and only the former authorizes the credential. Note that the
`already_member` path still runs `adopt_domain_default_org`, which repoints
`default_org_id` to the domain organization and nothing else, so a tenant
connect on a pre-existing platform account may carry that side effect when the
account still owns a personal default workspace and its `default_org_id` is
either empty or points at that workspace. The personal workspace is not
archived; it stays listed and switchable (#4717).

#### Tenant Connect regression matrix

Each row below has an end-to-end callback assertion, where applicable, and the
listed validation lanes must pass without skips or timeouts on every change to
the pipeline, its gates, or the panel. Unit tests of individual policy objects
support this coverage but do not replace callback coverage.

| Area | Required acceptance evidence |
|------|------------------------------|
| Initiation and re-authentication | A custom-host flow through `POST /auth/reauth`, Connect initiation, and callback; password-only success where policy permits; password alone refused when MFA is required; password plus required MFA succeeds; remembered and email-authenticated sessions cannot mint an intent. |
| Session surface | Tenant A session succeeds only on tenant A; tenant A → tenant B and tenant → platform callbacks refuse; the initiating cookie is host-only; every refusal consumes the intent. |
| Callback validation | A live intent is consumed before domain mismatch, tenant policy, principal, enablement, membership, and identity-ownership refusals. A replay cannot bind. |
| Principal and authorization | Open account and unsuspended Customer required; exact-domain, organization-scoped, and owner memberships succeed; missing, inactive, wrong-organization, and sibling-domain memberships refuse. |
| Identity ownership | Unclaimed full tuple binds to the session account; same-account tuple is idempotent; another account's tuple refuses without changing the session. IdP email is irrelevant. |
| No fallback | With trusted-email linking enabled and a victim email asserted, every failed tenant gate still creates no identity, account, membership, password challenge, or mailbox-proof challenge. |
| Post-login behavior | Successful Connect reaches `JoinDomainOrganization` as an existing member, creates no membership, and preserves its scope; any documented default-workspace adoption is asserted separately. |
| Client behavior | Platform routes remain suppressed when linked. Tenant routes remain visible despite matching route, issuer, or masked UID, and submit `connect=1`. |
| Concurrency | Two simultaneous intent consumers yield one payload. Two PostgreSQL writers for one unclaimed tuple leave one row and produce only the documented idempotent/conflict outcomes. |
| Browser journey | A custom-host Connected Identities journey covers panel → local re-authentication → Connect initiation → callback success, plus at least one cross-surface or ownership refusal (`e2e/system/connected-identities-custom-host.spec.ts`, run by `.github/workflows/e2e-tenant-connect.yml`). No operator override for the enablement constant exists. |

The focused acceptance files are:

- `apps/web/auth/spec/integration/full/omniauth_connect_link_spec.rb`
- `apps/web/auth/spec/integration/full_mfa/omniauth_connect_reauth_mfa_spec.rb`
- `apps/web/auth/spec/integration/full_mfa/omniauth_connect_reauth_webauthn_spec.rb`
- `apps/web/auth/spec/integration/full/authorize_tenant_connect_spec.rb`
- `apps/web/auth/spec/integration/full/callback_validation_spec.rb`
- `apps/web/auth/spec/integration/full/bind_sso_identity_postgres_spec.rb`
- `spec/integration/full/session_surface_login_stamp_spec.rb`
- `apps/web/auth/spec/operations/bind_sso_identity_spec.rb`
- `try/unit/session/sidecar_try.rb`
- the session/re-authentication unit and route specs
- `e2e/system/connected-identities-custom-host.spec.ts`
- `src/tests/shared/utils/sso-link-evidence.spec.ts`
- `src/tests/apps/workspace/account/ConnectedIdentities.spec.ts`

When changing any of this, run the focused files first, then
`pnpm type-check:tests`, the complete Vitest suite, and the `unit`,
`full-sqlite`, and PostgreSQL full-auth lanes. The final run must include the
browser/system suite. A passing focused subset is not sufficient on its own.

#### Why the domain scope matters

One organization can own multiple custom domains with different SSO issuers:

```text
Organization Acme
├── secrets.acme.example  → issuer A
└── internal.acme.example → issuer B
```

A user can be authorized only for `secrets.acme.example`. A check such as
`organization.member?(customer)` would incorrectly admit that user on
`internal.acme.example`. The required authorization is:

```text
active member of Acme
AND
allowed to access the exact domain whose SSO issuer returned the identity
```

`Auth::Operations::JoinDomainOrganization` produces this scope model for SSO
joins but does not enforce it. The first tenant SSO login of an account that it
creates, or that was created on the domain, creates a membership
scoped to that domain, unless the domain's `grant_org_scope` setting is on, in
which case the membership is organization-scoped. Its existing-member
short-circuit is `organization.member?(customer)`, the check the Acme example
calls incorrect, so a member scoped to a sibling domain is neither re-scoped
nor checked on a later SSO login through another domain of the same
organization.

Memberships created by an organization owner's invitation carry no
`domain_scope_id` and are therefore organization-scoped: an invited account
passes `can_access_domain?` for every custom domain the organization owns. An
SSO join that finds a pending invitation for the same email activates that
invitation and inherits its organization scope rather than the domain scope.
It leaves the invitation alone when the IdP reported the address as
unverified (`email_verified: false`, Entra `xms_edov: false`, no GitLab
`confirmed_at`, or a claim that could not be read), at this sign-in or at the
one that created the account, and nobody has proven the address since. The
person then joins as any other SSO member does, with the `member` role and the
domain scope (or organization scope with `grant_org_scope`), and the
invitation stays pending. A member cannot accept it. An organization owner
can change the member's role, which leaves the scope as it is, and then
revokes the invitation. For the role and the scope of the invitation, the
owner instead removes the member, an operator verifies the address
(`bin/ots customers verify`), and the person signs in again while the
invitation is pending.
The domain-scoped case in the Acme example arises from SSO joins, not from
invitations.

Because the IdP a domain's configuration names creates accounts for every
email domain the organization has proven, activates pending invitations
for addresses it does not report as unverified (organization-scoped ones
included) and, with `grant_org_scope`, admits new
members organization-wide, changing that configuration needs an
organization-scoped membership: `PUT`, `PATCH` and `DELETE
/api/domains/:extid/sso` refuse a domain-scoped member with 403
(`domain_scoped_forbidden`), and a diagnostics run with `activate` reports
`not_permitted` for one. A domain-scoped member who holds `manage_org` and
`manage_sso` can still read the configuration, test the connection and run
diagnostics. A site operator acting without a membership is not refused.

`OrganizationMembership#can_access_domain?` evaluates both forms and is
already the enforcement primitive for domain resource access (the domains API,
`OrganizationLoader`). On the identity side,
`Auth::Operations::BackfillTenantIssuer` uses it as an authorization gate
before changing a legacy identity row, and
`Auth::Operations::AuthorizeTenantConnect` (#4413) uses it as the pre-bind gate
for a new tenant connection; the SSO join path does not.

#### Linked identities of non-members

An OIDC or Entra identity is stored with its provider and issuer, and not with
the domain it was connected on. Domains of different organizations can use the
same issuer. A match on a custom domain therefore does not show that the
identity was connected there. `Onetime::DomainSigninMembership` accepts it only
when one of these is true:

- The account is an active member of the domain's organization with access to
  the domain.
- The account was created on the domain (`customer.signup_domain_id`). It joins
  the organization again if it is not a member.

Every other account is refused with `sso_account_not_a_member`, before anything
on the account changes. An open invitation is not sufficient, because the join
would use it without the person. The person accepts the invitation after another
sign-in, on the domain or on the main site, and can then use SSO on the domain.
The refusal is in the domain's SSO settings as the last sign-in.

This includes accounts of the same install that were created on the main site.
After an upgrade from a version without this rule, look at the members with the
source `sso` on the Members page. An account that joined through a shared
provider before the upgrade stays a member until an owner removes it. Also see
[ADR-055](../adr/adr-055-membership-decides-custom-domain-sign-in.md) for accounts
of a domain that moved to a different organization: they still count as created
on the domain.

A SAML identity is stored with its domain, so this rule does not apply to it.

#### Why issuer backfill has an additional provenance gate

`Auth::Operations::BackfillTenantIssuer` also requires:

```ruby
customer.signup_domain_id.to_s == custom_domain.identifier.to_s
```

and refuses an account from a password sign-up (`provisioning_origin`
`domain_signup` or `invite`), because a password sign-up on the domain records
the same `signup_domain_id`. A blank origin passes: SSO accounts created before
that field existed have none.

That operation rewrites a legacy identity whose issuer is the empty-string
sentinel. Membership alone cannot establish whether such an ambiguous row came
from the tenant IdP, the platform IdP, or another tenant using the same provider
route. The signup-domain check supplies additional provenance before the
operation changes the row.

A fresh tenant connect receives an issuer-specific identity from the validated
callback and binds it to a session-selected account, so it does not have the
same legacy-row ambiguity. **Decision (2026-09-12):** `signup_domain_id` is
not a requirement for new tenant connections. [NIST SP 800-63C-4 section
3.8.1](https://pages.nist.gov/800-63-4/sp800-63c/Federation/#account-linking)
requires an authenticated session with the subscriber account for linking and
recommends authentication using an existing federated identifier. The identity
being bound is unique per OpenID Connect Core section 5.7 by issuer and
subject; neither standard conditions the bind on where the account was
created. Authority here therefore comes from the account holder's
authenticated, recently re-authenticated session plus the domain-scoped
membership; where the account originally signed up is irrelevant to either,
and requiring it would refuse legitimate cases such as an employee whose
platform account predates the tenant, with no security gain. The provenance
check stays specific to the backfill operation and cannot replace either of
the two required controls above.

The callback pipeline runs the membership gate on every tenant Connect. The
enablement constant is a kill switch, not a substitute for any control:
closing it refuses tenant Connect outright, and it stays open only while the
regression matrix above stays green. A pipeline whose controls are not
demonstrated together could allow a tenant-controlled IdP to become a login
method for an account outside the tenant authorization boundary.

## SAML 2.0 for a Custom Domain

Provider type `saml` (#4450). The domain's SSO configuration holds the IdP
trio instead of an OAuth client credential. The runtime strategy is the same
`OmniAuth::Strategies::RequestBoundSAML` subclass, with the same hardened
options, as platform SAML — the gates and refusal codes in
[per-install-sso.md](per-install-sso.md#saml-20-1) apply unchanged.

The install must have `SAML_ENABLED=true` (#4604; default off). While it is
off, the `saml` route is not registered, a saved `saml` record is refused by
the availability ladder (`:saml_disabled`) so its sign-in button disappears,
the API refuses to create or edit a `saml` configuration (422 on
`provider_type`) while still accepting a disable-only `PATCH` and `DELETE`,
and the form does not offer SAML for a new configuration. A domain with
`enforce_sso_only` and a SAML configuration has no sign-in method while the
switch is off. See
[SAML is switched off](per-install-sso.md#saml-is-switched-off).

| Field | Required | Rules |
|-------|----------|-------|
| `idp_sso_service_url` | yes | `https://` URL with no userinfo, no fragment (ruby-saml appends `?SAMLRequest=` by concatenation, so a `#…` would swallow it), no trailing dot on the host, whose origin is CSP-safe (a plain hostname — no spaces, quotes or punctuation in the host). The server never fetches it (the browser is redirected to it), so unlike an OIDC issuer it gets no SSRF host check and an IdP on a private network is accepted; its origin is admitted into this domain's CSP `form-action` and `HttpOrigin` allowances |
| `idp_entity_id` | yes | The IdP's EntityID exactly as it sends it in `<Issuer>`. Surrounding whitespace is stripped on input; the stored value is compared byte for byte at every sign-in. Identities from this domain are keyed on it **scoped to the domain** (`"<domain_id>\|<EntityID>"`), never on the bare EntityID — see below |
| `idp_cert` | yes | Exactly one PEM `-----BEGIN CERTIFICATE-----` block that parses as X.509 and is inside its validity window when saved (not expired, not yet valid). CRLF and the literal-`\n` single-line form are accepted |

`client_id`, `client_secret`, `issuer` and `tenant_id` are neither required
nor stored for `saml` — a `PUT` or `PATCH` clears whichever side the provider
type does not use, so an unvalidated credential never waits on the record for
a later type switch. Switching *to* `saml` needs the full trio; switching away
needs `client_id` again. `idp_cert_fingerprint`,
`idp_cert_fingerprint_algorithm` and `idp_cert_multi` are refused with `422`
for every provider type.

The three fields are `encrypted_field`s bound to the domain id (AAD). They
are not secrets — the API returns them in plaintext — but together they are
the domain's trust anchor, and the binding means a value copied from another
domain's record fails to decrypt instead of silently pointing this domain's
sign-ins at another IdP. A reveal failure is an error state, never "unset":
the serializer lists such fields in `unreadable_fields`, the SSO form shows
them as needing re-entry, and a sign-in through the record is refused.

The identity key follows the same boundary. An EntityID is an unauthenticated
name: the domain admin asserts it alongside their own signing certificate, and
nothing outside the record vouches for the pair (an OIDC issuer, by contrast,
is tied to an origin by discovery). So a tenant SAML identity is keyed
`(route, "<domain_id>|<EntityID>", NameID)` — the EntityID scoped to the
domain whose record pinned the certificate — rather than on the bare
EntityID, which platform rows and other domains' rows would share. Two domains
that name the same IdP therefore get separate identities and accounts, and a
domain that configures another IdP's EntityID with its own certificate can
match nothing but its own rows.

A domain keeps its id when an operator transfers it to another organization,
so the key also has a generation from the first transfer on:
`"<domain_id>~<n>|<EntityID>"`. The identities of the former organization stay
in the database and match nothing. See
[Transferring a domain](#transferring-a-domain).

`bin/ots sso backfill-issuer` refuses `saml` domains outright, with or without
`--issuer` (see below).

### What to register at the IdP

The SP identifiers are derived per request from the domain's public host, and
the API returns them read-only as `sp_entity_id` and `acs_url` (the SSO form
shows them under "Service provider details"):

| IdP setting | Value |
|-------------|-------|
| SP EntityID / Audience ("SP Entity ID (metadata URL)" in the form) | `https://{custom-domain}/auth/sso/saml/metadata` |
| Assertion Consumer Service URL, HTTP-POST binding | `https://{custom-domain}/auth/sso/saml/callback` |
| SP metadata | `https://{custom-domain}/auth/sso/saml/metadata` |

`saml` here is the platform route name (`SAML_ROUTE_NAME`); the API's values
already reflect an override. The API returns them before the domain is
verified, and the form labels them as not live yet: register them at the IdP
now, and they take effect once verification completes. Until then tenant SSO
is not offered on sign-in surfaces, and SSO requests that reach the sign-in
hook are refused with `sso_domain_unverified` (see
[Unverified domains](#unverified-domains)). For
a verified custom domain served on the default port, the API values match the
identifiers built by the sign-in hook from the request's public host. On a
non-default port, confirm the identifiers returned by the domain's metadata
endpoint, once the domain is verified, before relying on them.

The default requested NameID format is persistent. Tenant `name_id_format`
can request another supported format or omit the policy; the transient format
is rejected at save time, and a transient response is refused at login, because
there is no per-domain stable UID attribute override. Changing the format
re-keys existing identities (the NameID is the identity key); the change is
recorded at WARN in the audit log. See [SAML policy settings](saml-policy.md)
for the API fields, supported values, and the re-keying note.
Assertions must use RSA-SHA256/384/512 signatures and SHA-256/384/512 digests;
ECDSA is unsupported. Supply the email as an attribute named `email` or `mail`.
IdP-initiated sign-in and single logout are not supported.

The install must use a host-only session cookie with
`site.session.same_site: lax` or `none` and `secure: true`; `strict` is
unsupported. The callback stages the cookieless POST and redirects to a GET
that recovers the initiating session. See [SAML callback transport](saml-callback-transport.md).
Because an organization admin cannot change the install's cookie, the API
refuses SAML creation or re-enablement while it is incompatible (422 on
`provider_type`). Existing records retain disable, repair, replacement, and
delete recovery paths.

### Import IdP metadata

In the domain's SAML settings, fetch the IdP's public HTTPS metadata URL.
For Microsoft Entra, use the **App Federation Metadata Url**. Review the
returned SSO URL and EntityID, select a signing certificate, apply the values
to the form, and save. Fetching alone changes no saved configuration. This is
a manual import, not automatic metadata or certificate refresh; plan
certificate rotation separately.

The preview endpoint is `POST /api/domains/:extid/sso/metadata`, with
`metadata_url` in the request body. It permits 30 requests per customer per
hour by default; configure the `SSO_METADATA_FETCH_RATE_LIMIT_*` settings in
[`etc/config.yaml`](../../etc/config.yaml). See the
[metadata fetch implementation](../../apps/api/domains/logic/sso_config/fetch_idp_metadata.rb)
for request validation and response details.

Use the actual tenant EntityID, not a template such as
`https://sts.windows.net/{tenantid}/`. Unresolved brace placeholders are
rejected when saving, testing or re-enabling domain SAML; an existing
configuration can still be disabled. The same validation prevents platform
SAML from being enabled with a placeholder in `SAML_IDP_ENTITY_ID`.

### Validation, test and expiry

- **Test connection** for `saml` is local. The URL, EntityID and certificate
  are checked without contacting the IdP, and a success reports the
  certificate subject, its `not_after` date and days remaining. Success means
  `PUT`/`PATCH` will accept the same values; a failure carries
  `details.error_code` (`invalid_sso_url`, `invalid_entity_id`,
  `invalid_certificate`, `certificate_expired`, `certificate_not_yet_valid`)
  and `details.field`; a certificate outside its validity window also carries
  `details.certificate_not_before` and `details.certificate_not_after` (ISO
  8601).
- **Expiry after save** does not invalidate the record: it stays editable and
  can be disabled (the API re-validates the whole record on every `PATCH`, so
  an expiry invariant would make an expired config impossible to turn off).
  Every sign-in through it is refused with `sso_config_unusable` and the
  `omniauth_tenant_config_unusable` audit event until a current certificate
  is saved. Only one certificate is trusted at a time; there is no overlap
  window for rotation.
- **Identity key** is `(route, "<domain_id>|<idp_entity_id>", NameID)` — the
  EntityID scoped to this domain, with `~<n>` after the domain id once it was
  [transferred](#transferring-a-domain), never the bare EntityID (see the identity
  key discussion at the top of this section). Changing
  `idp_entity_id` changes the key for this domain only and orphans the
  domain's existing identities. `bin/ots sso backfill-issuer` refuses `saml`
  domains outright, with or without `--issuer`: the legacy `''` rows on a
  shared route hold OAuth/OIDC `sub` values from the domain's previous
  provider, and a SAML uid is a NameID — a different namespace, so stamping
  the SAML issuer onto those rows would let a NameID that collides with an
  old `sub` resolve to that account. Tenant SAML postdates migration 008, so
  no legitimate saml `''` rows exist; a switch to `saml` needs an explicit
  per-account subject → NameID mapping, which the tool does not provide.
- **Provider metadata** is `requires_domain_filter: true`,
  `idp_controls_access: false`, the same posture as generic OIDC: "SAML"
  names a protocol, not an IdP, so an email-domain allowlist is recommended
  unless the IdP itself restricts which users may reach the application.

### Origins

CSP `form-action` and the `HttpOrigin` allowance for the cross-site POST
callback are both derived from the record's `idp_sso_service_url` origin
(`Onetime::AuthConfig::TENANT_ORIGIN_SOURCE_FIELDS`, `oidc` → `issuer`,
`saml` → `idp_sso_service_url`), never from the EntityID, and only on that
domain's host. There is no per-domain override; an IdP whose login page posts
back from a different origin than its SSO service URL cannot be used.

## Generic OIDC for a Custom Domain

Provider type `oidc`. The record holds the issuer, client ID and client
secret. The issuer must serve OIDC discovery; Test Connection fetches the
discovery document and compares its `issuer` value exactly (see
[Common Issues](#common-issues)). The sovereign Entra section below uses this
provider type.

### Token endpoint authentication

By default the client secret is sent to the IdP's token endpoint in an
`Authorization: Basic` header (`client_secret_basic`). An IdP may accept only
that form, or only the request-body form (`client_secret_post`). The
**Advanced** section of the domain's SSO form has a **Token endpoint
authentication** select with three choices:

| Choice | Stored value | What is sent |
|--------|--------------|--------------|
| Automatic (default) | empty | `client_secret_basic`. A platform `OIDC_CLIENT_AUTH_METHOD` value never applies to a custom domain |
| Authorization header (`client_secret_basic`) | `client_secret_basic` | The client ID and secret in an `Authorization: Basic` header |
| Request body (`client_secret_post`) | `client_secret_post` | `client_id` and `client_secret` as form fields in the token request body |

Leave it on Automatic unless the IdP requires one method. Test Connection
reports the methods the IdP advertises in its discovery document
(`token_endpoint_auth_methods_supported`). When the selected method is not in
that list, the test still passes and shows a warning that names the
advertised methods; sign-in may still work, but if the token exchange fails,
choose an advertised method. A document that omits the list is treated as
advertising `client_secret_basic` only, the default that OpenID Connect
Discovery 1.0 section 3 gives for that field.

Saving the form with Automatic selected clears a stored choice. Existing
records have no stored choice and keep the default. The domain SSO change log
records changes to this field (never the secret). The setting applies to
`oidc` only: it is cleared for `entra_id` and `saml`, which have no option.
Entra always sends the secret in the request body (#4764).

## OIDC for sovereign Microsoft Entra tenants

Per-domain `entra_id` uses the commercial Microsoft authority and cannot be
pointed at a sovereign cloud. Configure a sovereign tenant as generic OIDC:

| Field | Value |
|-------|-------|
| `provider_type` | `oidc` |
| `issuer` (US Government) | `https://login.microsoftonline.us/{tenant_id}/v2.0` |
| `issuer` (Microsoft Cloud China / 21Vianet) | `https://login.partner.microsoftonline.cn/{tenant_id}/v2.0` |

Replace `{tenant_id}` with the directory's tenant ID. The issuer must be the
**v2.0** issuer. Do not use the v1 issuer,
`https://sts.windows.net/{tenant_id}/`: its issuer origin differs from the
origin of the authorization endpoint. Per-domain CSP derives an origin from
the issuer, while Chromium checks the authorization endpoint destination, so
that split blocks the sign-in redirect. `SSO_FORM_ACTION_ORIGINS` is the
process-wide fallback for such split-endpoint OIDC configurations, but the v2.0
issuer avoids the split for Entra sovereign tenants.

The issuer is entered manually; there is no sovereign-cloud preset. It must be
an HTTPS URL with a public host, and it must serve valid OIDC discovery. Check
the exact value against the IdP's published metadata and test the connection
before enabling SSO. A syntactically valid typo can pass URL validation but
fail discovery; on Chromium-family browsers, a wrong derived origin can also
appear as an apparent no-op with a `form-action` CSP violation.

### Access control

Generic OIDC is not assumed to enforce Entra application assignments. Set
`allowed_domains` to the email domains that may use the custom domain. The
allowlist is enforced on every tenant SSO callback; an empty list allows every
email domain that the IdP authenticates. This differs from `entra_id`, where
app assignment is treated as the access-control boundary for who may sign in.
On either provider type, where the verified-email-domain rule is on, an
account is created only for an address inside a domain the organization has
proven; see [Verified email domains](#verified-email-domains). App assignment says nothing
about the domain of the `email` claim.

Passing the allowlist does not make the asserted address mailbox-verified. A
JIT-provisioned member is stamped `verified_by: 'sso'`, which opens the account
but is not mailbox proof; see
[SSO verification is not mailbox proof](per-install-sso.md#sso-verification-is-not-mailbox-proof).

An internationalised domain can be entered in either form. Entries are stored
as typed and compared by A-label, so `bücher.de` matches an IdP that asserts
`xn--bcher-kva.de`, and the reverse. A sign-in that matched only because the
forms differed logs `omniauth_tenant_domain_idn_match` with the stored entry
and the asserted domain. A Unicode entry with no exact A-label form (fullwidth
letters, an ideographic full stop, a soft hyphen) is rejected when saved.

### Switching an existing Entra configuration

Changing a tenant from `entra_id` to `oidc` changes its identity key. Under
`entra_id`, identities use provider `entra` and uid `tid+oid`; under `oidc`,
they use the OIDC route name (normally `oidc`) and uid `sub`. Existing users
are therefore treated as unlinked after the switch unless the stored identity
records are migrated deliberately.

`bin/ots sso backfill-issuer` does not migrate this change: it only stamps an
issuer onto legacy identity rows whose issuer is `''`. Sovereign tenants could
not have worked through `entra_id`, so this is migration debt only for a
previously configured tenant that was pointed at the wrong cloud.

## Transferring a domain

An operator can give a domain to another organization (`bin/ots domains
transfer`, or the admin console), or give a domain without an organization to
one (`bin/ots domains transfer`, `domains create`, `domains repair --org-id`).
The identity provider that was configured belongs to the organization that had
the domain, so in the same write:

- the domain's SSO configuration and its last sign-in result are deleted;
- sessions that were opened through SSO on the domain stop working, and a
  sign-in that is in progress is refused;
- the domain's SAML identities stop matching, also when the new organization
  configures the same EntityID (see the identity key under
  [SAML 2.0 for a Custom Domain](#saml-20-for-a-custom-domain)).

This is so for two organizations of one customer too. Configure SSO again in
the receiving organization. An existing account whose SAML identity no longer
matches is not linked by its email address. For such a person:

1. Add them to the receiving organization. A transfer does not move
   memberships, and linking needs an active one.
2. Enable a sign-in method other than SSO on the domain (they are off by
   default), keep SSO enabled there, and let them sign in with that method.
3. They connect the identity under
   [Connected Identities](#requirements-for-authenticated-tenant-linking-3849).

Sessions opened with a password, an emailed link or a passkey stay. So do
memberships, and the domain's other settings. If those settings restrict
sign-in to SSO, nobody can sign in on the domain until SSO is configured again;
the receiving organization does that on the main host. OIDC and Entra identities are
keyed on the issuer that the provider proves, not on the domain, and still
match if the same issuer is configured again.

A domain that was transferred before this rule existed is not changed: the
former organization's SSO configuration, SAML identities and SSO sessions can
still be in effect. To end them, transfer the domain to another organization
and back, then configure SSO again. This also ends the SAML identities and SSO
sessions of the organization that has the domain now, so its members follow the
steps above. The audit log helps to find such domains, as far back as it goes:
look for `domain.transfer`, and for `domain.create` and `domain.repair` with
`adopted_orphan`.

## Troubleshooting

### SSO Tab Not Appearing

1. **Check the organization feature flags**:
   ```bash
   echo "$ENABLE_ORGS"
   echo "$ORGS_SSO_ENABLED"
   ```
   Both values must be `true`.

2. **Publish and materialize the catalog** after any entitlement change:
   ```bash
   bin/ots billing catalog sync
   ```

3. **Verify the organization's effective entitlement**:
   ```bash
   bin/ots billing diagnose --org <organization-extid> --entitlement manage_sso
   ```

4. **Check frontend debug logs** (if enabled):
   ```
   [OrganizationSettings] SSO visibility: ...
   [useEntitlements] can(): { entitlement: "manage_sso", ... }
   ```

### Common Issues

| Symptom | Cause | Fix |
|---------|-------|-----|
| SSO tab missing | `ORGS_SSO_ENABLED` is not `true` | Enable `ORGS_SSO_ENABLED=true` and restart the auth application |
| SSO tab missing | `manage_sso` is not materialized for the organization | Add it to `billing.yaml`, then run `bin/ots billing catalog sync` |
| Mismatch between YAML key and plan | Root uses `sso`, plan uses `manage_sso` | Use consistent naming (`manage_sso`) |
| SSO configured but login fails | No custom domain with SSO config | Add custom domain and configure SSO |
| Test Connection fails with `issuer_mismatch` (OIDC only) | The configured issuer is not exactly the discovery document's `issuer`. The comparison is exact, including any trailing slash (Auth0 uses one) | Set the Issuer URL to the **Discovered Issuer** value shown in the result, character for character, and test again |
| Test Connection fails with `discovery_too_large` | The discovery document is larger than the 256 KiB limit | Check that the issuer URL points at the IdP, not at a page that returns a large document |
| Generic OIDC sign-in fails at the token exchange with `invalid_client` from the IdP | The IdP refuses the way the client secret was sent (the default is the `Authorization: Basic` header), or the secret is wrong | Run Test Connection and read the advertised methods. Under **Advanced**, set **Token endpoint authentication** to a method the IdP lists, save, and sign in again. See [Token endpoint authentication](#token-endpoint-authentication). If every method fails, check the secret itself |
| Platform SSO used instead of domain SSO | The custom domain has no active tenant SSO configuration and `SSO_ALLOW_PLATFORM_FALLBACK=true` | Configure and enable tenant SSO for the domain, or disable platform fallback. Platform SAML is excluded from this fallback, and so is a domain whose tenant SSO waits only on verification |
| SSO sign-in lands on `sso_domain_unverified` | The domain's SSO configuration is enabled and permitted, but the domain's ownership is not verified (never verified, or verification lapsed) | Complete domain verification, or have the operator set a verification override. Check the `omniauth_tenant_domain_unverified` log event for the host and domain |
| SAML sign-in lands on `sso_config_unusable` | The domain's SAML record is unusable: expired certificate, or a field that no longer decrypts | Check the `omniauth_tenant_config_unusable` log event; save a current certificate or re-enter the flagged fields |
| Entra ID sign-in lands on `sso_config_unusable`, or a save is refused with "Tenant ID must be a valid UUID" | The domain's tenant ID is not a UUID, for example `common` or a domain name | Save the directory (tenant) ID that the Entra admin center shows |
| SAML save refused: "SAML sign-in cannot complete on this install: site.session.same_site is …" | The install's session cookie is not Secure with SameSite=Lax or None; creation and re-enablement are refused | The operator sets `site.session.same_site: lax` or `none` with `secure: true` (see [per-install-sso.md](per-install-sso.md#saml-20-1)) and restarts; boot logs the same rule as `[OmniAuth] SAML is enabled … but …` only for the tenant placeholder (`ORGS_SSO_ENABLED=true`, no platform `SAML_*` vars) — with platform `SAML_*` vars set the boot line is `[OmniAuth] Skipping SAML provider 'saml': …` instead |
| SAML save refused: "must have a plain hostname (no spaces, quotes or punctuation in the host)", "must not contain a fragment" or "host must not end with a dot" | The SSO URL's host carries characters the CSP `form-action` directive cannot carry, or a trailing dot that the derived origin would strip (the browser would then POST from an origin that was never admitted) | Enter the IdP's SSO URL with a plain hostname. Private-network IdPs are accepted: the server never fetches this URL |
| SAML callback returns 403 | The POST's `Origin` is neither the applicable SSO-service origin nor an explicit tenant `callback_origins` entry, or the domain has no active tenant SAML configuration | See [Custom-Domain POST Returns 403](#custom-domain-post-returns-403-httporigin) |

### SSO Login Blocked on Chromium-Family Browsers (CSP `form-action`)

**Symptom:** Clicking the domain SSO button appears to do nothing, and the browser console reports a Content-Security-Policy error for `form-action`. This affects Chrome, Edge, and other Chromium-family browsers; Firefox does not enforce `form-action` across this redirect chain.

**Cause:** The sign-in page posts to `/auth/sso/{provider}`, which redirects to the domain's IdP authorization endpoint. CSP must permit that IdP destination as well as the initial same-origin form target.

**Normal behavior:** The application resolves the domain's enabled SSO configuration per request and adds its IdP origin to `form-action` only for that domain's response. Standard tenant OIDC configurations whose issuer and authorization endpoint share an origin, tenant SAML configurations (origin of `idp_sso_service_url`), and commercial-cloud tenant Entra configurations, require no environment configuration.

**Exceptions:**

- **OIDC issuer differs from the authorization endpoint:** The per-request policy derives the issuer origin, but CSP checks the authorization endpoint's origin. Add that endpoint origin to `SSO_FORM_ACTION_ORIGINS`.
- **Sovereign-cloud Entra:** Per-domain Entra uses the commercial Microsoft endpoint, `https://login.microsoftonline.com`; it cannot be redirected to a sovereign cloud through `SSO_FORM_ACTION_ORIGINS`. Configure the domain as `oidc` with the sovereign issuer instead, so its origin is added per request.
- **Tenant SSO configuration cannot be read while rendering the sign-in page:** No IdP origin is added for that response. The browser reports the CSP error until the lookup succeeds; `SSO_FORM_ACTION_ORIGINS` is a manual fallback where this availability risk cannot block sign-in.

`SSO_FORM_ACTION_ORIGINS` is process-wide: it widens CSP for every page, tenant, and canonical host. Use it only for a known exception, with the exact additional origin:

```bash
SSO_FORM_ACTION_ORIGINS="https://auth.example.gov"
```

Operational triage — the `TenantCspExtras` log signals, how to read the emitted header, and resolution by cause: [docs/runbooks/tenant-sso-csp-form-action.md](../runbooks/tenant-sso-csp-form-action.md).

### Custom-Domain POST Returns 403 (`HttpOrigin`)

This is separate from CSP. `HttpOrigin` validates the **source** of `POST /auth/sso/{provider}`; CSP `form-action` validates the IdP **destination** after the redirect.

With proxies that rewrite `Host` to the canonical host while forwarding the public custom domain in a trusted header, older installations can reject custom-domain SSO requests with `403` and `attack prevented by Rack::Protection::HttpOrigin`. Upgrade to the release containing #4170. The fix compares `Origin` with the request's resolved `env['onetime.display_domain']`; do not work around this by maintaining a custom-domain origin allowlist in environment configuration.

A SAML **callback** is a second case: the IdP posts the response cross-site,
so its `Origin` is the IdP's, not the domain's. `HttpOrigin` admits a POST to
the tenant's resolved SAML callback route when the `Origin` equals the
origin derived from its `idp_sso_service_url`, or an explicit
`callback_origins` entry. Additional origins are callback-only; they do not
widen CSP or other routes. Literal `Origin: null` is denied by default;
only the deployment operator can enable the
[scoped null-origin exception](saml-policy.md#operator-opt-in-for-literal-origin-null)
with `SAML_ALLOW_NULL_ORIGIN=true`. The tenant API cannot enable it. A missing
Origin retains the middleware's existing behavior. Platform SAML is not
available as a custom-domain fallback. The tenant allowance denies on uncertainty, including an
unverified custom domain, an unreadable tenant record, or a datastore error.

## Related Configuration

### Organization Switcher

The organization switcher (separate from SSO tab) requires:

```bash
ENABLE_ORGS=true
```

This controls `features.organizations.enabled` in the bootstrap response.

### AUTH_SSO_ENABLED vs ORGS_SSO_ENABLED

Independent flags is the cleaner design.

Distinction:
- AUTH_SSO_ENABLED: Install-level SSO on canonical domain (env-configured providers)
- ORGS_SSO_ENABLED: Org-level SSO for custom domains (DB-configured per-domain)

The two features serve fundamentally different use cases:

┌──────────────────┬──────────────────┬──────────────────────────────────┬─────────────────────────────────────────┐
│       Flag       │      Scope       │          Configuration           │                Use Case                 │
├──────────────────┼──────────────────┼──────────────────────────────────┼─────────────────────────────────────────┤
│ AUTH_SSO_ENABLED │ Canonical domain │ Env vars (OIDC_*, ENTRA_*, etc.) │ Self-hosted enterprise with single IdP  │
├──────────────────┼──────────────────┼──────────────────────────────────┼─────────────────────────────────────────┤
│ ORGS_SSO_ENABLED │ Custom domains   │ DB per-domain (CustomDomain::SsoConfig)  │ SaaS offering enterprise SSO to tenants │
└──────────────────┴──────────────────┴──────────────────────────────────┴─────────────────────────────────────────┘

The key scenario that breaks hierarchical design:

A SaaS operator may want AUTH_SSO_ENABLED=false (users sign up with passwords on onetimesecret.com) while
ORGS_SSO_ENABLED=true (enterprise customers configure SSO for secrets.acme.com). A master switch would force enabling
install-level SSO (with dummy or unused providers) just to unlock the org-level feature.

Why independent is more maintainable:

1. Single responsibility: Each flag controls exactly one subsystem. AUTH_SSO flows through AuthConfig.sso_enabled? →
Rodauth OmniAuth. ORGS_SSO flows through features.organizations.sso_enabled → CustomDomain::SsoConfig resolution.
2. No coupling bugs: Changes to install-level SSO can't accidentally break org-level SSO or vice versa.
3. Clearer config intent: AUTH_SSO_ENABLED=false, ORGS_SSO_ENABLED=true explicitly communicates "no platform SSO, yes
tenant SSO" without needing to understand implicit relationships.
4. Entitlements already provide the per-org gate: The manage_sso entitlement controls which organizations can use domain
  SSO. The feature flag gates the entire capability at the install level—orthogonal concerns.

The one exception: If the underlying OAuth session machinery required AUTH_SSO_ENABLED to be true for any OAuth to work,
  coupling would be necessary. But from the recon, domain SSO has independent provider resolution that doesn't depend on
install-level providers.

## Billing

### Billing Disabled (Standalone Mode)

When billing is disabled (`BILLING_ENABLED=false`), `STANDALONE_ENTITLEMENTS` grants `manage_sso` to every organization. `ENABLE_ORGS=true` and `ORGS_SSO_ENABLED=true` are still required for the organization UI and SSO configuration tab.

### Billing Enabled

When billing is enabled, the organization must have the `manage_sso` entitlement. This requires proper configuration across multiple layers.

## See Also

- [SSO Configuration Guide](per-install-sso.md) - platform-level SSO setup and provider configuration
- [Issue #3849](https://github.com/onetimesecret/onetimesecret/issues/3849) - authenticated tenant-surface identity linking requirements; enabled by #4427
- [OmniAuth Tenant Resolution](../../apps/web/auth/config/hooks/omniauth_tenant.rb) - runtime credential injection
- [CustomDomain::SsoConfig Model](../../lib/onetime/models/custom_domain/sso_config.rb) - per-domain SSO storage
- [RequestBoundSAML](../../lib/onetime/sso_provider/request_bound_saml.rb) - the SAML strategy and its gates (#4450)
- [Billing Catalog Management](../../apps/web/billing/docs/catalog-api-design.md)
- [Entitlements System](../authorizations/membership-entitlements.md)
- [STANDALONE_ENTITLEMENTS](../../lib/onetime/models/features/with_entitlements.rb)

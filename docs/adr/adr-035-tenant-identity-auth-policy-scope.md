---
id: 035
status: accepted
decided: 2026-08-11
title: "ADR-035: Tenant Identity and Authentication-Policy Scope"
---

## Date

2026-08-11. Amended 2026-12-29 (#4981): membership in the domain's
organization decides which accounts may sign in on a custom domain. The
earlier text refused accounts by where they were created, which read literally
shut out owners and members who signed up on the canonical host. The amendment
also states that API keys are not tied to a host.

## Context

Split out of [ADR-024](adr-024-custom-domain-auth-override-resolution.md).
[ADR-034](adr-034-restrict-to-enforcement.md) governs *which
methods* work on a request host; this ADR governs *which accounts* may
authenticate on it — a separate axis.

An organization's owner usually signs up on the canonical host and adds the
custom domain afterwards. Members can come from either host. Where an account
was created therefore says nothing about whether it belongs on the domain.
Membership in the domain's organization does.

## Decision

The request host identifies the custom domain, and so the organization, that a
sign-in is for. It does not by itself entitle an account to sign in there.

### Accounts on a custom domain {#accounts-on-a-custom-domain}

- An account may sign in on a custom domain when it is an active member of the
  domain's organization with access to that domain. In code, that is an active
  `OrganizationMembership` for which `can_access_domain?` is true. The host the
  account was created on does not matter.
- Signing in through the domain's own SSO provider creates that membership.
- Someone with a pending invitation from that organization may sign in on the
  domain to accept it.
- Sign-up on a custom domain, where the owner enables it, makes the new account
  a member of the domain's organization.
- Neither SSO nor sign-up requires a verified email domain, meaning proof that
  the organization owns the domain part of the person's email address. For
  accounts that SSO creates, an organization can turn on such a rule for its
  domain, and an operator can turn it on for the whole install. Both settings
  are off by default. See
  [Verified email domains](../authentication/per-domain-sso.md#verified-email-domains).

### API keys {#api-keys-belong-to-the-account}

- An API key belongs to the account and works on any host the deployment
  serves. A custom domain's sign-in setting does not apply to it.
- Creating a secret on a custom domain still requires membership in the
  domain's organization.

A key identifies its account on every request and starts no session on the
domain, so the rule for signing in does not cover it.

### Account management and second factors {#account-management-and-second-factors}

Account-management operations (`SsoOnlyGating` and similar) are governed
by the owning org's auth policy, never re-keyed to the current request
host.

Second-factor completion ceremonies (e.g. `webauthn-auth`, `otp_auth`) are
account-scoped under this same rule: which second factor an account holds is
a property of the account, not a choice offered by the host, so
[ADR-034](adr-034-restrict-to-enforcement.md)'s host-restriction enforcement
does not gate them.

[ADR-034](adr-034-restrict-to-enforcement.md)'s request-host method
enforcement is an interim mitigation on the *method* axis; it does not
restrict which accounts can use those methods. The membership rule above is
the robust fix and lives in this ADR going forward.

## Implementation Notes

These notes describe the code on the date given. They are not part of the
decision.

### Known gaps (2026-12-29)

The code does not fully match the decision yet. These known gaps are tracked in
#4138 as implementation work, not as an open architectural question.

- An account that is not a member can still sign in on a custom domain that has
  sign-in turned on. The sign-in gates check the domain's settings, not
  membership.
- Sign-up on a custom domain does not join the organization. The account gets its
  own default workspace instead.

### What the code does (2026-12-29)

- **SSO:** a sign-in through the domain's own provider adds an account that is
  not yet a member of the organization. The membership covers that domain, or the
  whole organization when the domain's SSO settings grant it. A pending
  invitation for the address is used, with its own role and scope, unless there
  is reason to doubt the address.
- **Invitations:** accepting one needs a signed-in account whose email address
  matches the invited address.
- **API keys:** Basic authentication checks the key and whether the account is
  suspended. It does not read the domain's sign-in settings.
- **Bearer tokens:** the opt-in tokens for the v3 API also name an account and
  are not tied to a host. See
  [API bearer tokens](../authentication/api-bearer-tokens.md).
- **Creating secrets:** a request made as an account is refused when the secret
  is for a custom domain whose organization the account does not belong to, or
  when the account's membership is limited to a different domain. Anonymous
  creation follows the domain's homepage settings instead.

## References

- `apps/web/core/controllers/authentication.rb`, `registration.rb`
- `apps/web/auth/signin_gate.rb`
- `apps/web/auth/config/hooks/omniauth_tenant.rb`, `login.rb`
- `apps/web/auth/operations/join_domain_organization.rb`
- `lib/onetime/models/organization_membership.rb`
- `lib/onetime/application/auth_strategies/basic_auth_strategy.rb`
- [Domain permissions for secret creation](../specs/domain-permissions/domain-permissions.md)

---
id: "055"
status: accepted
title: "ADR-055: Membership decides who signs in on a custom domain"
---

## Status

Accepted. Supersedes
[ADR-035](adr-035-tenant-identity-auth-policy-scope.md).

## Date

2026-12-29

## Context

[ADR-034](adr-034-restrict-to-enforcement.md) governs *which methods* work on
a request host. *Which accounts* may sign in there is a separate question.

ADR-035 answered it by where an account was created: canonical-pool accounts
were not valid logins on a custom domain. Read literally, that shuts out the
people the domain belongs to. It also did not say whether API keys follow the
same rule.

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
- Signing in through the domain's own SSO provider creates that membership for
  an account that is not yet a member of the organization.
- Someone with an invitation from that organization may sign in on the domain to
  accept it. The invitation must be pending and not expired, and it must be for
  the account's email address.
- Sign-up on a custom domain, where the owner enables it, makes the new account
  a member of the domain's organization with access to that domain alone. Access
  to the organization's other domains is a separate decision of the
  organization. The account also keeps a workspace of its own, so that it still
  has one if the membership ends.
- Neither SSO nor sign-up requires a verified email domain, meaning proof that
  the organization owns the domain part of the person's email address. For
  accounts that SSO creates, an organization can turn on such a rule for its
  domain, and an operator can turn it on for the whole install. Both settings
  are off by default. See
  [Verified email domains](../authentication/per-domain-sso.md#verified-email-domains).

### API keys {#api-keys-belong-to-the-account}

- An API key belongs to the account and not to a host. Where a route accepts
  Basic authentication, the key works on any host the deployment serves. A custom
  domain's sign-in setting does not apply to it.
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
  own default workspace instead. A membership created without a domain scope
  covers the whole organization, so the change must set the scope to the domain.
- No operation gives a member whose membership is limited to one domain access to
  the whole organization. An owner has to remove the member and invite them
  again: an invitation to someone who is a member already is refused.
- `SsoOnlyGating` reads the restriction of the whole install
  (`AuthConfig#sso_only_enabled?`). It does not read a policy of the owning
  organization, and a domain's own `restrict_to` does not reach it.

### What the code does (2026-12-29)

- **SSO:** a sign-in through the domain's own provider adds an account that is
  not yet a member of the organization. The membership covers that domain, or the
  whole organization when the domain's SSO settings grant it. A pending
  invitation for the address is used, with its own role and scope, unless it has
  expired or there is reason to doubt the address. The account then joins as any
  other SSO member does, without the invitation's role and scope.
- **SSO and existing accounts:** the domain's SSO does not link an existing
  account by its email address. That sign-in is refused until the person
  connects the provider from their account. An account that is a member already
  keeps its membership as it is, so signing in does not add access for a member
  whose membership is limited to a sibling domain.
- **Invitations:** accepting one needs a signed-in account whose email address
  matches the invited address. An expired invitation is refused, although its
  status can still be pending.
- **API keys:** Basic authentication checks the key and whether the account is
  suspended. It does not read the domain's sign-in settings. When the install has
  accounts or the API turned off, a valid key is refused on every host.
- **Bearer tokens:** the opt-in tokens for the v3 API also name an account and
  are not tied to a host. See
  [API bearer tokens](../authentication/api-bearer-tokens.md).
- **Creating secrets:** a request made as an account is refused when the secret
  is for a custom domain whose organization the account does not belong to, or
  when the account's membership is limited to a different domain. Anonymous
  creation follows the domain's homepage settings instead.
- **What a session reaches:** a session on a custom domain reaches only the
  organization that owns the domain, also when the account belongs to others.
  API keys and bearer tokens are not limited.
- **Operations on the whole account:** on a custom domain these are available
  only to an account that was created on that domain: the API key, a new bearer
  token, an OAuth grant, the password, the email address, the second factor and
  recovery codes, removal of a passkey or a linked identity, account deletion and
  the default organization. Other people do these on the main site. This check
  reads the request host, in addition to the policy that
  [Account management](#account-management-and-second-factors) describes. The
  list of active sessions is not limited, so that a person can end a session from
  any host.
- **Passkeys:** a passkey registered on a custom domain signs in on that domain
  only. The server checks this, in addition to the browser. An account with no
  password that was not created on the domain registers passkeys on the main site.
- **Linked identities:** an OIDC or Entra identity is stored without the domain it
  was connected on, so it signs in wherever the same provider and issuer are
  accepted. On a custom domain, an identity that the main site accepts too, or a
  domain of another organization of the account, can be connected only to an
  account that was created on that domain. This is checked when the identity is
  connected, against the configurations of that moment.
- **Domains that move:** the domain that an account was created on is recorded by
  its identifier, which stays the same when the domain moves to a different
  organization.

## References

- `apps/web/core/controllers/authentication.rb`, `registration.rb`
- `apps/web/auth/signin_gate.rb`
- `apps/web/auth/config/hooks/omniauth_tenant.rb`, `login.rb`
- `lib/onetime/session/organization_scope.rb`
- `apps/web/auth/account_wide_routes.rb`
- `apps/web/auth/operations/join_domain_organization.rb`
- `lib/onetime/models/organization_membership.rb`
- `lib/onetime/application/auth_strategies/basic_auth_strategy.rb`
- [Domain permissions for secret creation](../specs/domain-permissions/domain-permissions.md)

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

### Linked SSO identities (2026-12-30)

[ADR-057](adr-057-linked-sso-identity-needs-membership.md) replaces a part of
[Accounts on a custom domain](#accounts-on-a-custom-domain): for a linked OIDC or
Entra identity of an account that was not created on the domain, SSO no longer
creates the membership, and an open invitation does not let the sign-in through.

### Sign-in check and sign-up join (2026-12-29)

The two gaps that #4138 tracked are closed. `Onetime::DomainSigninMembership`
applies the rule once the credential is accepted and before there is a session.
Full mode calls it from `before_login`, which every sign-in method goes through
(password, emailed link, passkey, SSO and the two link routes). Simple mode
calls it from `AuthenticateSession`. A sign-in on a canonical host is not read.

- **Refusal:** an account that is not a member gets status 403 with the reason
  `not_a_domain_member` in the body. A sign-in that is not a JSON request, such
  as an SSO callback, is sent to `/signin?auth_error=not_a_domain_member`.
  Simple mode answers with its usual status
  for a refused sign-in, 401, and the error type `not_a_domain_member`. The
  answer comes after the credential check, so it
  tells nobody else anything about the account. The account can still sign in on
  the canonical host. No role is exempt: an operator account that is not a member
  is refused too.
- **The domain's own SSO:** a sign-in that creates the account also creates the
  membership. An existing account that is not in the organization is let through
  only when it was created on the domain, or when the identity is a SAML one,
  which is stored with its domain. The join that follows creates the membership.
  Another account with a linked OIDC or Entra identity is refused with the code
  `sso_account_not_a_member`, because domains of different organizations can use
  one issuer. An open invitation does not change that: the person accepts it
  after another sign-in. An account that is in the organization already is
  checked like every other, because the join does nothing for it: a membership that is
  limited to a sibling domain does not pass. A platform provider used on a
  custom domain is checked like a password.
- **Invitations:** an account with a pending invitation that is not expired is
  let through, except with the linked identity described above, and the
  invitation stays pending until the person accepts it.
  The address of the account is not proved again here. The session gives no
  membership, and to accept needs the token from the invitation email.
- **Invitation sign-up:** `POST /api/invite/:token/signup` makes a session
  without `before_login`. On a custom domain it answers 404 unless the
  invitation is from the organization that owns the domain, and
  `GET /api/invite/:token` reports `signin_allowed: false` for it there.
- **Account verification:** the session that the verification link opens does
  not go through `before_login`. It reaches only the account routes under
  `/auth`, not the application, until the person signs in.
- **Sign-up on the domain:** the account becomes a member, with access to that
  domain alone, at its first sign-in and not when it is created. An address
  that nobody has verified is therefore never listed as a member. The join runs
  one time for an account (`Customer#domain_signup_joined_at`), so a member that
  an owner removed is not added again. The default organization of the account
  stays its own workspace. The join needs sign-up to be on for the domain at
  that sign-in: an owner who turned sign-up off does not get the accounts of
  the open period as members. An account that has an open invitation from the
  organization is not joined, so that the invitation, with its own role and
  scope, can be accepted.
- **Accounts from before this change:** an account with a recorded sign-up
  domain and the origin `domain_signup` is joined at its next sign-in on that
  domain. Full mode recorded the domain only from #4980, so older full-mode
  sign-ups cannot be told from other accounts. They are refused, and an owner
  can invite them.
- **Members without a membership record:** an account in the member set of the
  organization that has no `OrganizationMembership` record is let through, as
  `CustomDomain#accessible_by?` does, because the membership migration is not
  complete.
- **Sessions:** the rule is applied at sign-in. A session that is open on the
  domain when the membership ends continues until it expires or is ended.

### Known gaps (2026-12-29)

- An SSO sign-in is refused after rodauth-omniauth has saved the identity, and
  for a new address the account. The account is not a member and gets no
  session on the domain. It can sign in on the canonical host.
- The join after the domain's own SSO sign-in does not stop the sign-in when it
  fails. The account then has a session and no membership, as before this
  change.

- The join reads the organization that owns the domain at the sign-in. If a
  domain record moves to a different organization, an account that signed up
  on it before the move, and never signed in, joins the new organization.

- No operation gives a member whose membership is limited to one domain access to
  the whole organization. An owner has to remove the member and invite them
  again: an invitation to someone who is a member already is refused.
- `SsoOnlyGating` reads the restriction of the whole install
  (`AuthConfig#sso_only_enabled?`). It does not read a policy of the owning
  organization, and a domain's own `restrict_to` does not reach it.

### What the code does (2026-12-29)

- **SSO:** a sign-in through the domain's own provider adds an account that it
  creates, or that was created on the domain before, to the organization. The
  membership covers that domain, or the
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
- **Links in emails:** an email with a password-reset, sign-in, verification or
  unlock link names the custom domain, and links to it, only for a member whose account
  was created on that domain. Everyone else gets the link and the branding of the
  main site, because the key in the link is good for the whole account. The new
  sign-in alert has no key, so it names the custom domain for every member. With
  custom domains off, all of these name the main site. A sign-in link on the main
  site signs in there, so on a custom domain that accepts only sign-in links, a
  member whose account was not created there cannot sign in there.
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
- `lib/onetime/domain_signin_membership.rb`
- `apps/web/core/logic/authentication/authenticate_session.rb`
- [Domain permissions for secret creation](../specs/domain-permissions/domain-permissions.md)

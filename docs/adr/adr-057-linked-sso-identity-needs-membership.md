---
id: "057"
status: accepted
title: "ADR-057: A linked SSO identity needs membership on a custom domain"
---

## Status

Accepted. Supersedes parts of
[ADR-055](adr-055-membership-decides-custom-domain-sign-in.md). See
[What this supersedes](#what-this-supersedes).

## Date

2026-12-29

## Context

ADR-055 lets a sign-in through a custom domain's own SSO provider create the
membership for an account that is not a member yet.

An OIDC or Entra identity is stored with its provider and issuer, and not with
the domain it was connected on. Domains of different organizations can use the
same issuer. A matching identity on a custom domain therefore does not show that
the person connected it there, or wants to join the organization that owns the
domain.

## Decision

### Which linked identities sign in {#which-linked-identities-sign-in}

On a custom domain, the domain's own SSO accepts a linked OIDC or Entra identity
only when one of these is true:

- The account is an active member of the domain's organization with access to the
  domain.
- The account was created on that domain. If it is not a member, the sign-in
  makes it one.

Every other account is refused and told to ask for an invitation. The person
accepts the invitation after another sign-in.

The stored identities stay as they are. A SAML identity is stored with its
domain, so this rule does not apply to it. A sign-in that creates the account
makes it a member, as before.

## What this supersedes

In ADR-055, under
[Accounts on a custom domain](adr-055-membership-decides-custom-domain-sign-in.md#accounts-on-a-custom-domain),
for a linked OIDC or Entra identity of an account that was not created on the
domain:

- The domain's own SSO provider no longer creates the membership.
- An open invitation does not let this sign-in method through. The join would use
  the invitation without the person. Other sign-in methods still accept it.

## Trade-offs

- **We lose**: a person with an account from the main site, or from a domain of
  another organization, no longer joins by a click on the SSO button. Somebody
  has to invite them.
- **We gain**: an organization cannot make a person a member through a provider
  that it shares with others.
- **Alternative**: store OIDC and Entra identities with the domain, as SAML does.
  That needs a change to each stored identity, and some of them match no domain
  or more than one.

## Related

- [ADR-055: Membership decides who signs in on a custom domain](adr-055-membership-decides-custom-domain-sign-in.md)
- [Per-domain SSO](../authentication/per-domain-sso.md#linked-identities-of-non-members)

Security
--------

- A linked OIDC or Entra identity signs in on a custom domain only when its
  account is an active member of the organization that owns the domain, or was
  created on that domain. Before this change, the sign-in made any account with
  a matching identity a member of the organization. A refused sign-in changes
  nothing on the account, and the page asks the person to get an invitation.
  The person accepts the invitation after another sign-in, for example on the
  main site.
  This affects people who use one identity provider for custom domains of more
  than one organization. SAML and SSO on the main site do not change. There is
  no setting and no migration. (!5532)

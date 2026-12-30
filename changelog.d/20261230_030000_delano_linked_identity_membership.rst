Security
--------

- **Review the members of organizations that use their own SSO provider.** A
  linked OIDC or Entra identity signs in on a custom domain only when its
  account is an active member of the organization that owns the domain, or was
  created on that domain. Before this change, the sign-in made any account with
  a matching identity a member of the organization. Accounts that joined this
  way stay members after the upgrade. An owner can find them on the Members page
  by the source ``sso`` and remove the ones that do not belong there.
  The change affects accounts that were created on the main site or on another
  custom domain and use the same provider, also on an install with one
  organization. An administrator must invite them. The person accepts the
  invitation after another sign-in, for example on the main site, and can then
  use SSO on the domain. A refused sign-in changes nothing on the account.
  SAML and SSO on the main site do not change. There is no setting and no
  migration. (!5532)

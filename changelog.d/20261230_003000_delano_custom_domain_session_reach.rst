Security
--------

- A session on a custom domain now reaches only the organization that owns the
  domain. Before, it reached every organization that the account belongs to:
  their members, domains, billing and recent secrets. The workspace switcher on
  a custom domain now shows one organization. Sign in on the main site to work
  in the others. Sessions on the main site and API keys are not changed. (!5530)

- On a custom domain, changes to the whole account now work only for an account
  that was created on that domain: the API key, bearer tokens, password, email,
  two-factor authentication, recovery codes, removal of a passkey or a linked
  identity, account deletion and the default organization. Everyone else does
  these on the main site. (!5530)

- A passkey registered on a custom domain now signs in on that domain only. An
  account with no password adds passkeys on the main site, unless it was created
  on that domain. (!5530)

- A custom domain can use the same OIDC or Entra provider as the main site, or as
  a domain of another organization that the person belongs to. In that case the
  person can no longer connect the provider to an existing account on the custom
  domain. Accounts that were created on the domain are not affected. (!5530)

- On a custom domain it is no longer possible to create an organization, or to
  accept an invitation from an organization that does not own the domain. (!5530)

- On an install that is an OAuth provider, a session on a custom domain can
  authorize an application only for an account that was created on that domain. (!5530)

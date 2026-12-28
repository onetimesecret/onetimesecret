Security
--------

- A first SSO sign-in through a custom domain's provider now always gets an
  identity row of its own. Before, when it created an account, it could
  attach itself to a row that was stored without an issuer (before v0.26.2)
  and belongs to another account, if that row had the same provider name and
  user id. Later sign-ins of that person then opened the other account.
  Concerns installs in full mode with SSO on custom domains and with rows
  from before v0.26.2 that still have no issuer. ``bin/ots sso`` prints how
  many rows have no issuer; its count includes GitHub, GitLab and Google
  rows, which never have one. The upgrade does not change a row that got an
  issuer this way before: sign-ins with it keep opening the other account
  until an operator sets the row's ``account_id`` to the account of the
  person who signs in with it. Sign-ins through the install's own provider
  still add the issuer to an old row. (!5417)

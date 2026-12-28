Security
--------

- A first SSO sign-in through a custom domain's provider now always gets an
  identity row of its own. Before, when it created an account, it could
  attach itself to a row that was stored without an issuer (before v0.26.2)
  and belongs to another account, if that row had the same provider name and
  user id. Later sign-ins of that person then opened the other account.
  Concerns installs in full mode with SSO on custom domains and with rows
  that still have no issuer; ``bin/ots sso`` prints how many there are. Rows
  that got an issuer this way before the upgrade are not changed. Sign-ins
  through the install's own provider still add the issuer to such a row.
  (!5417)

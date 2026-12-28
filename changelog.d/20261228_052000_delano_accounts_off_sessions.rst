Security
--------

- With ``AUTH_ENABLED=false``, a session from before accounts were turned off
  now counts as signed out everywhere. Before, an administrator who was
  already signed in kept access to the admin API until the session expired,
  and secrets created through the v3 guest routes still belonged to the
  signed-in customer. An administrator who was impersonating a customer could
  not create or open secrets for up to 30 minutes. Concerns installs that
  turned accounts off while people were signed in. The sessions are not ended:
  they work again, within their normal lifetime, if accounts are turned back
  on. To end them for good, run ``bin/ots session revoke-all EMAIL --force``
  for each account or set a new ``SESSION_SECRET``. (!5430)

Security
--------

- The time limit of an admin session (``ADMIN_SESSION_ABSOLUTE_TIMEOUT``, 12 hours
  after sign-in by default) now also applies to what the site operator role
  allows outside the admin console. Past the limit, a signed-in operator has in
  each organization only what their own membership role and its plan give them,
  and nothing in an organization of which they are not a member. A running
  impersonation ends, an entitlement preview is not applied, and the account
  cannot make a new API key or bearer token. The operator stays signed in. The
  password form in the console, or a new sign-in, restores the role. An operator
  without a password signs in again, and cannot add a password or a passkey before
  that. Existing API keys keep working. (!5583)

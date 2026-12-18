Fixed
-----

- An email address now gets at most one account verification email per hour,
  whichever path sends it (sign-up, duplicate sign-up, resend, unverified
  sign-in, password reset for a pending account) and however many accounts
  were opened for it. Before, each account had its own five-minute resend
  limit, so an address someone else typed in could keep receiving the email.
  Requests answer the same whether or not an email went out. The window is
  set by ``site.authentication.unverified_signups.verification_email_window``
  (``AUTH_VERIFICATION_EMAIL_WINDOW``, default 3600 seconds).

- A new account that never verifies its email address now expires from
  Redis/Valkey after ``site.authentication.unverified_signups.account_ttl``
  (``AUTH_UNVERIFIED_ACCOUNT_TTL``, default 7 days; 0 turns it off).
  Verifying the address removes the expiry. In full auth mode the SQL account
  row stays, so a later sign-up or resend for an expired address returns an
  error until that row is removed.

.. A new scriv changelog fragment.

Security
--------

- In full authentication mode, the simple-mode sign-in, sign-up and password
  reset handlers that the core application registers under ``/auth``
  (``POST /auth/login``, ``/auth/create-account``,
  ``/auth/reset-password-request``, ``/auth/reset-password`` and
  ``/auth/reset-password/:key``) now answer ``404 Not Found``, and the
  simple-mode password reset logic refuses as well. Rodauth still serves the
  full-mode sign-in, sign-up and reset routes. Before, a request path that did
  not match the ``/auth`` mount as sent but resolved to one of these paths
  after decoding reached the core handlers. They checked and wrote the
  password stored in Redis, outside full mode's second factor, lockout and
  session revocation. Logout and simple mode are unchanged.

- The server now answers ``400 Bad Request`` when a normalized form of a
  request path belongs to a different mounted application than the path as
  sent. The normalizations are those the applications apply before routing:
  decoding ``%2f``, ``%2e``, ``%5c`` and other percent-escapes, dropping NUL
  bytes and invalid UTF-8, folding backslashes and resolving ``.`` and ``..``
  segments. Encoded characters that stay inside one application's paths are
  unaffected. A path longer than 4096 bytes, or one whose decoded forms keep
  changing or grow far beyond its own size, is also answered ``400``.

- In full authentication mode, a signed-in session without a Rodauth account
  (``account_id``) is now refused. Only the simple-mode sign-in writes such a
  session: before an install switched to full mode, or through the handlers
  above. Users who signed in under simple mode sign in again once after the
  install switches to full mode.

- CSRF exemptions (SSO routes, the email login link, anonymous API requests,
  the billing webhook and the OAuth provider endpoints) now apply only when
  every normalized form of the path qualifies. Before, ``/auth/sso/../login``
  skipped the CSRF check and was routed as ``/auth/login``.

- The private-address restriction on ``/health``, the colonel host and
  network allowlists, and the read-only restriction on an impersonating
  session now apply to every normalized form of the path. Before,
  ``/x/../health/advanced`` and ``/x/../colonel`` passed those checks and were
  then routed to the restricted handlers, and an impersonating operator could
  reach a blocked route, for example ``/billing/./portal``, which opens a
  billing portal session for the customer.

.. A new scriv changelog fragment.

Security
--------

- In full authentication mode, the simple-mode sign-in, sign-up and
  password-reset handlers now answer ``404 Not Found``: ``POST /auth/login``,
  ``/auth/create-account``, ``/auth/reset-password-request``,
  ``/auth/reset-password`` and ``/auth/reset-password/:key``. Before, a
  request path that did not match the ``/auth`` mount but resolved to one of
  these routes after decoding could reach them. They checked and wrote the
  account password stored in Redis, which full mode's password change,
  lockout and session revocation do not touch. Logout and simple mode are
  unchanged.

- The server now answers ``400 Bad Request`` when the decoded form of a
  request path (``%2f``, ``%2e``, ``%5c``, backslashes, ``.`` and ``..``
  segments, other percent-escapes) belongs to a different mounted
  application than the path as sent. Encoded characters that stay inside one
  application's paths are unaffected.

.. A new scriv changelog fragment.

Security
--------

- In full authentication mode, Rodauth continues to serve ``POST /auth/login``,
  ``/auth/create-account``, ``/auth/reset-password-request``,
  ``/auth/reset-password`` and ``/auth/reset-password/:key``. The simple-mode
  handlers that the core application registers for the same paths now answer
  ``404 Not Found`` if a request reaches them. Before, a request path that did
  not match the ``/auth`` mount but resolved to one of these paths after
  decoding reached the core handlers. They checked and wrote the account
  password stored in Redis, which full mode's password change, lockout and
  session revocation do not touch. Logout and simple mode are unchanged.

- The server now answers ``400 Bad Request`` when the decoded form of a
  request path (``%2f``, ``%2e``, ``%5c``, backslashes, ``.`` and ``..``
  segments, other percent-escapes) belongs to a different mounted
  application than the path as sent. Encoded characters that stay inside one
  application's paths are unaffected.

- The simple-mode password reset logic now refuses in full authentication
  mode with the same ``404 Not Found``, in addition to the controller check.
  It no longer writes the Redis password if another caller reaches it.

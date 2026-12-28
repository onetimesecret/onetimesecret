Security
--------

- A slow mail server no longer keeps other people from signing in while it
  answers a request for a password reset, unlock, sign-in or repeated
  verification link. Concerns installs in full authentication mode with SQLite
  as the auth database that send email without the job queue. (!5445)

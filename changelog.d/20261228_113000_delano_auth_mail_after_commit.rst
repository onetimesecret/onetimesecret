Security
--------

- A slow mail server no longer keeps other people from signing in while it
  answers requests for a sign-up, password reset, unlock, sign-in or repeated
  verification link. Concerns installs in full authentication mode that send
  email without the job queue. With SQLite as the auth database, one slow answer
  was enough. (!5445)

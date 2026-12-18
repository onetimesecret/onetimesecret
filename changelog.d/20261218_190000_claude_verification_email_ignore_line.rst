Changed
-------

- The English account verification email now says "If you didn't sign up,
  you can ignore this email. No action is needed." It no longer reads as an
  order to ignore it.

Documentation
-------------

- The 0.27.0 notes on ``AUTH_UNVERIFIED_ACCOUNT_TTL`` now say that in full
  auth mode a sign-up or resend for an expired address can fail until the
  SQL account row and the Redis/Valkey email index entry are cleaned up
  together. They said removing the SQL row was enough. (#4970)

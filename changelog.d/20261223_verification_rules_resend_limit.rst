Security
--------

- Requests for a new verification email are now limited per client IP address
  (10 an hour) and per submitted address (30 an hour), in both auth modes,
  before the address is looked up. The page answers the same for an address
  that has an account and one that does not, but one client could try any
  number of addresses and compare how long each answer took. A request over the
  limit gets a 429 answer, which depends only on the client and the submitted
  address. The limit has its own counters: it does not use up the allowance for
  password resets. Behind a reverse proxy, set ``TRUSTED_PROXY_ENABLED=true``;
  without it, all visitors share one allowance. New settings:
  ``VERIFICATION_RESEND_RATE_LIMIT_ENABLED``,
  ``VERIFICATION_RESEND_RATE_LIMIT_MAX_PER_IP``,
  ``VERIFICATION_RESEND_RATE_LIMIT_MAX_PER_EMAIL``,
  ``VERIFICATION_RESEND_RATE_LIMIT_WINDOW`` and
  ``VERIFICATION_RESEND_RATE_LIMIT_LOCKOUT``. (!5228)

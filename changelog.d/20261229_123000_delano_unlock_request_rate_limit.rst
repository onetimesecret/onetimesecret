Security
--------

- In full authentication mode, requests for an account unlock email are limited
  to 10 per hour for each client network and 30 per hour for each submitted
  address. Before, there was a limit only on the emails to one account, so one
  client could have unlock emails sent to many accounts. A request over the
  limit gets a 429 response for one hour. The new
  ``UNLOCK_ACCOUNT_REQUEST_RATE_LIMIT_*`` variables change the limits or turn
  them off. (!5500)

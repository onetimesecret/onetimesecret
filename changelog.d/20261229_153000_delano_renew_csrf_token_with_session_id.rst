Security
--------

- When a session gets a new ID, it now also gets a new CSRF token. This applies
  to a password change, two-factor sign-in and setup, re-authentication, the
  admin step-up and sign-up from an invitation. Before, a token from the earlier
  session ID continued to work. If another tab is open, or another request is
  in progress, at that moment, the next change can fail one time with a "403"
  error. The second attempt works. (!5505)

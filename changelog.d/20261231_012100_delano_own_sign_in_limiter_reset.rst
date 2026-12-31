Security
--------

- A site operator (colonel) can no longer clear the sign-in rate limiter of
  their own account through the admin API. The limiter protects the password
  that the admin console asks for again before a sensitive action. The API
  already refused this for the operator's own admin rate limiters. Another
  operator can still clear it, ``bin/ots ratelimit keys login <email>`` prints
  the commands for a clear from the server (add ``:<masked IP>`` to the address
  for the lockout of one client), and the sign-in limiters of all other accounts
  can be cleared as before. (!5584)

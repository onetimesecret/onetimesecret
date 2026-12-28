Security
--------

- Full authentication mode on PostgreSQL: when the database server is in UTC, the
  pause between two password reset, unlock or sign-in link emails, and the end of
  an account lockout, no longer depend on the time zone of the application's
  host. On a host in another zone, the pause was skipped or lasted for hours, and
  a lockout ended early or late. On such a host, stop the old version before you
  start the new one, and keep the host's zone the same. A database server that is
  not in UTC is not changed: the application logs a warning when its zone differs
  from the host's. To end that difference, stop the application, run ``UPDATE
  account_otp_keys SET last_use = LOCALTIMESTAMP`` on the auth database as the
  application's user, and start the application with the server's zone in ``TZ``.
  (!5443)

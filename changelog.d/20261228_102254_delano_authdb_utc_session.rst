Security
--------

- Full authentication mode on PostgreSQL: when the database server is in UTC, the
  pause between two password reset, unlock or sign-in link emails, and the end of
  an account lockout, no longer depend on the time zone of the application's
  host. On a host in another zone, the pause was skipped or lasted for hours, and
  a lockout ended early or late. A database server that is not in UTC is not
  changed: the application logs a warning when its zone differs from the host's,
  and starting the application with the server's zone in ``TZ`` ends the
  difference. (!5443)

Security
--------

- Full authentication mode on PostgreSQL: the pause between two password reset,
  unlock or sign-in link emails, and the end of an account lockout, no longer
  depend on the time zones of the web server and the database server. Where the
  two differed, the pause was skipped or lasted for hours, and a lockout ended
  early or late. Auth database sessions now always use UTC. If ``SHOW timezone``
  on that database gives a zone other than UTC, times stored before the upgrade
  are read off by that zone's offset once: delete outstanding sign-in link and
  password reset keys when you upgrade. (!5443)

Security
--------

- A statement that fails on the auth database is now logged without its values,
  which can be credentials such as recovery codes, or email addresses. The
  database's error message no longer repeats the statement, the conflicting key
  or the row. Concerns installs in full authentication mode. After the upgrade,
  check the application logs that you keep or forward, and Sentry if you use it,
  for older auth database errors and SQL statements, and delete them.
  PostgreSQL's own server log is not affected by this change: by default it
  still records failed statements with their values. (!5440)

Changed
-------

- The SQL log of the auth database (``Sequel`` at trace level) has ``?`` in place
  of each value. (!5440)

Security
--------

- A statement that fails on the auth database is now logged without its values,
  which can be credentials such as recovery codes, or email addresses. The
  database's error message no longer repeats them either. Concerns installs in
  full authentication mode. After the upgrade, check the application logs that
  you keep or forward for older error lines with SQL statements in them, and
  delete those lines. (!5440)

Changed
-------

- The SQL log of the auth database (``Sequel`` at trace level) has ``?`` in place
  of each value. (!5440)

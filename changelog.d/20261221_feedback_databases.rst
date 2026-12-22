Fixed
-----

- The optional feedback cleanup migration now counts messages once
  and removes feedback only from the configured Valkey database.
  It leaves matching keys in other databases untouched.

Fixed
-----

- With the custom domains feature on, an install whose own host is
  ``localhost``, an IP address, or a special-use name such as
  ``onetime.test`` or ``ots.internal`` now treats that host as its own.
  Sign-in and sign-up follow the install's settings there instead of being
  closed. Hosts nobody configured are still refused. See ADR-054.

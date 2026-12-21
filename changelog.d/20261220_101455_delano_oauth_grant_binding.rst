Fixed
-----

- UserInfo now checks the specific OAuth grant and scopes that issued
  each bearer token. Older JWT access tokens without a ``grant_id`` are
  rejected. Clients can refresh or sign in again.

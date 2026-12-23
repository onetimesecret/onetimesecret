Changed
-------

- Upgrading from 0.27.0 with OAuth clients in use: the UserInfo endpoint
  (``/auth/userinfo``) answers 401 to a JWT access token issued before the
  upgrade, because that token has no ``grant_id``. An access token lasts
  60 minutes, so this ends within an hour of the upgrade, sooner for a
  client that refreshes its token or signs the user in again. During a
  rolling deploy, a token issued by a node still on 0.27.0 is refused by
  an upgraded node in the same way.

Fixed
-----

- UserInfo now checks the specific OAuth grant and scopes that issued
  each bearer token.

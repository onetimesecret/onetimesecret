.. A new scriv changelog fragment.

Security
--------

- Upgraded oauth2 to 2.1.0, which fixes GHSA-h4fh-g8xf-8255, and added a
  Gemfile floor of ~> 2.1. oauth2 is a dependency of the OmniAuth OAuth2
  strategies. From 2.1.0 the gem refuses to follow a redirect to another
  origin during a token request, where earlier versions sent the
  Authorization header and client credentials along. A redirect that only
  changes scheme or port (for example ``http://`` to ``https://``) counts as
  another origin, so an SSO provider whose token endpoint redirects that way
  now fails the token exchange with ``cross_origin_redirect_blocked``.
- Upgraded webauthn to 3.4.5, which fixes GHSA-97v8-p42x-qfhv and
  GHSA-g35w-vq7x-8qcv, and held it at ~> 3.4.5. cbor moves to 0.6.2.2 and
  cose to 1.4.0 with it.
- Passkey re-authentication (``/auth/reauth``) now checks the assertion's
  origin by exact match. It passed the expected origin to the webauthn gem
  as a String, which the gem compares as a substring; the webauthn 3.4.5
  fix does not cover that call.

Fixed
-----

- Signing in to another application with a Onetime Secret account works when you
  are signed out. Before, ``/auth/authorize`` sent you to ``/login``, a page that
  does not exist. Now you go to the sign-in page and then back to the consent
  page. This affects only servers with ``AUTH_OAUTH_ENABLED=true``.
  (!5301)

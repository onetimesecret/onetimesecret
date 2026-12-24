Security
--------

- The OAuth authorize page (``/auth/authorize``) now checks the client and its
  redirect URI before anything else. Before, some invalid requests, such as one
  with ``prompt=none``, sent the browser to an address that no client had
  registered. This affects only servers with ``AUTH_OAUTH_ENABLED=true``.
  (!5281)

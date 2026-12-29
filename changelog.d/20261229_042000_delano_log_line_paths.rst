Security
--------

- The request path in log lines no longer shows the key of a secret, receipt
  or invitation link, or the token of a link that connects an SSO identity to
  an account. These lines still wrote the path as it came in: the ``Auth``
  logger, unhandled errors on web pages, and debug lines of the identity check
  and API v1. They now show ``[REDACTED]`` in place of the key. (!5481)

- When error reporting is on, debug lines name a reported error by its event
  id. Before, they printed the whole report, with the request in it. (!5481)

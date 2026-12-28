Security
--------

- With frontend diagnostics on, the performance events that the browser sends to
  Sentry no longer contain identifiers from the address of the page. The route
  and query parameters of a page load or navigation were attached to the event
  as they were, although its URL was redacted. Route parameters now show
  ``[REDACTED]``, so a Sentry search on ``params.*`` or
  ``url.path.parameter.*`` finds no values. Events that Sentry already stored do
  not change; delete them there if you do not want to wait for the retention
  period. (!5471)

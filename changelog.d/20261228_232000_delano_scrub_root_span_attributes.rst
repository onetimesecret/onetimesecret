Security
--------

- With frontend diagnostics on, the browser sends a sample of page loads and
  navigations to Sentry as performance events. Two parts of such an event had
  the address of the page as it was: the route and query parameters attached to
  it, and the names of the page load steps. They are now redacted like the
  event's URL. Route parameters always show ``[REDACTED]``, so a Sentry search
  on ``params.*`` or ``url.path.parameter.*`` finds no values. Events that
  Sentry already stored do not change; delete them there if you do not want to
  wait for the retention period. (!5471)

Security
--------

- With diagnostics on, errors and performance events go to Sentry with the
  tokens in links redacted. This missed an address that has another path in its
  query with encoded slashes, as in the sign-in link on the invitation page. It
  also missed the pages that connect an SSO identity to an account. The browser
  and the server now redact both. Events that Sentry already stored do not
  change; delete them there if you do not want to wait for the retention
  period. (!5487)

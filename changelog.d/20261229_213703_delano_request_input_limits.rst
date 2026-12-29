Security
--------

- Added defensive request-size limits. The V2 and V3 secret API now bounds the
  number of recipient entries it examines (up to 10) when creating a secret; a request
  whose only usable address falls beyond the bound is rejected with a recipient
  validation error rather than creating a secret with no recipient. A new
  app-wide maximum request body size is enforced with a 413
  (``site.middleware.max_request_bytes``, a positive byte count that defaults to
  a value derived from the configured secret size). The bundled Caddyfile
  example also raises its request header limit to 64 KiB for SSO. Ordinary
  requests are unaffected. (!5520)

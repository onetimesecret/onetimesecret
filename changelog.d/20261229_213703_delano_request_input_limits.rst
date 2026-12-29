Security
--------

- Added defensive request-size limits: a configurable maximum request body
  size (``site.middleware.max_request_bytes``, defaulting to a value derived
  from the configured secret size) and a bound on the number of recipient
  entries accepted when creating a secret. Ordinary requests are unaffected.
  (!XXXX)

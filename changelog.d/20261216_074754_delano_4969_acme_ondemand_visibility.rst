Fixed
-----

- ``bin/ots domains info`` shows the current certificate issuance failure
  (reason, attempts, issuers and the CA's error), and ``bin/ots domains
  verify`` reports SSL as failed with that reason instead of unknown, in
  human output, ``--json`` (``ssl_issuance_failed``) and ``--all``. When the
  record cannot be read, both commands say so instead of reporting none.
  (#4969)
- ``bin/ots domains verify`` no longer opens a TLS handshake to a Caddy
  on-demand domain whose issuance has a current failure, since the handshake
  starts a new ACME order that counts toward the CA's failed-validation
  limit. ``--probe-tls`` runs the check anyway. (#4969)
- Certificate failure counts leave out the retries CertMagic sends to the
  Let's Encrypt staging CA after a production failure, which doubled the
  count. (#4969)
- The ACME permission endpoint logs each refused name with the reason
  (unknown, no_organization, unverified, no_challenge, not_resolving or
  error with the exception class) at warning level. In each process and
  minute a name is written once for each reason, and at most 20 lines are
  written for ``unknown`` names and 20 for the other reasons together,
  with a count of the rest, so one busy name or a scan of random names
  does not use up the lines for refused custom domains. A datastore error
  no longer writes an error line per request. (#4969)

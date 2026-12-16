Fixed
-----

- ``bin/ots domains info`` shows the current certificate issuance failure
  (reason, attempts, issuers and the CA's error), and ``bin/ots domains
  verify`` reports SSL as failed with that reason instead of unknown. (#4969)
- ``bin/ots domains verify`` no longer opens a TLS handshake to a Caddy
  on-demand domain whose issuance has a current failure, since the handshake
  starts a new ACME order that counts toward the CA's failed-validation
  limit. ``--probe-tls`` runs the check anyway. (#4969)
- Certificate failure counts leave out the retries CertMagic sends to the
  Let's Encrypt staging CA after a production failure, which doubled the
  count. (#4969)
- The ACME permission endpoint logs each refused name with the reason
  (unknown, no_organization, unverified, no_challenge, not_resolving or
  error) at warning level, at most 20 lines a minute per process with a
  count of the rest. (#4969)

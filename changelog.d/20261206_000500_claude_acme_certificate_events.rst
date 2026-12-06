.. A new scriv changelog fragment.

Added
-----

- Certificate issuance failures now reach the dashboard and the colonel
  console. Caddy emits ``cert_failed`` and ``cert_obtained`` events; with the
  ``ots_cert_report`` events handler in the edge Caddy build they are
  forwarded to the new internal endpoint ``POST /api/internal/acme/events``, behind the same direct local
  call gate as the permission endpoint. The app records the last failure on
  the domain (time, the error Caddy reported, the issuers tried, whether it
  was a renewal, and the number of failed attempts since the last success)
  and logs it. A verified domain still waiting for its first certificate
  reads "Certificate failed" instead of "Certificate pending" once an
  attempt has failed. The domain page shows a reason category (CAA, rate
  limit, rejected name, DNS, validation, other) with a hint; the colonel
  domain detail shows the raw error for support. The failure clears on a
  later ``cert_obtained`` event or when the TLS probe sees a certificate
  issued after it, so a failed renewal stays visible while the old
  certificate is still served. ``etc/examples/Caddyfile-example`` and the
  ACME README show the ``events`` block.

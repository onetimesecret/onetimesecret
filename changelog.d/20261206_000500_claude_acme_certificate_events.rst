.. A new scriv changelog fragment.

Added
-----

- Certificate issuance failures now reach the dashboard and the colonel
  console. Caddy emits ``cert_failed`` and ``cert_obtained`` events; with the
  caddy-events-exec plugin the edge forwards them to the new internal
  endpoint ``POST /api/internal/acme/events``, behind the same direct local
  call gate as the permission endpoint. The app records the last failure on
  the domain (time, the error Caddy reported, whether it was a renewal, and
  the number of failed attempts since the last success) and logs it. A
  verified domain still waiting for its first certificate reads
  "Certificate failed" instead of "Certificate pending" once an attempt has
  failed, and the domain page and the colonel domain detail show the reason.
  The failure clears on the next ``cert_obtained`` event or when the TLS
  probe sees a valid certificate. ``etc/examples/Caddyfile-example`` and the
  ACME README show the ``events`` block.

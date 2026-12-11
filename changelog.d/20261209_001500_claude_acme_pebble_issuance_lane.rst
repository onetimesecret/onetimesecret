.. A new scriv changelog fragment.

Added
-----

- ``bin/acme-pebble`` tests real certificate issuance end to end: an
  ots-caddy build with on-demand TLS and the ``ots_cert_report`` events
  handler, Pebble as the ACME CA, the app's permission endpoint and
  ``POST /api/internal/acme/events``, all on loopback. It covers a
  certificate issued and recorded, a name the CA rejects, a challenge that
  cannot be answered, recovery after a failure, and names the app refuses.
  It writes only to the Valkey it starts, and refuses to run when the
  checkout's configuration points elsewhere. A GitLab job (``acme-pebble``)
  runs it, with the endpoint mounted and with the standalone runner, on
  changes to the ACME endpoint, the certificate records, or the middleware
  they pass through.

Fixed
-----

- The standalone ACME runner (``apps/internal/acme/config.ru``) boots again
  and serves ``/api/internal/acme/ask`` and ``/api/internal/acme/events``,
  the URLs its README documents. It failed to start because the application
  did not load the middleware it is built with, and at the root path the
  CSRF check refused every ``POST /events``, so certificate events were
  lost. The endpoint mounted in the main process, which the hosted edge
  uses, was not affected.

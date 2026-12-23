Changed
-------

- Upgrading from 0.26 with the custom domains feature on: check ``HOST``
  as well as ``DEFAULT_DOMAIN`` before you deploy. Since 0.27.0 the app
  refuses to start when either is not a usable host. Releases before
  0.27.0 skipped an unusable ``HOST`` beside a good ``DEFAULT_DOMAIN``,
  with an error in the log, and served the ``DEFAULT_DOMAIN`` host, so an
  install that works on 0.26 can fail to start. Examples are ``app:3000``
  (a bare service name), ``ots.lan:3000`` and
  ``localhost.localdomain:3000``. The boot error names ``HOST``. Set it to
  a public domain, ``localhost``, an IP address, or a name under
  ``.localhost``, ``.test``, ``.example``, ``.local``, ``.home.arpa`` or
  ``.internal``, or set ``DOMAINS_ENABLED=false``. See ADR-054.

- The ACME permission endpoint writes a refused name to the warning log
  once a minute in each process, instead of once per request, and counts
  names that are no custom domain (``unknown``) against their own limit of
  20 lines. One busy name or a scan of random names no longer uses up the
  lines for refused custom domains.

Fixed
-----

- A Stripe API key left at a placeholder (``nostripekey``, ``CHANGEME``)
  is treated as no key everywhere. Before, the boot check warned that
  checkout was unavailable, and then the billing worker, the catalog jobs
  and plan lookups sent the placeholder to Stripe as the API key and got
  authentication errors. The boot banner no longer lists a placeholder as
  a live Stripe key.

Security
--------

- With the custom domains feature on and ``HOST`` or ``DEFAULT_DOMAIN`` set
  to ``localhost`` or an IP address, a request whose ``X-Forwarded-Host``
  the app refused (a value from a trusted proxy with an ``@`` in it) was
  classified by its ``Host`` header and served as the canonical host. It
  is no longer read from ``Host`` and is not served as a configured host.
  A proxy that sends a bare host or ``host:port`` is unaffected.

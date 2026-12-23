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

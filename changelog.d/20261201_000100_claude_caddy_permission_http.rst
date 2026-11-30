.. A new scriv changelog fragment.

Documentation
-------------

- The example Caddyfile and the ACME endpoint README use Caddy's
  ``permission http <url>`` for on-demand TLS instead of the deprecated
  ``ask <url>``. Both build the same permission module, so existing configs
  behave the same. The README no longer says the ACME app has no standalone
  ``config.ru``.

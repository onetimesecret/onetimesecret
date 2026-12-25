Changed
-------

- **Before you upgrade, look for** ``API_ENABLED=false`` **in your settings.**
  The setting now does what its description says: the server answers 404 to all
  requests under ``/api``, with any method and any credential. The web UI uses
  the same API, so visitors and signed-in users can no longer create or open
  secrets in the browser, and account settings and the colonel console are off
  too. Remove the setting to keep the web UI in use. Sign-in and sign-out,
  static pages, ``/health``, billing webhooks and the internal ACME endpoint
  stay available. An uptime monitor on ``/api/v2/status`` gets 404. (!5310)

- While ``API_ENABLED=false``, the web UI shows an unavailable notice in place
  of each page that needs the API. A person who follows a secret link sees that
  the secret was not opened. (!5310)

Fixed
-----

- ``API_ENABLED=false`` turns the API off. Before, it hid the API key settings
  only, and all API requests continued to work. (!5310)

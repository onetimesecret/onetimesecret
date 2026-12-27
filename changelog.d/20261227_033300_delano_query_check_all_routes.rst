Security
--------

- A request whose query string cannot be parsed, for example a link with
  a stray ``%`` at the end, now gets a ``400`` answer on every route.
  Before, only ``/api/v2``, ``/api/v3`` and ``/api/incoming`` answered
  that way. On the other routes the request failed with an empty ``500``
  and the web server wrote the full request line to its error log. That
  line could contain a password reset or verification key, or API v1
  parameters sent in the query string. A ``POST`` with no
  ``Content-Type`` and a body that cannot be parsed as form data failed
  in the same way, and now gets a ``400`` on every route too. On
  ``/api/v2``, ``/api/v3`` and ``/api/incoming``, some form bodies with
  a ``Content-Type`` also gave a ``500``, and now get a ``400``. (!5410)

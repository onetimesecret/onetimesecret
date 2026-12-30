Security
--------

- The identifier in a link is now cut from logged paths in more cases: on the
  admin pages for a single secret, and when the route name in the path is in
  upper case or percent-encoded. This applies to the request log, to
  ``bin/logship`` and to the example Caddyfile. In the example, a logged path
  now also ends at its first percent sign or backslash. Installs with a
  Caddyfile of their own that is based on the example keep the earlier filter
  until it is copied over. (!5447)

- The log lines for admin requests that the host or network allowlist refuses no
  longer contain the identifier of a secret. (!5447)

Fixed
-----

- ``bin/logship`` in ``json`` mode keeps a request log line valid JSON when it
  cuts an identifier at the end of a path. (!5447)

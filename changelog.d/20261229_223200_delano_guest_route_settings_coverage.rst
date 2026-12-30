Security
--------

- Two request forms let a caller without credentials (a guest) pass a guest
  route setting (``site.interface.api.guest_routes``) that was off. ``GET
  .../secret/:identifier`` with ``continue=true`` revealed a secret while
  ``reveal`` was off, and ``POST .../secret/:identifier/reveal`` without
  ``continue`` showed the secret view while ``show`` was off. On the V2 and
  V3 routes, these requests now need the two settings, and get ``403`` with
  the ``GUEST_..._DISABLED`` code of the setting that is off. ``PATCH
  /api/v2/receipt/:identifier`` gives a guest the same ``403`` while
  ``receipt`` is off; a guest could not update a receipt before, and cannot
  now. A request with credentials that the route reads does not change, and
  nothing changes while the settings are on, which is the default. (!5574)

- The secret status routes (``GET .../secret/:identifier/status`` and ``POST
  .../secret/status``, V2 and V3) answered a guest while ``show`` or all
  guest routes were off. A status answer is the secret view without the
  value, so these routes now need ``show`` and give a guest the same ``403``
  while it is off. The V3 status routes read a session only: with ``show``
  or all guest routes off, a request with an API key or with a bearer token
  is refused there too. With a bearer token, read ``GET
  /api/v3/secret/:identifier``. With an API key, use the V2 status routes.
  (!5574)

Documentation
-------------

- The generated OpenAPI documents now list the ``429`` answer of the V2 and
  V3 burn routes. A burn with a passphrase counts wrong attempts, as a
  reveal does, and answers ``429`` when the limit is reached. (!5574)

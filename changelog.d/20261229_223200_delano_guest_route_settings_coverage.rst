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
  nothing changes while the settings are on, which is the default.

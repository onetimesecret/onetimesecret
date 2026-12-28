Fixed
-----

- ``API_ENABLED=false`` no longer takes the web UI down, as it did in 0.27.1.
  Visitors and signed-in users can create and open secrets again, and account
  settings and the colonel console work. The setting now turns off API access
  only: ``/api/v1`` and ``/api/v2`` answer 404, API keys and bearer tokens are
  refused, and no new ones are issued. The web UI uses ``/api/v3``, so its guest
  and session routes stay reachable, also for a script that calls them the way a
  browser does. Point an uptime monitor at ``/api/v3/status``. (!5421)

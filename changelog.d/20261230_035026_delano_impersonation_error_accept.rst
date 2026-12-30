Fixed
-----

- When a read-only impersonation session blocks a request, clients that
  refuse HTML or prefer JSON now receive the JSON error. Both the ``403``
  and ``400`` responses ignore commas and semicolons inside quoted
  parameters when reading the ``Accept`` header. (!5549)

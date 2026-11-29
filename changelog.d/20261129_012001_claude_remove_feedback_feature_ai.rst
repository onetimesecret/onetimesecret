AI Assistance
-------------

- Claude removed the feedback feature across the backend, frontend, config
  and tests, added soft config deprecations for the removed settings, and
  wrote the feedback data cleanup migration and its tryout.
- Claude also pointed the security email "contact support" link at the
  configured contact URL or support email, treated a leftover
  ``CONTACT_URL=/feedback`` as unset, and extended the cleanup migration to
  the legacy ``onetime:feedback`` key in the default database and DB 11.

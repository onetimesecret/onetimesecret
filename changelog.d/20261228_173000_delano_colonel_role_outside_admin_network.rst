Security
--------

- The admin allowlists now also decide where the colonel role counts. A colonel
  can act in any organization without being a member, and that worked on the
  organization and domain APIs from any hostname and network, also where
  ``ADMIN_ALLOWED_HOSTS`` or ``ADMIN_ALLOWED_CIDRS`` refused the admin pages.
  On such a request a colonel now reaches only the organizations they are a
  member of, with their role there, and an impersonation ends. Nobody is
  signed out, and ``bin/ots`` is not affected.
  The host list is active without configuration on an install with a public
  hostname, so a colonel who works in other people's organizations on a custom
  domain has to do that on the main hostname. With
  ``ADMIN_ALLOWED_HOSTS=*`` and no network list nothing changes. (!5455)

Security
--------

- A sign-up through a custom domain's SSO no longer reads every custom domain
  of the organization to check the email address. It reads only the domains that
  can match the address. With the SQLite authentication database, a sign-up for
  an organization with many custom domains could make all other sign-ins wait.
  The rule for which addresses are accepted does not change, but a domain that
  is missing from the domain name indexes is no longer found.
  ``bin/ots domains doctor --all`` lists such domains, and
  ``bin/ots domains backfill-ascii-index --apply``, run while the application is
  stopped, adds the missing entries. (!5523)

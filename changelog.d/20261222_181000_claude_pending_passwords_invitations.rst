Changed
-------

- Pending accounts now choose their password when they verify their
  email. In full auth mode, migration 016 deletes the password hashes of
  accounts that are still pending when the first 0.27.1 process boots:
  web server, scheduler, worker or ``bin/ots`` command. This can't be
  undone. Before upgrading, back up the auth database and stop every
  0.27.0 web process. (!5188)
- Invitations are now resent and revoked by membership ID, and API
  responses no longer include invitation tokens.
  ``bin/ots migrations rotate-pending-invitations --run`` replaces the
  links of pending invitations and emails new ones. Run it once 0.27.1
  serves every request. (!5188)

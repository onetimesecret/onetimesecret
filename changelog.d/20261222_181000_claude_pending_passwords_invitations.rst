Changed
-------

- Pending accounts now choose their password when they verify their
  email. In full auth mode, migration 016 deletes the password hashes of
  accounts that are still pending when the first 0.27.1 process boots:
  web server, scheduler, worker or ``bin/ots`` command. This can't be
  undone. (!5188)
- Invitations are now resent and revoked by membership ID, and API
  responses no longer include invitation tokens.
  ``bin/ots migrations rotate-pending-invitations --run`` replaces the
  links of pending invitations and emails new ones. (!5188)

Documentation
-------------

- Added v0.27.1 deployment notes for migration 016 and the invitation
  link rotation.

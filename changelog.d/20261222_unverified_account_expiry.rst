Fixed
-----

- An account that is never verified is now removed whole when its period
  (``AUTH_UNVERIFIED_ACCOUNT_TTL``) ends: the customer record, its default
  workspace, its email index entries and, in full auth mode, the SQL
  account row and verification key. In 0.27.0 only the customer record
  expired. The rest stayed behind, and a verification link followed after
  that opened an account with no customer record. An account whose owner
  follows the link while the removal is under way is kept.

Changed
-------

- Unverified account expiry is now done by a scheduled job
  (``jobs.unverified_expiry``: on by default, hourly, up to 100 accounts
  per run) and no longer by a key TTL. It needs a running
  ``bin/ots scheduler`` process with ``AUTHENTICATION_MODE`` set. Without
  one, unverified accounts are kept. An account created on 0.27.0 keeps
  its remaining time: the first run moves it onto the job's schedule.

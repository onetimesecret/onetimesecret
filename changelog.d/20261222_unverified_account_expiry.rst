Fixed
-----

- An account that is never verified is now removed whole when its period
  (``AUTH_UNVERIFIED_ACCOUNT_TTL``) ends: the customer record, its default
  workspace, its email index entries and, in full auth mode, the SQL
  account row and verification key. In 0.27.0 only the customer record
  expired. The rest stayed behind, and a verification link followed after
  that opened an account with no customer record. An account that is
  verified while the removal is under way is kept, in simple auth mode too:
  there the last check and the deletion of the record are one atomic step.
  (!5196, !5236)

Changed
-------

- Unverified account expiry is now done by a scheduled job
  (``jobs.unverified_expiry``: on by default, hourly, up to 100 accounts
  per run) and no longer by a key TTL. It needs a running
  ``bin/ots scheduler`` process with ``AUTHENTICATION_MODE`` set. On an
  install without one, run ``bin/ots customers expire-unverified --confirm``
  from cron; with neither, unverified accounts are kept. An account created
  on 0.27.0 keeps its remaining time: the first run moves it onto the job's
  schedule. (!5196, !5236)
- Upgrading from 0.27.0: the job does not find a sign-up whose customer
  record 0.27.0 had already expired before the scheduler's first run, so
  what 0.27.0 left behind for it stays: its default workspace, its email
  index entries and, in full auth mode, the SQL account row and
  verification key. With the default seven-day period no such record
  exists until seven days after 0.27.0 was deployed; upgrading and
  starting the scheduler before then leaves none.
  ``bin/ots organizations doctor --all`` lists each leftover workspace as
  an organization whose ``owner_id`` points to a deleted customer; this
  release does not remove it, and a new account with the same address gets
  no default workspace while it exists.
  ``bin/ots customers prune-unverified-accounts`` removes the rest in full
  auth mode. Run it once, as a dry run first. (!5196, !5236)

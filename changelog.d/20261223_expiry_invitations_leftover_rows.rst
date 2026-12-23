Added
-----

- ``bin/ots customers prune-unverified-accounts`` (full auth mode) lists the
  accounts that release 0.27.0 left without a customer record, and deletes
  them with ``--confirm``: the SQL account row, its verification key and the
  stale email index entry, so that the address can sign up again. An account
  is listed only when it is unverified, was created longer ago than
  ``AUTH_UNVERIFIED_ACCOUNT_TTL`` and has no customer record under its
  external id or its address. The run stops without deleting the account when
  Redis or the auth database does not answer. (!5236)

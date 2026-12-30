Security
--------

- An account stays with the customer record it names. When that record is gone
  and another customer has the address, a sign-in no longer connects the two. It
  is refused with a message to contact an administrator, also for the customer
  who has the address now, until an operator has looked at the account. In the
  same way, the password from simple mode is accepted only from the customer the
  account names. Concerns installs in full mode that ran in simple mode for a
  time after they had accounts in full mode. (!5428)

Changed
-------

- ``bin/ots customers sync-auth-accounts`` leaves an account that names a
  customer who is gone for review, and prints it. An operator who has looked at
  it links it with ``--link-account ID --run``. (!5428)

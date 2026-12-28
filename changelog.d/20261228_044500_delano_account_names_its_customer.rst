Security
--------

- A sign-in no longer connects an account to a customer record that it does
  not name. Before, when the customer record of an account was gone and another
  customer had the same address, a sign-in with the old password, passkey or
  emailed link of the account opened that customer's data. The sign-in is now
  refused with a message to contact an administrator. In the same way, the
  password from simple mode is accepted only from the customer the account
  names. Concerns installs in full mode that ran in simple mode for a time
  after they had accounts in full mode. (!5428)

Changed
-------

- ``bin/ots customers sync-auth-accounts`` leaves an account that names a
  customer who is gone for review, and prints it. An operator who has looked at
  it links it with ``--link-account ID --run``. (!5428)

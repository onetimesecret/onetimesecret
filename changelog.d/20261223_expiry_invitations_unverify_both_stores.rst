Fixed
-----

- In full auth mode, un-verifying an account now closes it when only its
  auth account was verified, as after an SSO sign-in that verified it.
  ``bin/ots customers unverify`` and the admin API answered that nothing
  changed and left the account open, because they looked at the customer
  record alone. Verifying an account works as before. (!5236)

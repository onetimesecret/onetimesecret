Security
--------

- ``bin/ots customers sync-auth-accounts`` now gives an account in full mode the
  current address of its customer. Before, an address that was changed while the
  install ran in simple mode stayed the old one in the auth database, and whoever
  has the old mailbox could still reset the password of the account. Emailed
  links that were sent to the old address stop working. Concerns installs that
  ran in full mode, then in simple mode, and then in full mode again: run the
  command once more after the upgrade. (!5562)

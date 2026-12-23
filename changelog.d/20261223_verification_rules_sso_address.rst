Security
--------

- An SSO sign-in now verifies an unverified account only when the identity
  provider sends that account's own email address. Before, any address, or
  none, was enough when the identity was already linked to the account, for
  example after an operator changed the account's address or un-verified it.
  Such a sign-in is now refused with a message on the sign-in page. A
  verified account is not affected. After an upgrade, an unverified account
  whose provider sends another address has to be verified by an operator
  (``bin/ots customers verify``). (!5228)

Documentation
-------------

- The colonel admin guide says that un-verifying an account does not keep
  the person out, and that suspending it does. (!5228)

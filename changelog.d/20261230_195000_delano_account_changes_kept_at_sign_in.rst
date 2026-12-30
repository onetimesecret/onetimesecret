Security
--------

- A sign-in no longer undoes a change to the account that is stored at the same
  moment. Before, a suspension, a new password or a new API key that another
  request stored during a password sign-in in simple authentication mode could be
  replaced with the earlier value. The same applies to an SSO sign-in that moves
  the default workspace, to a role, plan, verification, email or suspension
  change by an operator, and to the repairs of ``bin/ots customers doctor``. Each
  of them now stores only the fields that it changes. (!5572)

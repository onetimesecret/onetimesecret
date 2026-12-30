Security
--------

- When the email address of an account changes, the links that were emailed to
  the old address now stop working: password reset and account verification,
  and in full mode also sign-in and unlock. Before, a link that was still open
  could be used after the change. This is so when the owner changes the address,
  when an operator does it with ``bin/ots customers change-email`` or in the
  admin console, and when ``bin/ots customers doctor --repair`` corrects the
  address in the auth database. Ask for a new link at the new address. (!5564)
- In simple mode, a verification link that was emailed before the site ``SECRET``
  was changed no longer verifies the account. Signing in, or signing up again
  with the same address, sends a new link. (!5564)

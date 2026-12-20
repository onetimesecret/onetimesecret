Fixed
-----

- A colonel account whose email address has no mailbox proof no longer sees
  the Admin and Preview plan mode menu items, since every request in the
  Admin area is refused. Accounts created before 0.27 often carry
  ``verified_by: legacy`` and fall into this group after the upgrade. When
  such an account does reach a colonel endpoint, the error now explains the
  cause and the fix (``bin/ots customers verify EMAIL``) instead of
  "Requires site admin".

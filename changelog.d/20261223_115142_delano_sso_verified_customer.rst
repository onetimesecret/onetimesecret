Fixed
-----

- When an SSO sign-in verifies an account that was still unverified, the
  customer record is now marked as verified too. Before, the owner could use
  the account but got no reveal notices and no expiration warnings, and the
  admin console showed the customer as unverified. The provider's word is no
  proof of the mailbox, so this gives no admin role. A customer whose account
  was verified this way before the upgrade stays unverified until an operator
  verifies it, after confirming the address with its owner: ``bin/ots customers
  verify <email>`` or **Verify** in the admin console. (!5241)

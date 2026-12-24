Security
--------

- In full authentication mode, an SSO sign-in now treats a customer record
  that has no account in the auth database as an existing account. SSO on a
  custom domain refuses the sign-in, and install-wide SSO refuses it unless
  the provider is trusted for email linking and does not report the address
  as unverified. Installs that moved from simple to full mode can have such
  records, and so can an install where a first SSO sign-in failed part way.
  **Run** ``AUTHENTICATION_MODE=full bin/ots
  customers sync-auth-accounts --run`` **if you have not run it since the
  move.** Until then install-wide SSO tells these
  people to contact their administrator, and each refused sign-in is logged as
  ``omniauth_blocked_customer_without_account`` with the record's
  ``external_id``. SSO on a custom domain stays refused after the command,
  as for every existing account that is not connected to the identity. See
  ``docs/authentication/switching-to-full-mode.md``. A trusted provider is
  linked to such a record only when the record itself has the address of the
  sign-in. If the email index leads to a record with another address, the
  sign-in is refused and logged in the same way, and ``bin/ots customers
  doctor --all --repair`` corrects the index. (!5260)

- An SSO sign-in no longer looks for the customer record by the address of
  the account. When a row in ``accounts`` has an empty ``external_id``, or one
  whose customer record is gone, and a customer record has the address of the
  row, the sign-in is refused and logged as above, with the ``account_id`` of
  the row. A sign-in with a password, a passkey or an emailed link still
  repairs the connection. An account whose customer record is gone, and whose
  address no other record has, gets a new record at the next sign-in, as
  before. (!5260)

- ``bin/ots customers sync-auth-accounts --run`` no longer links an existing
  row in ``accounts`` to the customer with its address when the row has an SSO
  identity, or when its ``external_id`` names another customer that still
  exists. It counts these rows as ``Skipped (review)`` and prints a line for
  each, without ``--run`` as well; the exit code stays 0. Look at such a row
  with ``bin/ots customers diagnose``, then link it with
  ``bin/ots customers sync-auth-accounts --link-account ID --run``, which
  writes an audit event. Rows without an SSO identity that name no existing
  customer are linked as before. See "Before you link an existing row" in
  ``docs/authentication/switching-to-full-mode.md``. (!5260)

- ``bin/ots customers backfill-logins --confirm`` no longer links a row in
  ``accounts`` that has an SSO identity and an empty ``external_id`` to the
  customer with its address. It counts these rows as ``Skipped (SSO
  identity)`` and prints the commands to look at the row and to link it. Run
  the backfill again afterwards. (!5260)

- An SSO provider that is trusted for email linking is no longer linked to an
  account whose address nobody has proven: one that was opened by an SSO
  sign-in whose provider reported the address as unverified
  (``verification_hold``). The person signs in to the account first. One with
  a password gets the password step, and one without is told that the account
  exists. The provider that opened the account still signs in to it, and a
  password reset by email gives the owner of the address a password. An
  operator who has looked at the account can run ``bin/ots customers verify``,
  and the trusted provider is linked at the next sign-in. The auth log has
  ``omniauth_trusted_link_held`` with a ``recorded_hold``. (!5260)

- Confirming an emailed SSO link no longer signs a person in to an account
  whose email address is not verified, and no longer links the sign-in
  method to it. The answer is the one a password sign-in gets for such an
  account, and no link is emailed for it. The account opens with the
  verification link from its sign-up, or when an operator verifies it. (!5260)

- When a provider that is trusted for email linking is linked to a customer
  record without an account, and the record is not verified, the password and
  the API key it had stop working and its other sessions end. This is the rule
  for an unverified account that an SSO sign-in opens. The person sets a new
  password with a password reset and makes a new key in the account settings.
  The record is then marked as verified by ``sso``, which gives no admin role.
  A verified record keeps both, also one verified by ``autoverify``. (!5260)

- When a person verifies an account with the emailed link or an SSO sign-in
  verifies it, an email change that was requested before and not confirmed yet
  is cancelled, in both auth modes. The same goes for a record that is linked
  as above. A verification by an operator does not cancel it. (!5260)

- In both auth modes, resetting or changing a password cancels any pending
  email change, including a request still being processed with the old
  password. Request the change again with the new password. (!5260)

Fixed
-----

- A first SSO sign-in that fails while the account is being written no
  longer leaves an account or a customer record behind, so trying again
  works. This includes a sign-in on a custom domain that ends with
  ``org_join_failed``. The record, its workspace and its memberships are
  removed, and an invitation that the sign-in had used is put back, unless
  it was withdrawn, declined, resent or replaced in the meantime. A
  withdrawal still counts if it finishes after the sign-in used the
  invitation. If the record cannot be removed, the auth log has an error
  ``omniauth_created_customer_not_removed`` with the ``external_id`` and
  the commands to run. A sign-in that cannot write its customer record is
  now sent back to the sign-in page with ``sso_failed``. (!5260)

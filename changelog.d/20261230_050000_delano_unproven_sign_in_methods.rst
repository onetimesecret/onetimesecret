Security
--------

- When the owner of an address first uses a link that was mailed to it, the
  sign-in methods from before are now removed from an account that an SSO sign-in
  opened without a verified address. Before, they stayed, so whoever had opened
  the account could go on signing in to it. This applies to a password reset, an
  emailed sign-in link and an emailed SSO link. It removes SSO connections,
  passkeys, two-factor authentication, the password (unless the owner has just
  chosen it), the API key, the access of connected applications and an email
  change that waits for its confirmation, and it ends the other sessions. The
  owner gets an email with a list. Concerns installs with
  ``AUTHENTICATION_MODE=full`` whose SSO provider sends ``email_verified: false``
  (for GitLab: no ``confirmed_at``; for Entra ID: ``xms_edov: false``), or a
  claim that cannot be read. (!5536)

  This also removes what the owner set up. With a provider that always sends
  ``email_verified: false``, people who use one of these links connect SSO again
  afterwards. They choose a password with a password reset, sign in with it and
  then use Connected identities. It happens once for each address, also for
  people who used such a link before the upgrade. Accounts that an operator has
  verified are not changed.

  To review accounts before the upgrade, run
  ``bin/ots customers doctor --all``, which reports the accounts with such a
  reason, and look at ``external_identities`` in ``bin/ots customers diagnose``.
  If somebody else opened an account, ask its owner to reset the password before
  you verify it.

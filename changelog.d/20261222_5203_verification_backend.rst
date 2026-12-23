Changed
-------

- ``bin/ots migrations rotate-pending-invitations`` accepts
  ``--only ID[,ID]`` and, after a failure, prints the failed invitation ids
  with the command that reruns only those. Running the whole rotation
  again replaces and re-mails every pending invitation. An ``--only``
  with no id in it is refused before anything is changed, and so is an
  argument the command does not know, such as an id typed without
  ``--only`` or after a space in the list. (!5203)
- The colonel API answer to verifying a customer adds
  ``details.no_sign_in_method``. (!5203)

Fixed
-----

- ``bin/ots customers verify`` and the admin customer page now say when
  the account they verified has no way to sign in: no password, passkey,
  SSO identity or email sign-in link. A sign-up stores no password before
  verification, so an account an operator verifies needs a password reset
  before its owner can sign in. On an install restricted to passwords
  (``restrict_to``), a password is the only one of these that counts.
  (!5203)
- ``bin/ots migrations rotate-pending-invitations`` no longer returns an
  invitation to pending, or mails it, when it was revoked or accepted
  while the command ran. (!5203)
- In simple auth mode the check-email page showed a Resend button that
  sent nothing. It now tells the visitor to sign in again, which is what
  sends a new link in that mode. (!5203)
- The ``verify_with_passkey`` and ``set_password_on_verify`` values sent to
  the browser at page load are always Booleans. A passkey verification
  setting with no value, or a quoted one, made the browser reject the
  authentication settings. (!5203)

Security
--------

- A verification link stops working when the account's unverified period
  (``AUTH_UNVERIFIED_ACCOUNT_TTL``) ends, not when the scheduled job
  removes the account. Until then the emailed key could still verify the
  account and set its password. The link stays refused while a removal
  that did not complete waits for its next attempt. On an install that
  runs no ``bin/ots scheduler`` process, an unverified account past its
  period can no longer be verified by link and keeps its address: verify
  or remove it with ``bin/ots customers``, run the scheduler, or set the
  period to ``0``. (!5203)

Documentation
-------------

- The invitation documents name the ``:id`` management routes (``:token``
  in 0.27.0), and the session failure document names the ``reason`` field
  of the verify-account 401. (!5203)

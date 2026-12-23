Changed
-------

- The admin console page (``/colonel``) answers 403 for a colonel account
  without mailbox proof: one whose ``verified_by`` is not ``email``,
  ``cli_provision`` or ``colonel_admin``. Accounts verified by an identity
  provider or by an invitation signup are in this group, and so are accounts
  created before 0.27 that carry ``verified_by: legacy``. The console's API
  already refused them, so the page opened but none of its requests worked.
  The answer names the command that confirms the address,
  ``bin/ots customers verify``.

Fixed
-----

- The left and right arrow keys move between the boxes of the two-factor
  code field, and a digit typed into a box that is already filled replaces
  the one in it. Before, a box could keep the old digit and ignore the key.
- After too many incorrect two-factor codes, the message suggests a recovery
  code only when the account has one left. The new message is in English
  until the other languages are translated.
- The main site's Incoming Secrets form asks for plain text when a memo
  contains HTML tags or character codes, for example ``<CASE-246>``, as the
  form on custom domains does. Such text was removed on submission with no
  notice, so the memo could reach the recipient empty. The API strips markup
  from the memo as before.
- A sender who leaves the Incoming Secrets form while a submission is still
  running stays on the page they went to and sees a "Secret submitted"
  message. Before, the confirmation page opened over it. The form is empty
  once the secret is submitted, and a confirmation page that fails to load no
  longer shows an error for a secret that was sent.
- When creating a secret fails, the keyboard focus returns to the field or
  button that had it. Before, it went back to the top of the page.
- A receipt page opened while its secret is still being burned shows the
  outcome when a slow burn ends. Before, it could go on showing the secret as
  active after a wait of five seconds.
- The API documentation for generating a secret lists ``"secret": null`` as a
  request for the defaults. The API already accepted it.

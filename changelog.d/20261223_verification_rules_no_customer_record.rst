Security
--------

- A verification link no longer verifies an account that has no customer
  record. The time limit of an unverified account is kept on that record, so
  without it the link had none. Release 0.27.0 left such accounts behind. After
  an upgrade their links are refused with the message for a link that no longer
  works; "Resend verification email" on the same page gives the account a new
  record and sends a link that works. (!5228)

Fixed
-----

- A sign-up whose customer record could not be written used to look
  successful. It is now undone, answered with "Unable to create account", and
  can be tried again at once. No verification email is sent for it. If what was
  written cannot be removed either, the account is kept and
  "Resend verification email" sends a link that works. This applies where new
  accounts have to verify their address. (!5228)

Changed
-------

- In full auth mode the log event for a verification link that is refused is now
  ``verify_account_key_refused``; it was ``verify_account_key_expired``. Its
  ``reason`` can also be ``no_customer_record``. Update log alerts that match on
  the old name. (!5228)

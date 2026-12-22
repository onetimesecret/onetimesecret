Changed
-------

- ``POST /auth/verify-account`` adds ``"reason": "invalid_verify_account_key"``
  to the JSON 401 for a key that matches no account awaiting verification.
  (!5194)

Fixed
-----

- An account verification link that is invalid or was already used now
  shows the options to request a new link or sign in, also when the page
  asks for a password or a passkey. (!5194)
- The verification page shows which password rule failed, under the
  password field. (!5194)
- A double click on the verification page sends one request and starts one
  passkey prompt. (!5194)
- The password field on the verification page has a show/hide toggle.
  (!5194)
- The sign-up form tells visitors when accounts are set up with a passkey
  and their browser does not support passkeys. (!5194)

Security
--------

- The verification page removes the key from the address bar once it has
  read it. Reloading the page before verification needs the emailed link
  again. (!5194)

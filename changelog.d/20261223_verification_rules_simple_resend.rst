Fixed
-----

- In simple auth mode, the resend of a verification email
  (``POST /api/account/resend-verification-email``) now sends one to an
  unverified account. It answered ``{"sent": true}`` and sent nothing. At most
  one verification email goes to an address per
  ``AUTH_VERIFICATION_EMAIL_WINDOW``, whether by sign-up, sign-in or resend.
  The page shown after sign-up has its Resend button in this mode too. (!5228)

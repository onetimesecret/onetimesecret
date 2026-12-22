Fixed
-----

- A sign-up whose verification email is held back by the per-address
  window (``AUTH_VERIFICATION_EMAIL_WINDOW``) is no longer logged as a
  mail configuration failure. The "Verification email failed" warning now
  appears only when delivery itself failed.

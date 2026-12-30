Fixed
-----

- In simple auth mode with ``AUTH_AUTOVERIFY=true``, signing in to an
  unverified account now answers "This account is not verified. Contact support
  for assistance." Before, it answered "Check your email", but this setting
  sends no verification email, and "Resend" reported a success without sending
  one. To verify the account, run ``bin/ots customers verify EMAIL``. (!5551)

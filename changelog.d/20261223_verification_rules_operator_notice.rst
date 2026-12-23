Fixed
-----

- The notice after an operator verifies a customer who has nothing to sign in
  with now follows the sign-in methods the install accepts. On an install
  restricted to passwords it says that the password is missing, whatever else
  the account has. Installs restricted to passkeys or to SSO, where no notice
  was shown for an account with a password, now say that the passkey or the
  linked SSO identity is missing, and no longer point to the password reset,
  which is not available there. With SSO only, no notice is shown when a
  provider is trusted for email linking, because the first sign-in links the
  identity. A restriction set on a custom domain is not part of the notice. The
  admin console and ``bin/ots customers verify`` both say it. The admin API
  names what is missing in ``missing_sign_in_method``. (!5228)

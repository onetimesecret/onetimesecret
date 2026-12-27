Fixed
-----

- Signing up from an invitation gets one answer when the account cannot
  be created for a reason other than the password: the general
  ``signup_unavailable`` message, with the option to sign in. This is
  the answer for an address that the sign-up policy (for example
  ``ALLOWED_SIGNUP_DOMAIN``) or the email validation refuses, whether
  or not the address has an account. Before, such a refusal for an
  address without an account got a ``validation_error`` on the email or
  login field, which the invitee does not fill in. (!5368)
- A password over 1024 bytes, or with a null character, gets the same
  answer from an invitation sign-up whether or not the invited address
  has an account, and the answer names the rule. Before, it was
  reported as too short, and only for an address without an account.
  (!5368)

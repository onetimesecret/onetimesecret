Fixed
-----

- Signing up from an invitation for an address that the sign-up policy
  refuses (for example ``ALLOWED_SIGNUP_DOMAIN``) gets the same answer
  whether or not the address has an account: the general
  ``signup_unavailable`` message, with the option to sign in. Before, an
  address without an account got "Unable to create account" as an error
  on the email field, which the invitee does not fill in.

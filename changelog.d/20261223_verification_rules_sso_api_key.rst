Security
--------

- When an SSO sign-in verifies an account, an API key the account already had
  stops working as well, together with the bearer tokens made with it. An
  operator could make a key for an unverified customer, and releases before
  v0.20 let a customer sign in and make one before following the verification
  link. After an upgrade this applies to every unverified account that an SSO
  sign-in verifies, including one an operator un-verified: the person makes a
  new key in the account settings. Passkeys, authenticator codes, recovery
  codes and other linked identities are kept. (!5228)

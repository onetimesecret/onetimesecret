Security
--------

- An SSO sign-in no longer stores an email address or an identity of any length.
  A new account needs an address of at most 255 bytes, which is the limit that a
  password sign-up already has. A longer one gets the message about an invalid
  email address. A new SSO identity needs a user identifier of at most 1024
  bytes and an issuer of at most 1280 bytes. A longer one is refused, also when
  a signed-in user connects it in the account settings. Before, one sign-in
  could write megabytes to the auth database, and on SQLite other sign-ins
  waited for that write. Concerns installs with ``AUTHENTICATION_MODE=full`` and
  SSO, mainly those where organizations configure their own provider. Identities
  that are already connected keep working, whatever their length. (!5540)

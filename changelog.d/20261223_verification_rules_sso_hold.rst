Security
--------

- An SSO sign-in does not verify an unverified account when the identity
  provider says it did not verify the address (``email_verified: false``, an
  empty ``confirmed_at`` from GitLab, or ``xms_edov: false`` from Entra ID), or
  when what it says cannot be read. The sign-in is refused with a message, as
  for another address. A provider that does not say either way is not affected,
  and neither is an account that is verified. After
  an upgrade, an unverified account whose provider says this has to be verified
  by an operator (``bin/ots customers verify``). (!5228)
- The same applies to an account that an SSO sign-in created while the provider
  said this, if an operator un-verifies it later: an SSO sign-in does not verify
  it again, also when the provider now says that the address is verified. The
  account was open before anybody showed that the address is theirs, so
  passkeys, second factors and other identities on it can be somebody else's.
  An operator verifies it. After an upgrade this applies to every unverified
  account whose customer record has a ``verification_hold``. (!5228)

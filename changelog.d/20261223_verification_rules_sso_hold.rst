Security
--------

- An SSO sign-in does not verify an unverified account when the identity
  provider says it did not verify the address (``email_verified: false``, an
  empty ``confirmed_at`` from GitLab, or ``xms_edov: false`` from Entra ID), or
  when what it says cannot be read. The sign-in is refused with a message, as
  for another address. A provider that does not say either way is not affected,
  and neither is an account that is verified. After
  an upgrade, an unverified account whose provider says this has to be verified
  by an operator (``bin/ots customers verify``).

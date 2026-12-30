Security
--------

- Removing a passkey now signs the account out on all other devices and
  browsers, as a password change does. Before, a session that was opened with
  the passkey stayed signed in after the removal. The session that removes the
  passkey stays signed in, except when that passkey was its only proof, as
  before. The API key does not change. Bearer tokens that were issued before
  the removal stop working. The request ``POST /auth/multifactor-disable``,
  which removes the passkeys with all other factors, does the same. This applies
  to full authentication mode with passkeys on. (!5568)

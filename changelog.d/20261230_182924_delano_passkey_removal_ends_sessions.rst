Security
--------

- Removing a passkey now signs the account out on all other devices and
  browsers, as a password change does. Before, a session that was opened with
  the passkey stayed signed in after the removal. The session that removes the
  passkey stays signed in, and the API key does not change. Bearer tokens that
  were issued before the removal stop working. This applies to full
  authentication mode with passkeys on. (!5568)

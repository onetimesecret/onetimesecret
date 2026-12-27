Security
--------

- A sign-in that is still waiting for its passkey now ends when the
  15-minute challenge expires, on every account. Before, on an account
  whose only sign-in method is a passkey (no password, no magic links and
  no recovery codes), the unfinished sign-in stayed open and could then
  read the account's details and manage its sessions and linked identities
  without the passkey. Concerns installs with ``AUTHENTICATION_MODE=full``
  and ``AUTH_WEBAUTHN_ENABLED=true``. (!5366)

Security
--------

- A sign-in that is still waiting for its second factor now ends once its
  challenge has expired (15 minutes after the session's last request), on
  every account. Before, on an account whose only sign-in method is a
  passkey (no password, no linked SSO identity, no magic links and no
  recovery codes), the unfinished sign-in stayed open. The account's own
  settings routes then accepted it without the passkey, up to removing the
  passkey, adding another one and closing the account. Concerns installs
  with ``AUTHENTICATION_MODE=full`` that have SSO together with passkeys
  (``AUTH_WEBAUTHN_ENABLED``) or authenticator apps (``AUTH_MFA_ENABLED``).
  (!5366)

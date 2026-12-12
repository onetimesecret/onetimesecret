Security
--------

- The v1 API (``/api/v1``) now refuses Basic auth from a suspended account.
  Before, v1 checked only the API token, and suspension does not rotate the
  token, so a suspended account could keep creating, reading and burning
  secrets through v1 while the v2 and v3 APIs and browser sessions already
  refused it. The refusal uses the same response as a wrong token and is
  checked only after the token is verified. Unsuspending the account restores
  v1 access with the same token.

- The development-only Basic auth strategy (``dev_`` credentials, never
  enabled in production) now refuses a suspended account the same way the
  regular Basic auth strategy does.

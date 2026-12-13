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

- In full authentication mode, a suspended account can no longer use a
  session that Rodauth signed in without the app's own sign-in step. The
  session started by following an email verification link could still reach
  the account, password change, passkey and close-account routes under
  ``/auth``, and a session waiting for its second factor could still complete
  the challenge.

- Suspending an account now revokes the tokens it granted through the
  optional OAuth/OIDC provider. Before, a relying party could keep using its
  access token at ``/auth/userinfo`` and its refresh token at ``/auth/token``,
  and since the refresh token rotates on each use, it kept access for as long
  as it kept refreshing. Unsuspending the account does not restore them; the
  relying party asks for consent again. ``bin/ots customers suspend``, the
  colonel suspend action and the suspend audit event report how many grants
  were revoked, or that the revocation failed.

- Suspending an account that is already suspended now reruns the OAuth grant
  revocation. Accounts suspended before this release keep their grants until
  an operator suspends each of them once more, with ``bin/ots customers
  suspend <email-or-extid>`` or the colonel suspend action. A failed
  revocation makes ``bin/ots customers suspend`` exit non-zero.

- The suspension checks for Rodauth-only sessions and OAuth grants find an
  account that has no ``external_id`` yet by its email, as sign-in does.

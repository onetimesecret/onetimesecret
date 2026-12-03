Security
--------

- Passwordless passkey sign-in refuses an assertion whose authenticator did
  not verify the user (a security key without a PIN). The same key still
  completes the second factor after a password.

- A sign-in session whose MFA challenge expired is destroyed instead of
  reaching the account, session, identity and passkey routes on its
  password alone.

- An account created through an invitation is no longer treated as having
  proven its mailbox. It cannot hold a system role until the address is
  verified by an emailed link or an operator.

- The admin network gate refuses a request whose ``Forwarded`` header names
  ``host=`` with a value that is not a valid host.

- ``/health`` and ``/health/advanced`` refuse a forwarded request unless the
  proxy is declared trusted.

- The Colonel DLQ message detail no longer returns the body of an auth mail
  (password-reset, verification and email-login links).

- No PASETO signing key is derived from a ``SECRET`` shorter than 32
  characters; the site boots, and bearer tokens are refused.

- Request logs, Otto's log lines and ``bin/logship`` redact password-reset
  keys, invitation tokens, SSO link handles and email-change tokens, and the
  Caddy example's log filter cuts capability paths.

Added
-----

- Rate limits, on by default: failed full-mode sign-ins per client IP
  across accounts (``LOGIN_SOURCE_RATE_LIMIT_*``), domain verification
  (``DOMAIN_VERIFY_RATE_LIMIT_*``), invitation create and resend
  (``INVITATION_CREATE_RATE_LIMIT_*``) and organization delete
  (``ORGANIZATION_DELETE_RATE_LIMIT_*``).

Fixed
-----

- The public secret-status batch accepts at most 50 identifiers and loads
  them only after the request is accepted.

- A domain removed or moved to another organization while its verification
  ran is no longer written back.

- Entitlement grants and revokes apply to a membership whose entitlements
  were never materialized.

- An email worker killed during a send no longer blocks redelivery of the
  message for an hour.

Documentation
-------------

- Plaintext Redis transport, allowed by default, is recorded as an accepted
  risk exception (RISK-2026-08-14-L07). A remote Redis should use
  ``rediss://`` with ``REDIS_REQUIRE_TLS=true``.

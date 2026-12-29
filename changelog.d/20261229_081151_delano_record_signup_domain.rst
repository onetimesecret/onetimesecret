Fixed
-----

- In full mode, a password sign-up on a custom domain now records which
  domain it was made on, as simple mode does. Accounts created that way
  before stay without it, because the domain cannot be worked out later.
  Sign-ups on the main site and with an invitation do not record a domain.
  ``bin/ots sso backfill-issuer`` and ``bin/ots sso audit-email-domains``
  took a recorded domain as a sign that the domain's SSO created the account.
  They now leave the SSO identities of accounts from a password sign-up
  unchanged and report them as "ambiguous origin" for manual review. This
  includes accounts created in simple mode before a move to full mode. Older
  SSO accounts with no recorded origin are handled as before. (#4980)

- ``bin/ots customers show`` now prints how an account was created
  (``provisioning_origin``) and the custom domain it was created on
  (``signup_domain_id``, with its hostname), also with ``--json``. The runbook
  for a changed SSO provider needs both. (#4980)

Security
--------

- In full authentication mode, an SSO sign-in now treats a customer record
  that has no account in the auth database as an existing account. A
  matching email address alone no longer signs a person in to such a
  record: SSO on a custom domain refuses it, and install-wide SSO refuses
  it unless the provider is trusted for email linking and does not report
  the address as unverified. Installs that moved from simple to full mode
  can have such records. **Run** ``AUTHENTICATION_MODE=full bin/ots
  customers sync-auth-accounts --run`` **if you have not run it since the
  move.** It is safe to repeat. Until then install-wide SSO tells these
  people to contact their administrator, and each refused sign-in is logged as
  ``omniauth_blocked_customer_without_account`` with the record's
  ``external_id``. See ``docs/authentication/switching-to-full-mode.md``.

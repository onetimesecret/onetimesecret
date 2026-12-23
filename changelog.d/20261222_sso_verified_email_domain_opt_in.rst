Changed
-------

- Tenant SSO no longer requires a proven email domain by default. In 0.27.0
  a new tenant SSO account was created only for an address in a custom
  domain the organization had proven (a TXT check on record, or a Colonel
  override), so new people were refused until the organization added and
  proved its email domain. The rule is now opt-in. Set
  ``SSO_REQUIRE_VERIFIED_EMAIL_DOMAIN=true`` to require it on every custom
  domain, or turn on "Require proven email domains" in one domain's SSO
  settings (``require_verified_email_domain`` in the SSO configuration
  API). With both off, a tenant's identity provider can create an account
  for any address it asserts that the domain's allowlist admits, including
  an address the organization does not control; each such account outside
  the proven domains is logged as
  ``omniauth_tenant_email_domain_unverified`` with ``outcome: allowed``.
  **To keep the 0.27.0 behaviour, set**
  ``SSO_REQUIRE_VERIFIED_EMAIL_DOMAIN=true`` **before upgrading.**
  ``bin/ots sso audit-email-domains DOMAIN`` prints which setting applies
  on its ``Rule:`` line. See ``docs/authentication/per-domain-sso.md``.
  (#4734)

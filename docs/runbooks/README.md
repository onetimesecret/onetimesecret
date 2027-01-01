# Runbooks

Operational procedures for diagnosing and resolving specific production
conditions. Each runbook is scoped to one symptom: what you observe, why it
happens, and the steps to resolve or verify.

## Contents

- [brand-pack-region-divergence.md](./brand-pack-region-divergence.md) —
  Diagnosing branding that renders wrong in one region but correct in others,
  using `bin/ots config brand` / Colonel Brand Diagnostics.
- [cannot-log-in-or-create-account.md](./cannot-log-in-or-create-account.md) —
  Triage failed sign-in and account creation with customer diagnostics.
- [custom-domain-ascii-index-backfill.md](./custom-domain-ascii-index-backfill.md) —
  Auditing custom domain records against the ASCII name index and adding
  the missing entries with `bin/ots domains backfill-ascii-index`, with the
  application stopped; resolving names held by more than one record with
  `bin/ots domains resolve-collisions`.
- [custom-domain-vhost-lease-loss.md](./custom-domain-vhost-lease-loss.md) —
  Checking an Approximated virtual host after domain verification loses its
  lock with `bin/ots domains inspect-vhost EVENT_ID`.
- [dns-validation-failures.md](./dns-validation-failures.md) — Diagnosing custom
  domain DNS validation failures.
- [favicon-fetch-worker.md](./favicon-fetch-worker.md) — Manually triggering the
  custom-domain favicon fetch job, running its worker, and the feature flags that
  gate it.
- [duplicate-plans-on-plans-page.md](./duplicate-plans-on-plans-page.md) —
  Resolving duplicate plan entries surfaced on the plans page.
- [entitlement-rematerialization.md](./entitlement-rematerialization.md) —
  Investigate stale plan entitlements and the scheduled jobs that refresh them.
- [fork-rebrand-playbook.md](./fork-rebrand-playbook.md) — Migrate a fork
  with hardcoded branding to brand-pack configuration.
- [ownerless-workspace-email-index-collision.md](./ownerless-workspace-email-index-collision.md) —
  Diagnosing and safely resolving ownerless default workspaces and contact-email
  index collisions after account purge or recreation.
- [raw-email-field-serialization.md](./raw-email-field-serialization.md) —
  Handling raw email field serialization issues.
- [recreating-email-notification-from-receipt.md](./recreating-email-notification-from-receipt.md) —
  Check the dead-letter queue before recreating a notification from a receipt.
- [secret-rotation.md](./secret-rotation.md) — Backing up and rotating the
  root SECRET; diagnosing and recovering from a SECRET mismatch.
- [sentry-retention-policy.md](./sentry-retention-policy.md) — Sentry data
  retention policy and its operational implications.
- [sso-self-archived-organization.md](./sso-self-archived-organization.md) —
  Finding and restoring tenant organizations that the SSO sign-in self-heal
  archived in place of the owner's personal workspace (#4717), with
  `bin/ots domains doctor --all` and `bin/ots org unarchive`.
- [sso-entra-claim-smoke-test.md](./sso-entra-claim-smoke-test.md) — Checking,
  with operator approval, which claims an Entra tenant's ID tokens carry per
  account type; what the synthetic-token spec already proves; recording
  sanitized claim presence and type, never tokens or values.
- [sso-entra-invalid-client-secret.md](./sso-entra-invalid-client-secret.md) —
  Diagnosing a tenant Entra sign-in that fails at token exchange with
  AADSTS7000215; how Onetime Secret sends the client secret, the error codes
  that rule causes in or out, and a two-request isolation test for the customer.
- [sso-entra-token-exchange-diagnostics.md](./sso-entra-token-exchange-diagnostics.md) —
  **Draft** implementation notes for the Entra invalid-client-secret runbook.
- [sso-credential-health.md](./sso-credential-health.md) — Keeping tenant SSO
  credentials healthy: the layered checks (stored config, discovery, expiry,
  Test Connection, real sign-ins), what Onetime Secret covers today, why a
  client-credentials token request is not an SSO test, and proposed monitoring.
- [sso-provider-switch.md](./sso-provider-switch.md) — Existing SSO users
  refused with `tenant_sso_link_unavailable` after an org changes its tenant
  SSO provider; triage cohorts, purge vs. password-then-Connect routes.
- [sso-accounts-unverified.md](./sso-accounts-unverified.md) — Repairing
  SSO-provisioned customers left unverified before v0.26.5, so their colonel /
  admin / staff role takes effect (`bin/ots customers doctor --all --repair`);
  what a `verification_hold` means and why the doctor will not repair it.
- [sso-tenant-email-domain-audit.md](./sso-tenant-email-domain-audit.md) —
  Listing, and on request unlinking, tenant SSO identities whose account
  address lies outside the email domains the organization has proven
  (`bin/ots sso audit-email-domains`), for accounts created while the opt-in
  #4734 rule was off; what to check before turning the rule on, what an
  unlink changes and how a legitimate user is re-admitted.
- [tenant-sso-csp-form-action.md](./tenant-sso-csp-form-action.md) — Diagnosing a
  custom-domain SSO button that does nothing because CSP `form-action` blocked
  the redirect to the tenant's IdP; the `TenantCspExtras` log signals and what
  each one means.

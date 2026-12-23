# Accepted Security Risk Exceptions

Two accepted security-risk exceptions are recorded as of 2026-12-22.

An accepted exception remains an active risk. Before adding one, record the stable risk ID, named
decision owner, decision date, rationale, compensating controls, and review or expiry date. See the
[security documentation standard](../security-documentation-standard.md#status-vocabulary).

## RISK-2026-08-14-L07: plaintext Redis transport is allowed by default

| Field | Value |
|---|---|
| Risk | [RISK-2026-08-14-L07](../active-risk-register.md#open-risks): `redis.require_tls` is off by default, so a plaintext Redis URI to a remote host boots (with a warning) and its traffic crosses the network unencrypted. |
| Accepted scope | The default value of `redis.require_tls` (`VALKEY_REQUIRE_TLS` / `REDIS_REQUIRE_TLS` unset). Not accepted: plaintext transport to a remote Redis on any deployment the project operates. |
| Decision owner | Delano (decision delegated to the v0.27.0 release work, !5049) |
| Decision date | 2026-12-03 |
| Review or expiry | At the v0.28.0 release, or 2027-06-01, whichever is first. Re-open earlier if the boot warning is removed or weakened, if the shipped compose or install topology moves Redis off the app host or its private network, or if a hosted region is found running plaintext to a remote Redis. |

**Rationale.** The supported self-hosted topologies (the compose stack, the single-host installer,
a container next to its datastore) reach Redis over loopback, a unix socket or a private container
network, where TLS adds certificate management and no protection an attacker on that host lacks.
Turning `require_tls` on by default would stop the boot of nearly every existing install at
upgrade, for a risk that exists only when an operator points the app at a Redis on another host.
Common practice for self-hosted application datastores (PostgreSQL `sslmode=prefer`, Redis client
defaults) is the same: plaintext is allowed, TLS is the operator's choice, and the remote case is
flagged.

**Compensating controls.**

- `Onetime::Initializers::ConfigureFamilia.check_redis_transport!` runs before `Familia.uri` is
  assigned. A plaintext URI to a dotted hostname or public IP logs a warning at every boot; a
  single-label name or private address logs an info line; loopback and unix sockets log nothing.
- With `require_tls` on, the same check refuses to boot on a non-TLS URI, so an operator who opts in
  cannot regress silently.
- `.env.reference` documents both variables. Deployment notes for each release restate that a
  remote Redis should use `rediss://` with `REDIS_REQUIRE_TLS=true`.
- Secret contents are encrypted at the application layer before they reach Redis, so plaintext
  transport exposes metadata, sessions and rate-limit state, not secret plaintext.

**Operator action.** Any deployment whose Redis is on another host sets `REDIS_REQUIRE_TLS=true`
and a `rediss://` URI. This record does not assert what any production region currently runs.

## RISK-2026-10-10-01: tenant SSO creates accounts outside proven email domains by default

| Field | Value |
|---|---|
| Risk | [RISK-2026-10-10-01](../active-risk-register.md#open-risks): with the proven-email-domain rule off, a tenant's identity provider can create a verified account for any address that has no account yet, including one the organization does not control. If the address owner later signs in on the canonical host by password reset or magic link, the tenant identity stays linked and both parties use the same account. |
| Accepted scope | The off default of both settings, `SSO_REQUIRE_VERIFIED_EMAIL_DOMAIN` (install) and `require_verified_email_domain` (per custom domain), on every install. This includes the hosted production service, which will not set the install variable. Not accepted: tenant SSO linking to an account that already exists by matching its email address. |
| Decision owner | Delano |
| Decision date | 2026-12-22 |
| Review or expiry | 2027-06-01. Re-open earlier if an account is found to have been created this way for an address the organization does not control and the address owner is affected, if tenant SSO starts linking to existing accounts by email, if the `outcome: allowed` event or the audit command is removed, or if the product gains an email-domain verification step separate from adding a secret-links domain. |

**Rationale.** Only the largest organizations are likely to know about this level of scrutiny and to
complete the extra steps. The Domains pages present verification as part of adding a custom domain
for secret links, so asking an organization to verify its email or apex domain there is confusing,
although the check itself would work. Requiring it by default refuses new people at organizations
whose SSO is otherwise set up correctly. The rule stays available to the organizations and operators
that want it.

**Compensating controls.**

- An organization can turn the rule on for its own custom domain, and an operator can turn it on for
  every custom domain. A domain cannot turn off the install setting.
- Tenant SSO never links to an existing account by email, so an address that already has an account
  is not exposed.
- `ALLOWED_SIGNUP_DOMAIN`, where the operator sets it, still limits which addresses can get an
  account.
- Each account created outside the organization's proven domains logs
  `omniauth_tenant_email_domain_unverified` with `outcome: allowed`. This detects the condition; it
  does not prevent it.
- `bin/ots sso audit-email-domains DOMAIN` lists identities outside the proven domains and can
  remove the links of accounts created through that domain (see the [runbook](../../runbooks/sso-tenant-email-domain-audit.md)).
- When a domain's SSO record cannot be read, account creation is refused.

The domain's SSO allowlist is not a control for this risk: the tenant sets it, and the tenant's
identity provider asserts the address it is compared with.

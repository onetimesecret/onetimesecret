# OAuth2 / OIDC Identity Provider

**Status:** Active
**Authentication Mode:** Full (Rodauth)
**Issue:** [#3104](https://github.com/onetimesecret/onetimesecret/issues/3104)

---

## Overview

OneTimeSecret can act as an OAuth2 / OpenID Connect identity provider (OP). External relying parties (RPs) authenticate users against an OTS instance using the standard authorization-code + PKCE flow, OIDC discovery, and JWKS public-key publication. The implementation uses the [rodauth-oauth fork](https://gitlab.com/onetimesecret/upstream-forks/rodauth-oauth) pinned in the Gemfile.

This is the inverse role of the OmniAuth feature documented in [per-install-sso.md](per-install-sso.md): OmniAuth makes OTS a **service provider** (consumer) of external IdPs; this feature makes OTS act **as an IdP**. Both can be enabled simultaneously.

**Requirements:**
- `AUTHENTICATION_MODE=full`
- SQL database with migrations applied through `014_oauth_grants_pkce_check.rb`
- RSA private key in `OAUTH_JWT_RSA_PRIVATE_KEY`

## Enabling

```bash
export AUTH_OAUTH_ENABLED=true
```

`bin/generate_oauth_keys` prints a ready-to-paste `.env` snippet containing both the JWT signing key (`OAUTH_JWT_RSA_PRIVATE_KEY`) and a development SP client secret. Append the output directly:

```bash
bin/generate_oauth_keys >> .env
```

The script's output is already in `VAR="..."` form, so `eval "$(bin/generate_oauth_keys)"` also works for one-shot shells that don't read `.env`.

Run migrations (rerun is idempotent):

```bash
sequel -m apps/web/auth/migrations $AUTH_DATABASE_URL_MIGRATIONS
```

### Issuer (`OAUTH_ISSUER`)

The issuer URL is published in discovery metadata and embedded as the `iss` claim in every ID token. The resolution order is:

1. `OAUTH_ISSUER` if set
2. Otherwise `base_url + Auth::Application.uri_prefix` (e.g. `http://localhost:3000/auth`)

See `apps/web/auth/config/features/oauth.rb:75-78`.

Set `OAUTH_ISSUER` explicitly for any production deployment where `base_url` is computed from a request header (clients reject ID tokens whose `iss` does not match the issuer they discovered). **Rotating the issuer after deploy invalidates every live ID token** — clients will reject them as `iss` mismatches.

### Access token format by client

The default access token is a signed JWT. To issue PASETO v4.public to a
first-party client, set `OAUTH_PASETO_CLIENT_IDS` to its registered
`client_id`. Separate multiple IDs with spaces. For example, to enable the
local development client and a registered desktop client, set

```bash
export OAUTH_PASETO_CLIENT_IDS="onetimesecret-sp-dev desktop"
```

Restart all issuer instances with the same list. IDs match exactly and
are case-sensitive. An empty list leaves every client on JWT. Setting the
variable does not register applications or enable the OAuth issuer.

Both authorization-code exchange and refresh use the configured format.
Clients send the returned string unchanged as `Authorization: Bearer <access_token>`
to `/auth/userinfo`. If a relying party verifies JWT access tokens using
JWKS, leave its client ID off the list. The JWKS endpoint publishes RSA
keys for JWTs. OpenID Connect ID tokens stay on JWT for every client.
[OpenID Connect Core §2](https://openid.net/specs/openid-connect-core-1_0.html#IDToken)
specifies “The ID Token is represented as a JSON Web Token (JWT)”.

UserInfo accepts only the client's configured format. Changing the list
immediately invalidates the previous format for affected clients on each
restarted instance. There is no database migration. Refresh tokens retain
their existing format and rotation policy.

The OAuth signer derives a separate Ed25519 key from the current `SECRET`.
With a nonempty client list the issuer refuses to start if `SECRET` has
fewer than 32 characters. Rotating `SECRET` invalidates OAuth PASETOs.
The API v3 PASETO switch and tokens are independent of this feature.

## Endpoints

All endpoints are mounted under the auth app's prefix (`/auth`).

| Method   | Path                                       | Purpose                              |
|----------|--------------------------------------------|--------------------------------------|
| GET      | `/auth/.well-known/openid-configuration`   | OIDC discovery document              |
| GET      | `/auth/.well-known/oauth-authorization-server` | RFC 8414 metadata                |
| GET/POST | `/auth/authorize`                          | Authorization request (browser)      |
| POST     | `/auth/token`                              | Token exchange / refresh             |
| GET/POST | `/auth/userinfo`                           | Bearer-protected claim retrieval     |
| GET      | `/auth/jwks`                               | Public-key JWKS document             |
| POST     | `/auth/revoke`                             | RFC 7009 token revocation            |

`/introspect` (RFC 7662) is **not** mounted in v1 — the `:oauth_token_introspection` feature is not enabled (see `apps/web/auth/config/features/oauth.rb:49-52`). Discovery does not advertise an `introspection_endpoint`.

Quick verification:

```bash
curl -s http://localhost:3000/auth/.well-known/openid-configuration | jq
curl -s http://localhost:3000/auth/jwks | jq
```

## Registering an OAuth Client

Clients are rows in the `oauth_applications` table (see `apps/web/auth/migrations/012_oauth_applications.rb`). v1 does not ship a dynamic client registration endpoint — operators seed rows manually or via tooling.

**Required columns** when seeding:

| Column           | Notes                                                                 |
|------------------|-----------------------------------------------------------------------|
| `name`           | Human-readable label                                                  |
| `redirect_uri`   | Exact match required at `/authorize`. Multiple values: newline-separated |
| `client_id`      | Unique; referenced in client config                                   |
| `client_secret`  | Stored as bcrypt hash — see hashing note below                        |
| `scopes`         | Space-separated, e.g. `openid email profile`                          |
| `grant_types`    | Typically `authorization_code refresh_token`                          |
| `response_types` | Typically `code`                                                      |

**Client secret hashing.** The `client_secret` column holds a bcrypt hash, not plaintext. v1 ships no admin UI — callers are responsible for hashing before insert. The dev seeder uses `BCrypt::Password.create(secret)` (`apps/web/auth/initializers/seed_dev_oauth_client.rb:87`); manual SQL inserts must do the same.

**Allowed scopes** are gated by `oauth_application_scopes` (`apps/web/auth/config/features/oauth.rb:148`), currently `openid profile email`. Requesting any other scope at `/authorize` is rejected.

**Token-endpoint auth methods.** `/token` accepts `client_secret_basic` (HTTP Basic) and `client_secret_post` (form body) — set via `oauth_token_endpoint_auth_methods_supported` (`apps/web/auth/config/features/oauth.rb:158`). `client_secret_jwt` and `private_key_jwt` are not supported in v1.

**Example insert** (operator hashes the secret out-of-band):

```sql
INSERT INTO oauth_applications (
  name, redirect_uri, client_id, client_secret, scopes,
  subject_type, id_token_signed_response_alg,
  token_endpoint_auth_method, grant_types, response_types,
  created_at
) VALUES (
  'Example RP',
  'https://app.example.com/oidc/callback',
  'example-client',
  '$2a$12$...bcrypt-hash-of-plaintext-secret...',
  'openid email profile',
  'public',
  'RS256',
  'client_secret_basic',
  'authorization_code refresh_token',
  'code',
  CURRENT_TIMESTAMP
);
```

## Supported Grants and Response Types

| Capability                | Status                                                              |
|---------------------------|---------------------------------------------------------------------|
| `authorization_code`      | Enabled, **PKCE required**                                          |
| `refresh_token`           | Enabled (rotation policy: new refresh token issued on each use)     |
| `client_credentials`      | Disabled                                                            |
| `password`                | Disabled                                                            |
| `device_code`             | Disabled                                                            |
| `urn:ietf:params:oauth:grant-type:jwt-bearer` | Disabled                                       |
| Response type `code`      | Accepted                                                            |
| Response types `token`, `id_token`, `code id_token`, hybrid, `none` | **Rejected at `/authorize`** |

Enabling `:oidc` transitively pulls in `:oauth_implicit_grant`. The DSL setter `oauth_response_types_supported %w[code]` only narrows the discovery doc — it does not gate request validation. v1 overrides `check_valid_response_type?` (`apps/web/auth/config/features/oauth.rb:178-182`) so non-`code` response types are actively rejected at `/authorize` rather than silently accepted.

## PKCE Policy

Two layers enforce PKCE `S256`-only:

1. **Gem behavior at `/authorize`**: once `:oauth_pkce` is enabled, `oauth_require_pkce` defaults to `true` and `oauth_pkce_challenge_method` defaults to `S256`. The gem rejects `plain` at `/authorize`. (See exploration notes in `apps/web/auth/docs/rodauth-oauth-exploration.md`.)
2. **DB CHECK constraint** (`apps/web/auth/migrations/014_oauth_grants_pkce_check.rb`, shipped in [#3232](https://github.com/onetimesecret/onetimesecret/issues/3232)): rejects any `oauth_grants` insert with `code_challenge_method='plain'`. NULL is permitted so non-PKCE flows can still insert.

The DB constraint exists because the gem's `/token` redemption path (`oauth_pkce.rb:75-77`) accepted `plain` if a row with that method ever appeared. The constraint makes the data layer the source of truth.

## Claim Shape

Claims emitted in ID tokens and from `/userinfo` (see `apps/web/auth/config/hooks/oauth.rb`):

| Claim                | Source                                                              |
|----------------------|---------------------------------------------------------------------|
| `sub`                | `accounts.id` (gem default)                                         |
| `email`              | `accounts.email`                                                    |
| `email_verified`     | `true` only with mailbox proof; otherwise `false` (see below)       |
| `preferred_username` | `Customer#custid` via `external_id` lookup; falls back to email     |
| `name`               | Same as `preferred_username`                                        |
| `updated_at`         | `accounts.updated_at` as NumericDate (seconds since epoch)          |
| `iss`                | `authorization_server_url` (resolved per the issuer rules above)    |
| `aud`, `iat`, `exp`, `nonce`, `acr`, `at_hash`, `c_hash` | Gem defaults              |
| `auth_time`          | **Omitted** when the account has no active session — see below      |

**`email_verified` requires mailbox proof.** The claim is `true` only when the account row is Verified (`accounts.status_id == account_open_status_value`) and the linked Customer has mailbox proof (`Customer#mailbox_verified?`) with a `verified_by` of `email`, `colonel_admin` or `cli_provision` (`OIDC_EMAIL_VERIFIED_BY` in the hooks file, the same set as `Customer::MAILBOX_VERIFIED_BY`). `invite_token` does not count. Release 0.27.0 and earlier returned the invitation token to whoever managed the invitation, so a token issued then, and any pending one not yet replaced by `bin/ots migrations rotate-pending-invitations`, was readable by the inviter as well. The stamp does not record which kind of token a signup used, so an invite signup does not prove that the invitee controls the mailbox. The management API now identifies an invitation by its membership id and returns no token. Anything else is `false`, including an account with no linked Customer or an error while looking it up. An account created through SSO opens Verified because the upstream IdP vouched for the address. That is not proof the person controls the mailbox, and some of those accounts are held unverified on purpose ([#4735](https://github.com/onetimesecret/onetimesecret/issues/4735), [#4754](https://github.com/onetimesecret/onetimesecret/pull/4754)). Such an account gets `email_verified: false` until an operator verifies the address (`bin/ots customers verify` or the colonel admin). The same goes for existing verified accounts stamped `legacy` (or with no stamp), `autoverify`, `stripe_payment` or `invite_token`, which got `true` before: `customers verify` rewrites those stamps to `cli_provision`.

**`claims` request parameter.** A client may use the OIDC `claims` parameter (OIDC Core 1.0 section 5.5) to ask for a claim by name in the ID token or from `/userinfo`. A `value` or `values` member in that request is ignored: every claim value comes from `get_oidc_param`. The gem used a requested `value` in place of ours and dropped a claim whose value was in `values`. The parameter comes from the browser at `/authorize`, so the person signing in could set `email_verified: true`, remove it, or choose their own `name` and `preferred_username`. `apps/web/auth/config/features/oauth.rb` overrides `proxy_get_param` to stop that.

**`auth_time` omission (sessionless accounts).** The gem's `id_token_claims` unconditionally writes `auth_time = get_oidc_account_last_login_at(account_id).to_i`. When the account has no row in `active_sessions`, the helper returns `nil` and `nil.to_i == 0`, which the gem then emits as `auth_time: 0` (interpreted as 1970-01-01T00:00:00Z by RP clients). OIDC Core 1.0 §2 requires `auth_time` to be the actual authentication moment, so the v1 override drops the claim when it would serialize to 0 (`apps/web/auth/config/features/oauth.rb:196-218`, fix in commit `9e83377f2`).

## Token validation

**ID token `iss` claim.** Must match the discovery `issuer` value. If you set `OAUTH_ISSUER`, RPs must discover from that exact URL (or be configured with that issuer string) — token validation will fail otherwise.

**UserInfo.** The pinned Rodauth fork verifies JWTs, including expiry.
The OAuth PASETO verifier checks the signature, key ID, issuer, audience
and validity period. Both paths check the client, subject, grant ID and
scopes against a live grant. A second grant for the same account and
client cannot substitute for a revoked grant. JWT access tokens issued
before the addition of `grant_id` are rejected. See
[`OAuthAccessTokens`](../../apps/web/auth/config/features/oauth_access_tokens.rb)
and the [lifecycle tests](../../apps/web/auth/spec/integration/oauth/oauth_idp_lifecycle_spec.rb).

## Token Lifetimes

| Setting                          | Value         | Source                                  |
|----------------------------------|---------------|-----------------------------------------|
| Authorization code TTL           | 5 minutes     | `oauth_grant_expires_in 300`            |
| Access token TTL                 | 60 minutes    | `oauth_access_token_expires_in 3600`    |
| Refresh token TTL                | 30 days       | `oauth_refresh_token_expires_in`        |
| Refresh token policy             | Rotation      | new refresh token issued per exchange   |

(`apps/web/auth/config/features/oauth.rb:137-145`.)

## Operational Notes

### Key Rotation

The issuer uses `OAUTH_JWT_RSA_PRIVATE_KEY` for ID tokens and JWT access tokens. To replace it, follow these steps.

1. Stop the application.
2. Update the env var with the new PEM.
3. Restart.

Every ID token and JWT access token issued under the previous key becomes invalid (signature verification fails against the new JWKS). Plan rotation alongside a session-flush window. Generating a new keypair in development:

```bash
bin/generate_oauth_keys
```

The env var accepts a single-line PEM with literal `\n` escapes (`bin/generate_oauth_keys` emits this form so the value fits in `.env`).

### URI Scheme Restriction

The default depends on the environment: **production defaults to `https` only**; development and test default to `http https` so localhost callbacks work. `OAUTH_VALID_URI_SCHEMES` (a space-separated list) overrides the default in any environment:

```bash
# Allow http callbacks in a non-production deployment (e.g. staging on http)
export OAUTH_VALID_URI_SCHEMES="http https"

# Force https-only even outside production
export OAUTH_VALID_URI_SCHEMES=https
```

An `http://` redirect URI is interceptable, letting an attacker steal the authorization code before PKCE verification — which is why production refuses it by default.

### Revoking a Client

Delete or null its row in `oauth_applications`. There is no admin UI in v1; operate against the database directly:

```sql
-- Permanently remove a client (cascades to its grants)
DELETE FROM oauth_applications WHERE client_id = 'example-client';

-- Revoke all live grants for a client without deleting the registration
UPDATE oauth_grants SET revoked_at = CURRENT_TIMESTAMP
WHERE oauth_application_id = (
  SELECT id FROM oauth_applications WHERE client_id = 'example-client'
);
```

### CSRF Bypass for Programmatic Endpoints

The programmatic IdP endpoints — `/auth/token`, `/auth/userinfo`, `/auth/revoke`, `/auth/jwks`, and `/auth/.well-known/*` — are exempt from OTS's Rack-level CSRF check (`Rack::Protection::AuthenticityToken`) because SP clients reach them without a browser session. PKCE, client authentication on `/token`, and Bearer authentication on `/userinfo` provide protocol-level equivalents. `/authorize` is **not** exempt — it is browser-driven (the resource owner POSTs the consent form) and keeps CSRF protection.

The exemption is **gated on `AUTH_OAUTH_ENABLED`**: when the IdP is off these paths are not mounted and receive no bypass, so an unrelated future route at one of those paths cannot silently inherit a CSRF exemption. See the `allow_if` block in `lib/onetime/middleware/security.rb`.

At the rodauth layer only `/revoke` needs an explicit `check_csrf?` override — the gem inverts RFC 7009 and would otherwise enforce CSRF on the form-encoded revoke call; see `apps/web/auth/config/features/oauth.rb`. The mount-prefix reason the gem's own per-endpoint exemptions line up with the browser-absolute path is documented in [rodauth-prefix-mismatch.md](../../apps/web/auth/docs/rodauth-prefix-mismatch.md).

## Troubleshooting

### `OAUTH_JWT_RSA_PRIVATE_KEY is not a valid RSA private key` at boot

The env var is set but does not contain a parseable RSA PEM. Common causes: the value was truncated, the `-----BEGIN/END-----` lines are missing, or a public key (not a private key) was pasted. Both forms are accepted — a raw multi-line PEM, or the escaped single-line form (`...\n...`) that `bin/generate_oauth_keys` emits — so you do not need to convert between them. Regenerate and re-paste the full block:

```bash
bin/generate_oauth_keys >> .env
```

### `OAUTH_JWT_RSA_PRIVATE_KEY must be set when AUTH_OAUTH_ENABLED=true`

The feature flag is on but no signing key is present. Generate one (above). The key is required — without it the IdP cannot sign ID tokens or JWT access tokens.

### Discovery `issuer` is wrong / SP rejects the ID token issuer

By default the `issuer` is derived as `base_url` + the auth mount prefix (e.g. `https://example.com/auth`). Behind a proxy or with a non-default external URL it can resolve to the wrong host, and SP-side issuer validation will then fail. Pin it explicitly:

```bash
export OAUTH_ISSUER=https://id.example.com/auth
```

### Refresh token is never issued

`offline_access` must survive the scope intersection. It has to be present in **all three** places: the client's `/authorize` request, the server allow-list (`oauth_application_scopes`), and the client's own `scopes` column in `oauth_applications`. Missing from any one of them and rodauth-oauth strips it, and with `:oidc` enabled no refresh token is issued.

### `/authorize` rejects a client with `invalid_request` (no PKCE)

PKCE is mandatory (`oauth_require_pkce true`): every client must send a `code_challenge` using `S256`. The `plain` method is rejected outright by migration `010`'s CHECK constraint.

### CSRF `403` on `/token`, `/userinfo`, `/revoke`, or `/jwks`

The CSRF exemption for these endpoints is gated on `AUTH_OAUTH_ENABLED`. If you see a `403` from the Rack CSRF layer, confirm the flag is actually `true` in the running process — when it is off the bypass is intentionally inactive.

### Migrations `011`/`012`/`013` fail to apply

They must run in order against the auth database (`012` creates `oauth_grants` with an FK to the `oauth_applications` table `011` creates; `013` adds a CHECK constraint to `oauth_grants`). Confirm the auth DB URL is reachable and that earlier auth migrations (`001`+) already applied. See the migration files under `apps/web/auth/migrations/`.

## Local Development

For the loopback flow that lets OTS act as both SP and IdP in a single process (no external IdP needed), see [oauth-local-development.md](oauth-local-development.md).

## Codebase Reference

| File                                                              | Role                                       |
|-------------------------------------------------------------------|--------------------------------------------|
| `apps/web/auth/config/features/oauth.rb`                          | IdP feature, prefix overrides, CSRF + response-type gates |
| `apps/web/auth/config/hooks/oauth.rb`                             | Claim mapping (`get_oidc_param`), `OAUTH_EXEMPT_PATHS` |
| `apps/web/auth/config/json_mode.rb`                               | Single owner of `only_json?` (composes OAuth + OmniAuth exemptions) |
| `apps/web/auth/initializers/seed_dev_oauth_client.rb`             | Dev SP client seeder (gated to dev/test)   |
| `apps/web/auth/migrations/012_oauth_applications.rb`              | Client registry table                      |
| `apps/web/auth/migrations/013_oauth_grants.rb`                    | Auth-code + token storage                  |
| `apps/web/auth/migrations/014_oauth_grants_pkce_check.rb`         | PKCE `plain` rejection (CHECK constraint)  |
| `bin/generate_oauth_keys`                                         | RSA keypair + dev SP secret generator      |
| `apps/web/auth/docs/rodauth-oauth-exploration.md`                 | Gem reconnaissance, feature inventory      |
| `apps/web/auth/docs/rodauth-prefix-mismatch.md`                   | URLMap prefix mismatch ADR                 |
| `apps/web/auth/docs/auth-config-one-shot.md`                      | `@configured` constraint ADR               |

## See Also

- [Local Development Loopback](oauth-local-development.md)
- [OmniAuth (SP role) Configuration](per-install-sso.md)
- [Switching to Full Auth Mode](switching-to-full-mode.md)
- [rodauth-oauth](https://gitlab.com/honeyryderchuck/rodauth-oauth)

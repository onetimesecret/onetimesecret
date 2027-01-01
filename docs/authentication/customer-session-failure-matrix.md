# Customer-session failure matrix

What each surface answers for each state of a customer session, where the
surfaces diverge, and the wire contract that now carries the verdict across
the server boundary.

- Issues: #4452 (this matrix), #4462 (`auth_status` and failure codes), #4457
  (snapshot ordering fields). Epic #4451.
- Recorded: 2026-09-18, against commit `b7f32a0af`. File and line references
  below are at that commit.
- Status of this document: it is the prose twin of an executable matrix. When
  the two disagree, the specs are right and this file is stale.

## The executable matrix

| What | Where |
|---|---|
| Matrix rows (one per state) and the shared expectations | `spec/support/customer_session_failure_matrix.rb` (`CustomerSessionFailureMatrix::STATES`) |
| Full mode: every state × every surface (44 examples) | `spec/integration/full/customer_session_failure_matrix_spec.rb` |
| Simple mode: the states that exist without an auth database (24 examples) | `spec/integration/simple/customer_session_failure_matrix_spec.rb` |
| `/auth` (Rodauth) surface: refusal bodies and codes | `spec/integration/full/auth_customer_session_evaluator_spec.rb`, `apps/web/auth/spec/integration/full_mfa/customer_session_evaluator_mfa_pending_spec.rb` |
| Snapshot ordering through the whole request | `spec/integration/full/bootstrap_snapshot_ordering_spec.rb` |
| v0.27 scenarios (#4466 rotation and cookie selection, #4467 remember-me) | `spec/integration/full/customer_session_continuation_baseline_spec.rb` |

Run them:

```bash
tests/lanes/run full-sqlite --only spec/integration/full/customer_session_failure_matrix_spec.rb
tests/lanes/run simple --only spec/integration/simple/customer_session_failure_matrix_spec.rb
```

Each example records the HTTP status, the evaluator verdict memoized for the
request, the strategy's bracket marker, the wire fields, whether any customer
identity reached the response, what happened to the active-session row (with
the SQL captured), and the request ID. No example records a credential: the
fixtures never print a password, a session ID, a cookie or a CSRF token, and
the matrix asserts the session ID is absent from every public payload.

## Surfaces

| Surface | Request | Route auth | Decides through |
|---|---|---|---|
| Protected HTML | `GET /dashboard` (`Accept: text/html`) | `sessionauth` | `BaseSessionAuthStrategy` → `Onetime::Session::CustomerSessionEvaluator` |
| Hydrated HTML | `GET /` (`Accept: text/html`) | `noauth` | `NoAuthStrategy` → evaluator → `InitializeViewVars` → serializers |
| Bootstrap | `GET /bootstrap/me` | `noauth` | same as hydrated HTML |
| Protected API | `GET /api/account/` | `sessionauth,basicauth` | `BaseSessionAuthStrategy`, then `BasicAuthStrategy` |
| `/auth` (full mode only) | e.g. `GET /auth/account` | Roda + Rodauth | `apps/web/auth/router.rb` → evaluator → `Auth::SessionRecheck` |

Since #4453 every surface reads the same verdict
(`lib/onetime/session/customer_session_evaluator.rb`), memoized once per
request. The matrix exists to keep that true.

## Wire contract

### `auth_status` — public surfaces

Hydration always answers 200. `GET /bootstrap/me` normally answers 200, but
returns a retryable 503 (with `Retry-After: 5`) when an ordered session's
snapshot metadata cannot be allocated (ADR-046 step 7). Neither surface
carries a session-failure code. They state the session through `auth_status`
(`lib/onetime/session/auth_status.rb`):

| Evaluator status | `auth_status` | `authenticated` | `awaiting_mfa` | `cust` |
|---|---|---|---|---|
| `:authenticated` | `authenticated` | `true` | `false` | object |
| `:mfa_pending` | `mfa_pending` | `false` | `true` | `null` |
| `:anonymous` | `anonymous` | `false` | `false` | `null` |
| `:rejected` | `anonymous` | `false` | `false` | `null` |
| `:unavailable` | `unavailable` | `false` | `false` | `null` |
| none (error-recovery render), session names a customer | `unavailable` | `false` | `false` | `null` |
| none (error-recovery render), otherwise | `anonymous` | `false` | `false` | `null` |

`checking` is a client-only value and is never sent. `authenticated` and
`awaiting_mfa` are computed from `auth_status` in
`Core::Views::AuthenticationSerializer`, so they cannot disagree with it. An
`authenticated` claim that lacks either the verdict projection or its customer
degrades to `unavailable`, never to a serialized identity. The deprecated
`had_valid_session` field was removed in v0.26.14 (#4468); the error-recovery
case it served is the `unavailable` row above.

### `code` and `code_scope` — refusals

A JSON refusal caused by the customer session, and a JSON 401 or 403 caused
by a rejected credential, carry two additive fields
(`lib/onetime/session/failure_code.rb`). The `code` is the evaluator reason
verbatim; there is no second vocabulary. Redirects and the existing `error`,
`message`, `error_type`, `success` and `timestamp` fields are unchanged. The
status is 401 with a `WWW-Authenticate: Session realm="onetimesecret"`
challenge, except that the two `verification_unavailable` reasons answer 503
with `Retry-After: 5` and no challenge: an outage is not a request for
credentials (`Onetime::Middleware::SessionFailureCode`, v0.26.14, #4469; see
D3 and "Evidence"). The credential 403 keeps its status and carries no
challenge either.

| Evaluator reason = `code` | `code_scope` | Marker in `message` (session-only routes) | API | Protected HTML | `/auth` router |
|---|---|---|---|---|---|
| `session_missing` | `customer_session` | `[SESSION_MISSING]` | 401 | 302 `/signin` | continues as anonymous |
| `not_authenticated` | `customer_session` | `[SESSION_NOT_AUTHENTICATED]` | 401 | 302 | continues as anonymous (see Divergence 7) |
| `awaiting_mfa` | `customer_session` | `[SESSION_AWAITING_MFA]` | 401 | 302 | 401 `error: "Authentication required"` off the MFA routes; session kept |
| `identity_missing` | `customer_session` | `[IDENTITY_MISSING]` | 401 | 302 | session destroyed; 401 `web.auth.security.session_expired` |
| `surface_mismatch` | `customer_session` | `[SESSION_SURFACE_MISMATCH]` | 401 | 302 | destroyed; 401 `session_expired` |
| `customer_not_found` | `customer_session` | `[CUSTOMER_NOT_FOUND]` | 401 | 302 | destroyed; 401 `session_expired` |
| `account_suspended` | `customer_session` | `[ACCOUNT_SUSPENDED]` | 401 | 302 | destroyed; 401 `session_expired` |
| `stale_credentials` | `customer_session` | `[SESSION_STALE_CREDENTIALS]` | 401 | 302 | destroyed; 401 `session_expired` |
| `active_session_revoked` | `customer_session` | `[SESSION_REVOKED]` | 401 | 302 | destroyed; 401 `session_expired` |
| `active_session_unavailable` | `verification_unavailable` | `[SESSION_UNVERIFIED]` | 503 `Retry-After: 5` | 302 | 503 `error_type: "SessionUnverified"`, `Retry-After: 5`; session kept |
| `customer_unavailable` | `verification_unavailable` | `[SESSION_UNVERIFIED]` | 503 `Retry-After: 5` | 302 | same as above |
| `admin_session_expired` | `admin_session` | `[ADMIN_SESSION_EXPIRED]` | 401 (`/api/colonel` only) | n/a | not reached: the router supplies no admin boundary to the evaluator |

`customer_unavailable` is also the answer when the request's surface cannot be
read. A datastore blip makes DomainStrategy classify a custom domain or a
platform subdomain `:invalid`. `Onetime::Session::Surface.match_status`
classifies that host again. If the lookup answers, the session is compared as
usual. If it fails again, the surface is unknown rather than wrong, so the
session is kept instead of being destroyed as `surface_mismatch`.

Scopes are what a client acts on:

- `customer_session`: the session was examined and is not authenticated.
  Reconcile against the server.
- `verification_unavailable`: the session could not be verified. Not a verdict
  and never a sign-out. The one scope answered 503 (with `Retry-After`)
  instead of 401.
- `admin_session`: the admin-only timeout. The customer session is untouched.
- `credential`: a credential the request presented was examined and rejected
  (#4469). Not a statement about the customer session, which may be valid;
  the form or client that sent the credential owns the message. A 401
  without a `code` still makes no statement about the customer session: a
  backend that predates this contract, or a 401 that is about neither (an
  expired SSO-linking token, `link_expired`).

### Credential codes (#4469)

The credential vocabulary lives beside the session reasons in
`lib/onetime/session/failure_code.rb` (`CREDENTIAL_REASON_SCOPES`). Each code
is no more granular than the message its path already sent, so a code never
distinguishes an unknown account from a wrong password or an unverified one.

| `code` | `code_scope` | Where | Status |
|---|---|---|---|
| `invalid_credentials` | `credential` | `POST /auth/login` (Rodauth's `no matching login` and `invalid password` alike), a passkey assertion, a second factor (`otp-auth`, `recovery-auth`, `webauthn-auth`), a password confirmation on an account route (`change-password`, `change-login`, `close-account`, `otp-setup`, `otp-disable`, `webauthn-setup`, `webauthn-remove`, `recovery-codes`), `POST /auth/reauth`, the password on `POST /auth/link-sso`, and the simple-mode `POST /auth/login` | 401 |
| `api_key_invalid` | `credential` | A rejected `Authorization` header on any `basicauth` route: wrong scheme, malformed payload, unknown account, wrong key (one code, one constant-time path) | 401 |
| `api_token_invalid` | `credential` | A `Bearer` token presented on a `pasetoauth` route (#2427) and rejected for anything but expiry: not a v4.public token, unknown signing key, bad signature, wrong audience or issuer, unsupported scope, unknown subject, or issued at or before the account's last password change, passkey removal or API key rotation (one code; the reason is in the debug log) | 401 |
| `api_token_expired` | `credential` | A `Bearer` token whose signature verified and whose `exp` has passed. Its own code because the client's answer is routine: mint a new token | 401 |
| `suspended_credentials` | `credential` | A valid API key, or the simple-mode password, on a suspended account. Only observable to a holder of the valid credential | 401 |
| `account_locked` | `credential` | `POST /auth/login` on a locked-out account (Rodauth lockout; `lockout_error_status`, rodauth 2.45.0 `lib/rodauth/features/base.rb:54`). Rodauth already answers it with its own message | 403 |
| `account_unverified` | `credential` | `POST /auth/login` on an account that has not completed verification (`unopen_account_error_status`, base.rb:81), with the generic message `config/rodauth_overrides.rb` returns; `POST /auth/sso-link-confirm` for the same account (`routes/sso_link_confirm.rb`) | 403 |
| `account_unverified` | `credential` | The simple-mode `POST /auth/login` with the correct password on an unverified account, when `AUTH_AUTOVERIFY=true`: no verification email is sent then, so the sign-in is refused. Only observable to a holder of the password | 401 |

The 403 rows are the one case the pair is rendered onto a 403: only for a
credential-scope reason, never for a bare 403 and never for a session reason.
The status and every existing field are unchanged.

Every credential 401 carries a `WWW-Authenticate` challenge, chosen by the
code that rejected the credential rather than by the route or by the
request's headers. The strategies that examine an `Authorization` header
stash the scheme they examined beside the reason
(`Onetime::Session::FailureCode.stash_scheme`, `onetime.session_failure_scheme`),
and only they do: the Basic auth strategies stash `Basic`, so
`api_key_invalid` and the `suspended_credentials` they stash are challenged
with `Basic realm="onetimesecret"`, the scheme those strategies accept and
the one the client used; `PasetoAuthStrategy` stashes `Bearer`, so
`api_token_invalid`, `api_token_expired` and the `suspended_credentials` it
stashes are challenged with the RFC 6750
`Bearer realm="onetimesecret", error="invalid_token"` (expiry adds
`error_description="The access token expired"`). Every other credential refusal
(`invalid_credentials` from Rodauth, the re-authentication and SSO-linking
routes, and `invalid_credentials`, `suspended_credentials` or
`account_unverified` from the simple-mode sign-in) is challenged with `Session realm="onetimesecret"`, as
a session refusal is, even when that request also carried an
`Authorization` header no strategy examined: a `Basic` challenge on the
response to a browser fetch opens the browser's native credentials dialog,
and the browser client never presents an `Authorization` header. See
"Evidence".

Uncoded on purpose:

- A missing `Authorization` header on a `basicauth,noauth` route is not a
  rejected credential: the request proceeds as anonymous.
- `link_expired` on the SSO-linking routes is withdrawn by those routes and
  is always uncoded. The `invalid_session` answer of `POST /auth/reauth`, the
  orphaned-session `session_expired` in `config/overrides/error_handling.rb`,
  and Rodauth's `inactive_session` 401 (a withdrawn reason) are about
  neither the session verdict nor a credential, and are uncoded unless the
  router already stashed a session reason for the request: an autologin
  session that reached them as `not_authenticated` carries that code.

How the pair gets onto the response (`Onetime::Middleware::SessionFailureCode`,
mounted once in the universal stack, annotates every surface):

- Otto session refusals: Otto renders the 401 inside the gem from the failure
  string alone. `BaseSessionAuthStrategy#failure_for` stashes the typed
  reason in the Rack env before the chain resolves, so the middleware honours
  it only when Otto's auth chain produced the response. A `sessionauth`-only
  route reached with an `Authorization` header is coded with the session
  reason: the header was never examined.
- Otto credential refusals: `BasicAuthStrategy` stashes `api_key_invalid` or
  `suspended_credentials`, and `PasetoAuthStrategy` stashes
  `api_token_invalid`, `api_token_expired` or `suspended_credentials`, only
  on the terminal failure that fails the chain closed
  (`Helpers#credentialed_failure`); on a `sessionauth,basicauth` or
  `sessionauth,pasetoauth` chain that terminal stash replaces the session
  strategy's. On the
  carve-out branch (the request also resolves a customer identity) nothing
  is stashed: the chain continues to the session-resolving strategy, and if
  the evaluator had refused that session the response carries the session
  reason, the same code that holder gets on a `sessionauth`-only route, not
  `api_key_invalid`. The simple-mode sign-in controller stashes through
  `Core::Controllers::Base#handle_form_error`.
- `/auth` session refusals: `Auth::Router#session_refusal` stashes the
  reason the router acted on (`Auth::SessionRecheck`'s where it differs
  from the evaluator's) for the four refusal bodies, and the middleware
  renders the pair, the challenge and the outage 503 onto them as it does
  on the Otto surfaces; the router merges nothing into the body itself,
  because the middleware leaves a body that already carries `code` as it
  found it, headers and status included. For a
  request with no session the router stashes the anonymous reason before
  `r.rodauth`, so a login-required refusal from Rodauth (`Please login to
  continue`) or from a custom route (`Authentication required`) carries
  `session_missing` / `not_authenticated`.
- `/auth` credential refusals: one seam, Rodauth's `set_error_reason`
  (`config/overrides/failure_code.rb`, policy in
  `Auth::CredentialFailureCode`). A rejected credential replaces the router's
  stash; `login_required` keeps it; every other Rodauth reason withdraws it.
  `POST /auth/reauth` and `POST /auth/link-sso` stash their own. The seam
  also names the Rodauth reason in the JSON error body, under `reason`, for
  the reasons in `Auth::CredentialFailureCode::BODY_REASONS`: the
  `/auth/verify-account` 401 for a key that matches no account awaiting
  verification, or one past its unverified deadline, carries
  `reason: invalid_verify_account_key` and no `code`.

The frontend's copy is `src/schemas/contracts/session-failure.ts`;
`spec/unit/onetime/session/failure_code_spec.rb` fails if the two tables
differ. Every auth and account route's declared requirement and codes are in
`spec/support/auth_route_failure_codes.rb`;
`spec/unit/onetime/session/failure_code_route_coverage_spec.rb` and
`spec/integration/full/auth_route_failure_code_coverage_spec.rb` fail on a
route that exists without a declaration.

### Snapshot ordering fields (ADR-046)

`snapshot_epoch`, `snapshot_version` and `snapshot_generated_at` are present
on a public payload only when it reports a session (`auth_status`
`authenticated` or `mfa_pending`), and are omitted, never null, otherwise. The
"Ordered" column below records this per state. A session end therefore always
reaches the client as a plain unordered payload, whatever happened to the
counter. When a payload reports a session and the pair could not be allocated,
`GET /bootstrap/me` answers 503 with `Retry-After: 5`; hydration renders
without the pair.

## The matrix

`verdict` is the evaluator status. "Row" is the effect on the
`account_active_session_keys` row. Surfaces: PH protected HTML, HH hydrated
HTML, BM `GET /bootstrap/me`, PA protected API. For PA the wire `message` is
always `[AUTH_HEADER_MISSING] No authorization header` (Divergence 1); the
session marker is the one the session strategy failed with.

| State | Surface | verdict | Status | Wire answer | Session marker | Ordered | Row | Diverges |
|---|---|---|---|---|---|---|---|---|
| `missing_anonymous` | PH | anonymous | 302 | `Location: /signin` | `SESSION_NOT_AUTHENTICATED` | – | none | |
| | HH | anonymous | 200 | `auth_status: anonymous` | – | no | none | |
| | BM | anonymous | 200 | `auth_status: anonymous` | – | no | none | |
| | PA | anonymous | 401 | `code: not_authenticated` | `SESSION_NOT_AUTHENTICATED` | – | none | D1 |
| `revoked` | PH | rejected | 302 | `/signin` | `SESSION_REVOKED` | – | none (already gone) | |
| | HH | rejected | 200 | `auth_status: anonymous` | – | no | none | D4 |
| | BM | rejected | 200 | `auth_status: anonymous` | – | no | none | D4 |
| | PA | rejected | 401 | `code: active_session_revoked` | `SESSION_REVOKED` | – | none | D1 |
| `inactive` | PH | rejected | 302 | `/signin` | `SESSION_REVOKED` | – | deleted | D2 |
| | HH | rejected | 200 | `auth_status: anonymous` | – | no | deleted | D2, D4 |
| | BM | rejected | 200 | `auth_status: anonymous` | – | no | deleted | D2, D4 |
| | PA | rejected | 401 | `code: active_session_revoked` | `SESSION_REVOKED` | – | deleted | D1, D2 |
| `absolute_expired` | PH | rejected | 302 | `/signin` | `SESSION_REVOKED` | – | deleted | D2 |
| | HH | rejected | 200 | `auth_status: anonymous` | – | no | deleted | D2, D4 |
| | BM | rejected | 200 | `auth_status: anonymous` | – | no | deleted | D2, D4 |
| | PA | rejected | 401 | `code: active_session_revoked` | `SESSION_REVOKED` | – | deleted | D1, D2 |
| `legacy_unstamped` | PH | authenticated | 200 | page | – | – | unchanged | D5 |
| | HH | authenticated | 200 | `auth_status: authenticated`, `cust` | – | yes | unchanged | D5 |
| | BM | authenticated | 200 | `auth_status: authenticated`, `cust` | – | yes | unchanged | D5 |
| | PA | authenticated | 200 | account JSON | – | – | unchanged | D5 |
| `mfa_pending` | PH | mfa_pending | 302 | `/signin` | `SESSION_AWAITING_MFA` | – | unchanged | |
| | HH | mfa_pending | 200 | `auth_status: mfa_pending`, no account fields | – | yes | unchanged | |
| | BM | mfa_pending | 200 | `auth_status: mfa_pending`, no account fields | – | yes | unchanged | |
| | PA | mfa_pending | 401 | `code: awaiting_mfa` | `SESSION_AWAITING_MFA` | – | unchanged | D1, D7 |
| `suspended` | PH | rejected | 302 | `/signin` | `ACCOUNT_SUSPENDED` | – | unchanged | D6 |
| | HH | rejected | 200 | `auth_status: anonymous` | – | no | unchanged | D4, D6 |
| | BM | rejected | 200 | `auth_status: anonymous` | – | no | unchanged | D4, D6 |
| | PA | rejected | 401 | `code: account_suspended` | `ACCOUNT_SUSPENDED` | – | unchanged | D1, D6 |
| `credential_stale` | PH | rejected | 302 | `/signin` | `SESSION_STALE_CREDENTIALS` | – | unchanged | D6 |
| | HH | rejected | 200 | `auth_status: anonymous` | – | no | unchanged | D4, D6 |
| | BM | rejected | 200 | `auth_status: anonymous` | – | no | unchanged | D4, D6 |
| | PA | rejected | 401 | `code: stale_credentials` | `SESSION_STALE_CREDENTIALS` | – | unchanged | D1, D6 |
| `tenant_surface_mismatch` | PH | rejected | 302 | `/signin` | `SESSION_SURFACE_MISMATCH` | – | unchanged | D6 |
| | HH | rejected | 200 | `auth_status: anonymous` | – | no | unchanged | D4, D6 |
| | BM | rejected | 200 | `auth_status: anonymous` | – | no | unchanged | D4, D6 |
| | PA | rejected | 401 | `code: surface_mismatch` | `SESSION_SURFACE_MISMATCH` | – | unchanged | D1, D6 |
| `authentication_database_unavailable` | PH | unavailable | 302 | `/signin` | `SESSION_UNVERIFIED` | – | unchanged | D3 |
| | HH | unavailable | 200 | `auth_status: unavailable` | – | no | unchanged | |
| | BM | unavailable | 200 | `auth_status: unavailable` | – | no | unchanged | |
| | PA | unavailable | 503 | `code: active_session_unavailable`, scope `verification_unavailable`, `Retry-After: 5` | `SESSION_UNVERIFIED` | – | unchanged | D1, D3 |
| `customer_storage_unavailable` | PH | unavailable | 302 | `/signin` | `SESSION_UNVERIFIED` | – | unchanged | D3 |
| | HH | unavailable | 200 | `auth_status: unavailable` | – | no | unchanged | |
| | BM | unavailable | 200 | `auth_status: unavailable` | – | no | unchanged | |
| | PA | unavailable | 503 | `code: customer_unavailable`, scope `verification_unavailable`, `Retry-After: 5` | `SESSION_UNVERIFIED` | – | unchanged | D1, D3 |

In simple mode there is no auth database and no active-session row, so
`revoked`, `inactive`, `absolute_expired` and
`authentication_database_unavailable` do not exist; the remaining states answer
exactly as above.

On an **active** full-mode session whose row is older than
`Onetime::Session::ActiveSessionGate::TOUCH_INTERVAL` (300 s), every surface that evaluates the
session refreshes the row's `last_use`, with one exception:
`GET /bootstrap/me` verifies the session and refreshes nothing (D8). The
full-mode spec pins both halves: hydrated HTML leaves the row `:touched`, the
bootstrap poll leaves it `:unchanged` with no write issued.

A request that is **refused** refreshes nothing on any surface, in either
mode: not `last_use`, not the sidecar's `last_activity_at`, and not the Rack
session blob's TTL.

## Divergences

**D1. On the protected API the `message` never named the session failure.**
`/api/account/` is `auth=sessionauth,basicauth`. Otto renders the last failure
in the chain, which is `BasicAuthStrategy`'s, and for a browser that is always
`[AUTH_HEADER_MISSING] No authorization header`
(otto 2.10.0, `lib/otto/security/authentication/route_auth_wrapper.rb:256-271`). Every one of
the refusals above was therefore byte-identical on the wire before #4462
except for `timestamp`, and a revocation could not be told from an outage or
from a request that never had a session. The typed reason existed only in the
server log. `code`/`code_scope` is what now carries it; `message` is
unchanged. The session marker still appears in `message` on routes whose chain
is `sessionauth` alone.

**D2. A request that finds an expired row deletes it, on every surface.**
`inactive` and `absolute_expired` reach `Onetime::Session::ActiveSessionGate#expire`
(`lib/onetime/session/active_session_gate.rb:210-218`), which deletes the row
and answers `:revoked`. A `GET /bootstrap/me` poll is enough to do it. From
then on the state is indistinguishable from `revoked`, and both answer
`active_session_revoked`. The deadline that fired is named only in the server
log line.

**D3. An outage answers 503 (API) and 302 to `/signin` (HTML), not a
verdict.** The evaluator fails closed. On the JSON surfaces the refusal is
rendered as 503 with `Retry-After: 5`, no `WWW-Authenticate`, and the same
body as before plus `code_scope: verification_unavailable`, so a client tells
an outage from a rejection by status and by scope and never treats it as a
sign-out; the session is kept. Until v0.26.13 these answered 401, because
#4462 required the existing HTTP behaviour to be preserved; #4469 moved them
in the middleware that annotates the pair (`Onetime::Middleware::SessionFailureCode`).
Protected HTML keeps its redirect: a navigation has no client to read a code,
and `/signin` is where a kept session recovers. See "Evidence" for the
standards position. The public surfaces already distinguish the case
(`auth_status: unavailable`).

**D4. Public surfaces report a rejected session as `anonymous`, with no
reason.** This is deliberate: bootstrap states identity, not diagnosis, and a
public, unauthenticated surface does not disclose why a session was refused.
The reason is in the server log under the same request ID, and on the API
`code` for a client that goes on to call a protected route.

**D5. `legacy_unstamped` authenticates without an active-session row.** A
full-mode Rack session with no `active_session_id_hmac` is exempt from the
gate, which answers `:skipped` (`active_session_gate.rb:156`,
`customer_session_evaluator.rb:20-24`). It cannot be revoked from the sessions
page. The exemption predates this work, is neither widened nor narrowed here,
and ages out with the sessions that carry it.

**D6. Public and protected Otto surfaces keep a definitively rejected session;
`/auth` destroys it.** `suspended`, `credential_stale`,
`tenant_surface_mismatch` and the other definitive rejections leave the Rack
session and its cookie in place on the four Otto surfaces, where it grants
nothing. The `/auth` router destroys the session before dispatch
(`apps/web/auth/router.rb`, the `:identity_missing … :admin_session_expired`
branch). The session is refused identically everywhere; only its cleanup
differs.

**D7. `/auth` authorizes from `account_id`, so it re-checks what the evaluator
had not reached.** Rodauth considers a session logged in when `account_id` is
present. MFA-pending and autologin sessions have that without the app-level
`authenticated` flag, and the evaluator answers them before its surface and
active-session checks. `Auth::SessionRecheck`
(`apps/web/auth/session_recheck.rb`) runs those two checks for them, so the
reason `/auth` acts on, and codes, can be `surface_mismatch` or
`active_session_revoked` where the other surfaces say `awaiting_mfa` or
`not_authenticated`.

**D8. The two public surfaces verify alike and differ in whether they count
as activity.** Until #4455 both refreshed `last_use` on an active row, so a
tab left open kept its session alive through its periodic poll. A page load
is a user action; a background poll is not. `GET /bootstrap/me` now declares
`activity=passive` in `apps/web/core/routes.txt`
(`Onetime::Session::Activity`). It runs the same SELECT, enforces both
deadlines and still removes an expired row (D2), but it moves none of the
three inactivity clocks: the active-session row's `last_use`
(`Onetime::Session::ActiveSessionGate`), the sidecar's `last_activity_at` that the admin idle
bound reads (`Operations::Sessions::TrackMetadata`), and the Rack session
blob's TTL, which is the only inactivity clock in simple mode
(`Onetime::Session::RackStore#write_session`). Hydrated HTML is unchanged. This
divergence is deliberate and stays.

Two limits are worth knowing. The verdict is memoized per request, so a
refresh skipped for a passive reader is recorded in the env and performed by
the first activity reader served from the memo; over HTTP a request is one or
the other, so this is exercised in the unit specs. And a route declaration
covers the session check only: the dashboard's five-minute receipt refresh
and the secret-links status refresh are ordinary API requests on routes that
real navigation also uses, and no route option can tell the two apart.

**D8a. A client may declare a safe request passive.** The client knows which
of its requests a timer sent, so it says so with a request header:

```
X-Session-Activity: passive
```

`Onetime::Session::Activity.passive?` honours it next to the route option, and
the three clocks above treat the request exactly as they treat the poll. The
header can only take activity away:

| Rule | Why |
|---|---|
| Only the exact value `passive` is read (case and surrounding whitespace aside). | No value can make a passive route count as activity. |
| Honoured on `GET` and `HEAD` only, as an allowlist. | A request that changes state is something a person did; `POST`, `PUT`, `PATCH`, `DELETE` and any method not listed always count. |
| Read by the activity predicate and nothing else. | Authentication, the evaluator, both deadlines, revocation and every refusal code are identical with and without it (one matrix example per state pins this). |
| A passive request still creates the session's metadata record when none exists. | The record is what lists a session for its owner and for an operator; a session that only ever declared itself passive must not be able to stay off that list. |

What a caller gains by sending it is an earlier end to its own session, so the
server does not need to trust it and nothing is gained by forging it. One
cost is accepted: a passive request does not refresh the metadata record, so
the session list's last-activity time and country do not move for it. That is
the same for the route-declared poll. There is no CORS layer in this
application (the client is same-origin), so no allowed-headers list needs the
name; a deployment that adds a cross-origin gateway in front must allow
`X-Session-Activity` or the timers will count as activity again, which is the
safe direction.

Each poll that carries a session claim writes one `Bootstrap verification`
line (Session logger, info) with `passive`, the verdict, the queries and
writes issued against the active-session table, and the request id. A
passive poll of a live session reads `active_session_queries: 1,
active_session_writes: 0`. Pinned by
`spec/integration/full/passive_verification_spec.rb` and its simple-mode
twin.

## The reported incident

The report: an authenticated user was shown as signed out, or bounced to
sign-in, while the session was still valid on other requests.

What the evidence supports, and what it does not:
[ADR-045](../adr/adr-045-prioritizing-work.md) records that the captures "omit
the bootstrap body and subsequent API refusal reason" and that the evidence
"does **not** establish which strict-session check rejected the captured
request". The captures are not in the repository or in the issues. With D1 in
view, that gap was structural: on a `sessionauth,basicauth` route the wire
response could not have named the check even if the body had been captured.
**This document therefore does not name a single rejection path.** It names
the candidate set, each reproducible through a matrix state, and what would
discriminate between them.

Server-side candidates — a check that refuses a session the user believes is
valid:

| Candidate | Where | Matrix state | Why it fits |
|---|---|---|---|
| Inactivity or lifetime deadline fired on a poll | `active_session_gate.rb:171-172` → `expire` `:210-218` | `inactive`, `absolute_expired` | Deletes the row on whichever request arrives first, including a background poll; every later request is `revoked` (D2). Looks like a spontaneous sign-out. |
| Row absent | `active_session_gate.rb:170` → `revoked` `:225-228` | `revoked` | "Sign out everywhere", an operator, or Rodauth's sweep. |
| Auth database could not answer | `active_session_gate.rb:176-177` → `unavailable` `:252-256`; `customer_session_evaluator.rb:156-157` | `authentication_database_unavailable` | Transient; refuses with the same wire response as a rejection (D1, D3), and the session is valid again on the next request. Best fit for "valid on other requests". |
| Customer store could not answer | `customer_session_evaluator.rb:184-203` | `customer_storage_unavailable` | Same shape as above. |
| Request surface could not be read | `Onetime::Session::Surface.match_status` | `customer_storage_unavailable` | Same shape as above. Until #4450, a blip on a custom-domain or subdomain host destroyed the session as `tenant_surface_mismatch`, a real sign-out. |
| Tenant surface did not match | `customer_session_evaluator.rb:139` | `tenant_surface_mismatch` | A session established on one host presented on another refuses there and only there. |
| Credential watermark | `customer_session_evaluator.rb:148`, `:205-210` | `credential_stale` | A password change or a passkey removal elsewhere invalidates this session. |

A seventh mechanism was found later, by the first real run of the #4459
browser tests, and runs the OTHER way (a signed-out user still shown as signed
in, then refused):

| Candidate | Where | Reproduced by | Why it fits |
|---|---|---|---|
| Logout undone by an in-flight request | `apps/web/core/controllers/authentication.rb` `#logout` cleared the Rack session only; the store is last-writer-wins (`lib/onetime/session/rack_store.rb` `#write_session`) and every response re-sends the cookie | `spec/integration/full/logout_ends_active_session_spec.rb`; `e2e/auth/session-consistency.spec.ts` "a session ended outside the tab" | A request that loaded the session before `GET /logout` and committed after it wrote the whole blob back under the old id and re-installed the old cookie. The active-session row had never been removed, so the copy was a valid session: observed as `/api/organizations` 401, then `GET /bootstrap/me` `authenticated`, 30 ms after the logout. Tabs of one browser then disagree about whether the user is signed in. Fixed twice over. Logout removes the row first (`Onetime::Session::ActiveSessionGate.end_session`), so in full mode a copy is refused as `active_session_revoked`. And every path that deletes a session blob first sets a one-hour ended-marker (`Onetime::Session::Ended`, key `ended_sid:<HMAC of the id>`), which `#write_session` looks for after its own `SET`: a late write is taken back out, reported as not saved, and sends no cookie. That covers what the row cannot: simple mode, which has no row, and a single-session revoke (`Operations::Sessions::RevokeForCustomer`, `DeleteSession`), which deletes the blob and leaves the row in both modes. The marker is also read after the `GET` of `#find_session`, so the copy signs nobody in while it exists, and `#delete_session` (with `renew`) and `Onetime::Session::Rotation.rotate!` do not move a signed-in session to a new id when another request ended the old one, before the renewal or before the new id is written. An end of the old id that arrives after the new id was written does not reach the new session. The exception is a logout in full mode that loaded the session before the renewal: it removes the row. `spec/integration/simple/logout_write_back_spec.rb` holds a real request open across the logout and across a revoke. |

Client-side amplifiers — code that turns one refusal, or one failed poll, into
a signed-out UI (unchanged since `56a95f8b6`; addressed by #4456, #4458,
#4459, #4460):

| Amplifier | Where | Effect |
|---|---|---|
| Applies `authenticated: false` in place | `src/shared/stores/authStore.ts:323-328` | Any poll that answers `authenticated: false` — including the transient outage rows, which answered exactly that before `auth_status` existed — flips the UI to signed-out with the session intact. |
| Client-only logout after three failed polls | `src/shared/stores/authStore.ts:349-350` | Three network or 5xx failures sign the user out locally; the server session is untouched. |
| Unconditional refresh on mount | `src/shared/components/layout/MastHead.vue:251-257` | A second `/bootstrap/me` on every page load, racing hydration, doubling exposure to the two rows above. |
| Session resurrection from `sessionStorage` | `src/shared/stores/authStore.ts:227-265` | `ots_auth_state` plus `had_valid_session` restores "authenticated" on an error page without a server statement. |

What would single one out: the refusal's request ID joined to the server log.
Every candidate logs a distinct line (`[active_session_gate] … inactivity
deadline`, `… no active-session row`, `… authdb unreachable`,
`[auth_strategy] Failed to load customer`,
`[SessionSurface] Could not re-classify an :invalid request`,
`:session_surface_mismatch`). From
this release the API response also carries `code`, so a browser capture alone
is enough.

Given "still valid on other requests", the transient rows
(`active_session_unavailable`, `customer_unavailable`) combined with the first
client amplifier are the most likely mechanism: before #4462 an outage poll
answered `authenticated: false` and the client applied it. That is an
inference from the matrix, not a finding from the captures.

## v0.27 scenarios

Recorded as a baseline so #4466 and #4467 start from observed behaviour, in
`spec/integration/full/customer_session_continuation_baseline_spec.rb`:

- **Rotation and cookie selection (#4466):** login rotates the anonymous
  session ID away and destroys the old blob. A request that carries duplicate
  `onetime.session` cookies is refused with `403` in either order, by
  `Onetime::Middleware::CookieTossing` (`site.middleware.cookie_tossing`,
  default on since 2026-09-28); before that the first cookie on the request
  was used. The refusal runs above `Onetime::Session::RackStore` and sets no session
  cookie, only the clears. Completing the second factor rotates the ID again and carries the
  session data (without the CSRF secrets), the active-session row and the
  sidecar values across
  (`Onetime::Session::Rotation`, called from `after_two_factor_authentication`;
  `apps/web/auth/spec/integration/full_mfa/mfa_session_rotation_spec.rb`).
  The login above is the full-mode one. Unreleased (not in v0.26.15 or
  earlier): simple-mode password sign-in and the colonel step-up now also
  start a new ID (`spec/integration/simple/login_session_rotation_spec.rb`,
  `spec/integration/full/colonel_elevation_session_rotation_spec.rb`). The
  state of each establishment path is listed in the rollout doc
  ([session-consistency-rollout.md](./session-consistency-rollout.md),
  "Session-id renewal by path").
- **Remember-me continuation (#4467):** the baseline first pinned that
  Rodauth's remember credential outlived an active-session revocation. That
  mechanism is gone. The remember-me checkbox now extends the session itself
  (`Onetime::Session::RememberMe`, `lib/onetime/session/remember_me.rb`): the login
  stamps `remember_until` on the Rack session and, in full mode, on the
  active-session row (`apps/web/auth/config/features/remember_me.rb`), and
  Rodauth's `remember` feature is not enabled. There is one Rack session and
  one row, so revoking the row ends the remembered session like any other.
  The spec's `remember-me continuation revocation (#4467)` example asserts
  that after `active_session_rows.delete` the API answers 401, no
  `_remember` cookie exists, and `account_remember_keys` holds no row for
  the account.

## Security findings

The matrix was run looking for session fixation, authorization bypass and
credential disclosure. None was reproduced:

- No refused or unavailable state exposes `cust`, `custid`, `email` or the
  customer's external ID on any surface (asserted per cell).
- No public payload contains the session ID; `snapshot_epoch` is a keyed
  digest of it under a domain of its own and is not the colonel revoke handle
  (asserted).
- No compatibility path promotes a payload: the serializer derives both
  booleans from `auth_status`, and `effectiveAuthStatus()` in
  `src/schemas/contracts/bootstrap.ts` reads a payload without `auth_status`
  from the booleans, which can only withhold.
- Login rotates the session ID (baseline spec, full mode).

One finding came from the browser run rather than the matrix: `GET /logout`
could be undone by a request already in flight (see "The reported incident",
seventh mechanism). It is not fixation or bypass by a third party (the copy
is the user's own session, in their own browser), but a logout that does not
reliably end the session is a session-management defect (ASVS 7.4.1), and it
is fixed in both authentication modes in this release (`RISK-2026-09-19-01`).

Two observations that are not vulnerabilities are recorded as D1 (loss of the
refusal reason on the wire, fixed here) and in "Evidence" (no
`WWW-Authenticate` on the 401, fixed by #4469 in v0.26.14).

## Evidence

Per [ADR-048](../adr/adr-048-evidence-basis-for-security-decisions.md). Each
passage was read in the cited source on 2026-09-18 unless the passage says
otherwise.

**Session refusals answer 401.**
[RFC 9110 §15.5.2](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.2):
"The 401 (Unauthorized) status code indicates that the request has not been
applied because it lacks valid authentication credentials for the target
resource. The server generating a 401 response MUST send a WWW-Authenticate
header field (Section 11.6.1) containing at least one challenge applicable to
the target resource." A request whose session is missing, rejected or revoked
lacks valid credentials, so 401 is the matching status.

**Every annotated 401 carries a challenge.**
[RFC 9110 §11.6.1](https://www.rfc-editor.org/rfc/rfc9110.html#section-11.6.1):
"The "WWW-Authenticate" response header field indicates the authentication
scheme(s) and parameters applicable to the target resource." and "A server
generating a 401 (Unauthorized) response MUST send a WWW-Authenticate header
field containing at least one challenge."
[§11.1](https://www.rfc-editor.org/rfc/rfc9110.html#section-11.1): "It uses a
case-insensitive token to identify the authentication scheme" and "Aside from
the general framework, this document does not specify any authentication
schemes."
[§11.5](https://www.rfc-editor.org/rfc/rfc9110.html#section-11.5): "The "realm"
authentication parameter is reserved for use by authentication schemes that
wish to indicate a scope of protection." These three passages were read on
2026-09-28 in the HTTP Working Group's editors' source for RFC 9110
(`httpwg/http-core`, `draft-ietf-httpbis-semantics-latest.xml`), because
rfc-editor.org was not reachable from the working environment; the §15.5.2
and §15.6.4 text in that source matches the passages recorded here from the
RFC on 2026-09-18. *OTS choice for v0.26.14 (#4469):* every 401 the middleware
annotates carries `WWW-Authenticate`
(`Onetime::Middleware::SessionFailureCode`). A cookie session has no
registered scheme, so its challenge is the application's own token,
`Session realm="onetimesecret"`, which the framework's `token` grammar
permits and which no browser acts on. It is never `Basic` on a session
refusal, including on a `sessionauth,basicauth` route: a browser opens its
native credentials dialog on a same-origin fetch response that carries a
`Basic` challenge, and the header the route would also accept was never
examined. A credential a Basic auth strategy rejected (`api_key_invalid`,
or `suspended_credentials` from that strategy, known by the scheme the
strategy stashes beside the reason) is challenged with
`Basic realm="onetimesecret"`, the scheme the resource accepts and the
client used; the choice never reads the request's own headers. The realm is
one fixed value: the header is read by machines,
and a per-host value would have to be quoted from the request. A challenge
an app already set is kept. Before v0.26.14 the session 401 (rendered by Otto)
and the `/auth` 401s sent no `WWW-Authenticate`; #4462 required the existing
HTTP behaviour to be preserved, so the deviation was recorded here until
#4469 closed it.

**An outage is not a credential failure: it answers 503, and the scope says
so.** [RFC 9110 §15.6.4](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.4):
"The 503 (Service Unavailable) status code indicates that the server is
currently unable to handle the request due to a temporary overload or
scheduled maintenance, which will likely be alleviated after some delay." By
that text 503 describes `active_session_unavailable` and
`customer_unavailable`, and 401 does not: the session was not found to lack
valid credentials, it was not examined. *OTS choice for v0.26.13:* keep 401
(D3) because #4462 forbade changing statuses in that release, and mark the
refusals `code_scope: verification_unavailable` so clients do not treat them
as a sign-out. *OTS choice for v0.26.14 (#4469):* the JSON surfaces (the
protected API and `/auth`) answer both reasons 503 with `Retry-After: 5`
(delay-seconds, §10.2.3 below, the value `GET /bootstrap/me` uses) and the
same body plus the pair, so a client tells this 503 from any other by
`code_scope`; no `WWW-Authenticate`, since a 503 is not a request for
credentials. Protected HTML keeps its 302. Every other scope keeps 401. A
client that keys the scope off a 401 alone (a frontend from before v0.26.14)
sees the 503 as an ordinary failed call and reconciles nothing; it is not
signed out.

**`GET /bootstrap/me` answers 503 with `Retry-After` when ordering cannot be
allocated.** RFC 9110 §15.6.4, continuing: "The server MAY send a Retry-After
header field (Section 10.2.3) to suggest an appropriate amount of time for the
client to wait before retrying the request."
[§10.2.3](https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.3): "When
sent with a 503 (Service Unavailable) response, Retry-After indicates how long
the service is expected to be unavailable to the client." and "The Retry-After
field value can be either an HTTP-date or a number of seconds to delay after
receiving the response." *OTS choice:* 5 seconds, as delay-seconds.

**Bootstrap and personalized HTML are `private, no-store`, including the 503.**
[RFC 9111 §5.2.2.5](https://www.rfc-editor.org/rfc/rfc9111.html#section-5.2.2.5):
"The no-store response directive indicates that a cache MUST NOT store any
part of either the immediate request or the response and MUST NOT use the
response to satisfy any other request."
[§4.2.2](https://www.rfc-editor.org/rfc/rfc9111.html#section-4.2.2): "a cache
MAY assign a heuristic expiration time when an explicit time is not
specified". Without the header a bootstrap response may be reused, which is
one of the replay causes ADR-046 lists.
[OWASP ASVS 5.0.0 requirement 14.3.2](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x23-V14-Data-Protection.md):
"Verify that the application sets sufficient anti-caching HTTP response header
fields (i.e., Cache-Control: no-store) so that sensitive data is not cached in
browsers." *OTS choice (#4461):* the same value is the default for every
response the `/auth` app finishes (`plugin :default_headers` in
`apps/web/auth/router.rb`), since it answers nothing but authentication
state; a route that sets its own policy keeps it. JSON API responses under
`/api` default to `Cache-Control: private, no-store` through
`Onetime::Middleware::ApiCachePolicy` (RISK-2026-09-19-03); a route that
already set its own `Cache-Control` keeps it.

**An inactivity timeout has to measure inactivity.**
[OWASP ASVS 5.0.0 requirements 7.3.1 and 7.3.2](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x16-V7-Session-Management.md#v73-session-timeout):
"Verify that there is an inactivity timeout such that re-authentication is
enforced according to risk analysis and documented security decisions." and
"Verify that there is an absolute maximum session lifetime such that
re-authentication is enforced according to risk analysis and documented
security decisions." *OTS choice (#4455):* a timer-driven session check is
not user activity, so it verifies and moves no inactivity clock (D8); the
absolute lifetime is enforced by the same query and no request can move it.
The standard does not say which requests count as activity; treating the
poll as passive is this project's decision, recorded here. *OTS choice
(`RISK-2026-09-19-04`):* the same reasoning covers the client's other timers,
which the server cannot tell from navigation, so the client declares them
with `X-Session-Activity: passive` (D8a). The declaration is accepted
because it can only shorten the session of the caller that sends it: it is
ignored on every state-changing method and is no input to authentication.
Without it a tab left on the dashboard never reached the inactivity timeout
that 7.3.1 asks for.

**A terminated session must stop working everywhere, and ordering must not be
able to delay that.**
[OWASP ASVS 5.0.0 requirement 7.4.1](https://github.com/OWASP/ASVS/blob/v5.0.0/5.0/en/0x16-V7-Session-Management.md#v74-session-termination):
"Verify that when session termination is triggered (such as logout or
expiration), the application disallows any further use of the session. For
reference tokens or stateful sessions, this means invalidating the session
data at the application backend." The backend half is the evaluator and the
active-session gate. *OTS choice:* the ordering pair is attached only to a
payload that reports a session, and `GET /bootstrap/me` never answers 503 for
a payload that reports none, so an ordering failure cannot withhold a session
end from the client.

**The epoch is a truncated HMAC of the session ID.**
[RFC 2104 §5](https://www.rfc-editor.org/rfc/rfc2104.html#section-5): "We
recommend that the output length t be not less than half the length of the
hash output (to match the birthday attack bound) and not less than 80 bits".
HMAC-SHA256 truncated to 128 bits meets both bounds. *OTS choices:* the key is
the application secret; the domain string `bootstrap-snapshot-epoch:v1` is
separate from `SessionMetadata::HANDLE_DOMAIN` so the value published to the
tab is not the identifier the colonel revoke endpoint accepts.

**Judgment, no source determines it:** reporting a rejected session as
`anonymous` on public surfaces (D4) while giving the typed `code` on the
protected API. No standard read for this work addresses how much a refusal
should explain. The reasoning: the public surfaces answer any visitor and
should not describe account state; the API `code` is returned only to a
request that already presented the session cookie, names no account, and
distinguishes nothing an attacker could not already observe from the 401
itself. Codes such as `account_suspended` are reached only past the
`authenticated == true` check, that is, by the holder of a session that was
valid.

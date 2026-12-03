# Accepted Security Risk Exceptions

One accepted security-risk exception is recorded as of 2026-12-03.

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


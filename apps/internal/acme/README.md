# Internal ACME Application

Domain validation endpoint for [Caddy's on-demand TLS](https://caddyserver.com/docs/automatic-https#on-demand-tls). Caddy calls this before issuing certificates to verify the domain is registered and DNS-verified in our system.

## Running

The endpoint runs in one of two ways. Both serve the same application and the same checks.

**Mounted in the main process** (the usual setup). With `ACME_ENDPOINT_ENABLED=true` the application registry (`apps/**/application.rb` glob) loads it and mounts it at `/api/internal/acme` inside the main Rack process, on the main application's port:

```bash
# Starts all apps including ACME, default port 3000
ACME_ENDPOINT_ENABLED=true puma -e development -p 3000 config.ru
```

The endpoint is then available at `http://127.0.0.1:3000/api/internal/acme/ask`. `listen_address` and `port` are not used in this mode.

**Standalone**, with its own runner: `apps/internal/acme/config.ru`. It loads the application directly, so it runs whether or not `features.domains.acme.enabled` is set:

```bash
rackup apps/internal/acme/config.ru -o 127.0.0.1 -p 12020
```

Pass `-o` and `-p` every time. rackup chooses the bind address before it evaluates `config.ru`, so it never reads `listen_address` or `port`, and without the flags it binds `0.0.0.0:9292` outside development. `config.ru` logs the configured values as the expected bind.

The standalone runner maps the application at `/api/internal/acme`, the same prefix as in the main process, so the URLs below are the same in both modes. Before that it served `/ask` and `/events` at the root, where the universal middleware's CSRF check refused `POST /events` with 403, and it did not boot at all without the main process's middleware loaded.

Point Caddy's permission endpoint at whichever of the two you run (see [Caddy Integration](#caddy-integration)). Caddy and the endpoint must share a network namespace (same host or same container). Standalone on loopback is the stronger isolation: the public proxy never routes to that port. Mounted in the main process, `/api/internal/acme` is also reachable through the public proxy, so block it there as well (see below).

## Endpoint

```
GET /api/internal/acme/ask?domain=example.com
```

| Parameter | Required | Default | Description |
|-----------|----------|---------|-------------|
| `domain` | yes | — | The domain to validate |

| Status | Meaning |
|--------|---------|
| 200 | Domain allowed — issue certificate |
| 400 | Missing `domain` parameter |
| 401 | Not a direct local call (non-loopback peer, or a forwarding header present) |
| 403 | Domain not found or not verified |

Each refusal is logged at warning level with the name and the reason: `unknown` (no custom domain by that name), `no_organization`, `unverified`, `no_challenge`, `not_resolving`, or `error (<class>)` when the datastore lookup failed. Caddy asks on every handshake for a name without a certificate, so in each process and minute a name is written once for each reason it is refused with, and at most 20 lines are written for `unknown` names and 20 more for the other reasons together. A scan of random names therefore does not use up the lines for refused custom domains. The rest are logged at debug and counted, and the count is written with the first refusal after the minute is up. A lookup error is logged at debug only, so an outage does not write one error line per request.

### Certificate events

```
POST /api/internal/acme/events
```

Caddy reports the outcome of each certificate order or renewal as an event. The edge forwards `cert_failed` and `cert_obtained` here (see [Certificate events](#certificate-events-1) below), and the app records them on the domain (`CustomDomain::CertificateIssuance`). The domain page in the dashboard shows the current failure as a reason category taken from the ACME problem type (CAA, rate limit, rejected name, DNS, validation, other) with a hint. The colonel console's domain detail and the app log get the error text as Caddy reported it, which can name CA account URLs or internal addresses and is never sent to the domain owner. Caddy reports only the last issuer's error when it tried several (Let's Encrypt, then ZeroSSL); `issuers` lists them.

After a failed order against Let's Encrypt production, CertMagic retries on Let's Encrypt staging until staging succeeds, and Caddy reports each retry as a `cert_failed` under the production issuer. The app does not count a failure whose error names a CA (`(ca=<directory URL>)`) that is not among `issuers`, and logs it at warning level as not counted; the production failure before it is already recorded. A failure counts whenever this cannot be told: no CA in the error, no issuers, or a CA URL that cannot be read. With several issuers and the Let's Encrypt issuer last, a retry in which the other issuer failed too is skipped with it, so the attempt count can run low.

Form-encoded body:

| Parameter | Required | Description |
|-----------|----------|-------------|
| `event` | yes | `cert_failed` or `cert_obtained` |
| `domain` | yes | The name the certificate was for (`{event.data.identifier}`) |
| `error` | no | The error Caddy reported (`{event.data.error}`), stored as one line of at most 1,000 characters without control or format characters |
| `issuers` | no | The issuers Caddy tried (`{event.data.issuers}`) |
| `renewal` | no | `true` when the attempt was a renewal (`{event.data.renewal}`) |
| `at` | no | Caddy's event time in milliseconds (`{event.time_unix}`). Used when within the last day; otherwise the app's clock. Keeps a late event from overriding a newer one |

| Status | Meaning |
|--------|---------|
| 204 | Recorded, or ignored because the name is not a custom domain (Caddy also reports the install's own site names) |
| 400 | Missing `domain`, or another event |
| 401 | Not a direct local call (same gate as `/ask`) |
| 500 | The datastore failed; the event is lost |

A failure stays on the domain until Caddy reports a later success, or until the TLS probe sees a new certificate (not the one it showed when the failure arrived) whose notBefore is after the failure, less an hour for CAs that backdate; the probe then records that recovery, so a later failed handshake does not bring the failure back. A failed renewal stays visible while the old certificate is still being served. Events are ordered by Caddy's time to the millisecond, a redelivered event counts once, and the attempt count covers only attempts after the last success. The record is kept in its own keys, not the domain hash, so a verification run that saves a copy it loaded earlier cannot erase it, and an event that arrives after the domain was deleted writes nothing.

## Security

- **Direct local calls only**: `LocalhostOnly` admits a request only when the TCP peer is loopback (127.0.0.1, ::1, ::ffff:127.0.0.1) **and** the request carries no forwarding header (`X-Forwarded-For`, `X-Real-IP`, `Forwarded`, `X-Forwarded-Host`, `Via`, CDN client-address headers such as `CF-Connecting-IP`, and the rest of `Otto::Utils::RELAY_MARKER_HEADERS` and `VENDOR_CLIENT_ADDRESS_HEADERS`). The peer is the raw socket peer, not the client address resolved from forwarded headers, so trusted-proxy settings never widen it. Caddy's permission request is a plain GET with no forwarding headers. Caddy's `reverse_proxy` always adds `X-Forwarded-For`, so a request it relays over loopback is refused; nginx and HAProxy add such headers only when configured to, and a TCP-level forwarder (socat, stunnel, `ssh -L`, `kubectl port-forward`) adds none. The header check therefore does not replace isolation: run the standalone app on loopback, or block the path at the proxy as below.
- **Fail-closed**: Database errors return 403 (no certificate issued)
- **DNS ownership required**: Only domains with `ready?` status (DNS TXT verified) that are authorized to be served (`serving_authorized?`; a record with no organization never is) are allowed. Under the `caddy_on_demand` strategy the application checks the TXT challenge record with its own DNS lookup (`lib/onetime/domain_validation/txt_verifier.rb`). Caddy completing the ACME challenge is not an ownership check. `ready?` also requires `resolving`, which the same strategy sets from its own A/AAAA lookup (`lib/onetime/domain_validation/tls_probe.rb`); it does not wait for a certificate to exist.
- **No bypass parameter**: the endpoint ignores `check_verification`. It was removed from the HTTP interface so a local process cannot skip the ownership check through the query string.

### Blocking external access at the reverse proxy

When `ACME_ENDPOINT_ENABLED=true` the endpoint is mounted at `/api/internal/acme` inside the main Rack process, and when that process runs behind Caddy the path is publicly routable unless explicitly blocked. Block it at the proxy layer as well, so a misconfigured or removed middleware never exposes the endpoint. `etc/examples/Caddyfile-example` includes this block in its `onetime-root` snippet:

```caddyfile
# Block external access to internal ACME endpoint.
# Caddy's on_demand_tls permission check calls the backend directly,
# bypassing these route rules, so this block is safe to add.
@internal_acme path /api/internal/acme /api/internal/acme/*
handle @internal_acme {
	respond 404
}
```

Use a `handle` block rather than a bare `respond`: Caddy runs `respond` after `handle`, so a catch-all `handle { reverse_proxy ... }` in the same site would answer first and the block would never fire.

Caddy's `on_demand_tls { permission http ... }` (and the older `ask`) makes direct HTTP calls to the backend that bypass Caddy's own routing rules. Adding this block does not affect certificate validation.

## Configuration

```yaml
# etc/config.yaml
domains:
  validation_strategy: caddy_on_demand
  acme:
    enabled: true
    listen_address: 127.0.0.1  # standalone mode only
    port: 12020                # standalone mode only
```

Environment variables: `ACME_ENDPOINT_ENABLED`, `ACME_LISTEN_ADDRESS`, `ACME_PORT`.

## Caddy Integration

```caddyfile
on_demand_tls {
  # Mounted in the main process: the main application's port
  permission http http://127.0.0.1:3000/api/internal/acme/ask
  # Standalone: listen_address and port
  # permission http http://127.0.0.1:12020/api/internal/acme/ask
}
```

`permission http <url>` is the current spelling. The older `ask <url>` builds the same `http` permission module, so a Caddyfile still using it behaves the same; Caddy marks `ask` deprecated. Caddy adds `?domain=<name>` to the URL (keeping any query already there) and allows the certificate only on a 2xx answer.

The endpoint always enforces DNS verification: only domains whose TXT challenge record has been verified get certificates. There is no query parameter to skip it.

### Certificate events

Caddy's events app emits `cert_failed` and `cert_obtained`. Stock Caddy has no handler that sends an event over HTTP, so forwarding needs a handler module in the build. The Caddy build used on the hosted edge includes `ots_cert_report` (`events.handlers.ots_cert_report`), which posts the form described under `POST /api/internal/acme/events`:

```caddyfile
{
	events {
		on cert_failed ots_cert_report http://127.0.0.1:12020/api/internal/acme/events
		on cert_obtained ots_cert_report http://127.0.0.1:12020/api/internal/acme/events
	}
}
```

It reads the event data when Caddy emits it and delivers in the background, so issuance never waits on the app. It retries connection errors and 5xx answers a few times with backoff and does not retry 4xx. It uses no proxy and sends no forwarding header, so `LocalhostOnly` admits it. Use the same address as the permission endpoint. A Caddy build without the module refuses a config that names it; leave the block out. Any other handler works if it posts the same fields from a direct local connection.

## Testing

### RSpec

The spec file at `spec/application_spec.rb` covers domain validation, error handling,
`LocalhostOnly` middleware, and routing. Specs are tagged `acme_integration: true` and
run as part of the standard test suite (via `spec:apps:all` and the dedicated `spec:acme` task).

```bash
# Run ACME specs directly
bundle exec rspec apps/internal/acme/spec/application_spec.rb

# Run via dedicated rake task
bundle exec rake spec:acme

# Also included in the full app specs run
bundle exec rake spec:apps:all
```

The specs mock `Onetime::CustomDomain` and stub `MiddlewareStack.configure`, so no
live database is needed. They do require `spec_helper` for the OT logging environment
(`OT.ld`, `OT.info`, `OT.le`).

### Real issuance against Pebble: `bin/acme-pebble`

The specs above bypass the universal middleware stack and post events by hand. `bin/acme-pebble` (`tools/acme-pebble/README.md`) runs the whole path on loopback instead: an ots-caddy build with on-demand TLS and the `ots_cert_report` handler, [Pebble](https://github.com/letsencrypt/pebble) as the CA, this endpoint mounted in the main process (or standalone with `--standalone`), and a throwaway Valkey. It checks that a ready domain gets a certificate and the app records `cert_obtained`, that a name the CA refuses and a challenge that cannot be answered show as `rejected` and `validation` failures, that a later success clears the failure, and that unknown or unverified names are refused before any order.

```bash
bin/acme-pebble --caddy /path/to/ots-caddy          # or --caddy-src <monorepo>/debs/ots-caddy/src
```

### Manual curl

```bash
# Verified domain → 200
curl "http://127.0.0.1:3000/api/internal/acme/ask?domain=your-domain.com"

# Missing param → 400
curl "http://127.0.0.1:3000/api/internal/acme/ask"

# Unknown domain → 403
curl "http://127.0.0.1:3000/api/internal/acme/ask?domain=nonexistent.example.com"

# Unverified but registered domain → 403
curl "http://127.0.0.1:3000/api/internal/acme/ask?domain=pending.example.com"
```

## Architecture

```
Caddy TLS request
  → on_demand_tls permission check
    → LocalhostOnly middleware (401 unless a direct local call)
      → AskHandler (parses domain)
        → Application.domain_allowed?(domain)
          → CustomDomain.load_by_display_domain
            → nil? → 403 Forbidden
            → custom_domain.serving_authorized? && custom_domain.ready?
              (has an organization, DNS TXT verified?)
              → 200 OK / 403 Forbidden

Caddy certificate event (cert_failed, cert_obtained)
  → events handler (ots_cert_report) posts a form
    → POST /api/internal/acme/events
      → LocalhostOnly middleware (401 unless a direct local call)
        → EventsHandler
          → CustomDomain.record_for_display_domain (204, nothing recorded, if none)
          → record_certificate_failure! / record_certificate_obtained!
            → 204 No Content
```

The app implements `should_skip_loading?` — it only loads when `features.domains.acme.enabled` is `true` in config. It uses `Rack::CommonLogger` in development (not the main app's `RequestLogger`) to stay self-contained.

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

**Standalone**, with its own runner: `apps/internal/acme/config.ru`. It loads the application directly, so it runs whether or not `features.domains.acme.enabled` is set, and binds to `listen_address` and `port` (default `127.0.0.1:12020`):

```bash
rackup apps/internal/acme/config.ru
rackup apps/internal/acme/config.ru -o 127.0.0.1 -p 12020
```

Point Caddy's permission endpoint at whichever of the two you run (see [Caddy Integration](#caddy-integration)).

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
| 401 | Request not from localhost |
| 403 | Domain not found or not verified |

## Security

- **Localhost-only**: `LocalhostOnly` middleware rejects non-loopback IPs (127.0.0.1, ::1, ::ffff:127.0.0.1)
- **Fail-closed**: Database errors return 403 (no certificate issued)
- **DNS ownership required**: Only domains with `ready?` status (DNS TXT verified) that are authorized to be served (`serving_authorized?`; a record with no organization never is) are allowed. Under the `caddy_on_demand` strategy the application checks the TXT challenge record with its own DNS lookup (`lib/onetime/domain_validation/txt_verifier.rb`). Caddy completing the ACME challenge is not an ownership check. `ready?` also requires `resolving`, which the same strategy sets from its own A/AAAA lookup (`lib/onetime/domain_validation/tls_probe.rb`); it does not wait for a certificate to exist.
- **No bypass parameter**: the endpoint ignores `check_verification`. It was removed from the HTTP interface so a local process cannot skip the ownership check through the query string.

### Blocking external access at the reverse proxy

The ACME endpoint is auto-mounted at `/api/internal/acme` inside the main Rack process. When the main process runs behind Caddy, this path is publicly routable unless explicitly blocked. As defense in depth — even with `LocalhostOnly` middleware active — block the path at the proxy layer so that misconfigured or removed middleware never exposes the endpoint:

```caddyfile
# Block external access to internal ACME endpoint.
# Caddy's on_demand_tls permission check calls the backend directly,
# bypassing these route rules, so this block is safe to add.
@internal_acme path /api/internal/acme/*
respond @internal_acme 404
```

Caddy's `on_demand_tls { permission http ... }` check (or the older `ask`) makes direct HTTP calls to the backend that bypass Caddy's own routing rules. Adding this block does not affect certificate validation.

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
    → LocalhostOnly middleware (401 if not loopback)
      → AskHandler (parses domain)
        → Application.domain_allowed?(domain)
          → CustomDomain.load_by_display_domain
            → nil? → 403 Forbidden
            → custom_domain.serving_authorized? && custom_domain.ready?
              (has an organization, DNS TXT verified?)
              → 200 OK / 403 Forbidden
```

The app implements `should_skip_loading?` — it only loads when `features.domains.acme.enabled` is `true` in config. It uses `Rack::CommonLogger` in development (not the main app's `RequestLogger`) to stay self-contained.

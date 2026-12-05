# Internal ACME Application

Domain validation endpoint for [Caddy's on-demand TLS](https://caddyserver.com/docs/automatic-https#on-demand-tls). Caddy calls this before issuing certificates to verify the domain is registered and DNS-verified in our system.

## Running

**Currently**: The ACME app has no dedicated runner. It is auto-discovered by the application registry (`apps/**/application.rb` glob) and mounted at `/api/internal/acme` inside the main Rack process:

```bash
# Starts all apps including ACME, default port 3000
puma -e development -p 3000 config.ru
```

The endpoint is then available at `http://127.0.0.1:3000/api/internal/acme/ask`.

**Production with Caddy**: either

1. Run the ACME app on its own with `rackup apps/internal/acme/config.ru` (default `127.0.0.1:12020`, from `listen_address` and `port`). The public proxy never routes to that port, so this is the strongest isolation. Or
2. Point Caddy's permission endpoint at the main app port (`http://127.0.0.1:3000/api/internal/acme/ask`) with `ACME_ENDPOINT_ENABLED=true`. The path is then reachable through the public proxy too, so also block it there (see below).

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

## Security

- **Direct local calls only**: `LocalhostOnly` admits a request only when the TCP peer is loopback (127.0.0.1, ::1, ::ffff:127.0.0.1) **and** the request carries no forwarding header (`X-Forwarded-For`, `X-Real-IP`, `Forwarded`, `X-Forwarded-Host` and the rest of `Otto::Utils::RELAY_MARKER_HEADERS`). The peer is the raw socket peer, not the client address resolved from forwarded headers, so trusted-proxy settings never widen it. Caddy's permission request is a plain GET with no forwarding headers; a request relayed by a reverse proxy over loopback carries them and is refused. A proxy configured to strip every forwarding header would defeat the second check, which is why the proxy-level block below still matters.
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
    listen_address: 127.0.0.1
    port: 12020
```

Environment variables: `ACME_ENDPOINT_ENABLED`, `ACME_LISTEN_ADDRESS`, `ACME_PORT`.

## Caddy Integration

```caddyfile
on_demand_tls {
  permission http http://127.0.0.1:12020/api/internal/acme/ask
}
```

`permission http <url>` is the current spelling. The older `ask <url>` builds the same `http` permission module, so a Caddyfile still using it behaves the same; Caddy marks `ask` deprecated. Caddy adds `?domain=<name>` to the URL (keeping any query already there) and allows the certificate only on a 2xx answer.

The endpoint always enforces DNS verification: only domains whose TXT challenge record has been verified get certificates. There is no query parameter to skip it.

## Testing

### RSpec (50 specs)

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
  → on_demand_tls ask endpoint
    → LocalhostOnly middleware (401 unless a direct local call)
      → AskHandler (parses domain)
        → Application.domain_allowed?(domain)
          → CustomDomain.load_by_display_domain
            → nil? → 403 Forbidden
            → custom_domain.serving_authorized? && custom_domain.ready?
              (has an organization, DNS TXT verified?)
              → 200 OK / 403 Forbidden
```

The app implements `should_skip_loading?` — it only loads when `features.domains.acme.enabled` is `true` in config. It uses `Rack::CommonLogger` in development (not the main app's `RequestLogger`) to stay self-contained.

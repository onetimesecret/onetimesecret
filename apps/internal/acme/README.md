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

### Certificate events

```
POST /api/internal/acme/events
```

Caddy reports the outcome of each certificate order or renewal as an event. The edge forwards `cert_failed` and `cert_obtained` here (see [Certificate events](#certificate-events-1) below), and the app records them on the domain (`CustomDomain::CertificateIssuance`). The domain page in the dashboard and the colonel console's domain detail show the current failure with the reason Caddy reported; the app log gets one error line per failure.

Form-encoded body:

| Parameter | Required | Description |
|-----------|----------|-------------|
| `event` | yes | `cert_failed` or `cert_obtained` |
| `domain` | yes | The name the certificate was for (`{event.data.identifier}`) |
| `error` | no | The error Caddy reported (`{event.data.error}`), stored as one line of at most 1,000 characters |
| `renewal` | no | `true` when the attempt was a renewal (`{event.data.renewal}`) |

| Status | Meaning |
|--------|---------|
| 204 | Recorded |
| 400 | Missing `domain`, or another event |
| 401 | Not a direct local call (same gate as `/ask`) |
| 404 | No custom domain by that name (Caddy's own site names land here) |

A failure stays on the domain until Caddy reports a success, or until the TLS probe sees a valid certificate after it. It is not stored in the domain hash itself, so a verification run that saves a copy it loaded earlier cannot erase it.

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

Caddy's events app emits `cert_failed` and `cert_obtained`. Running a command for an event needs the `events.handlers.exec` module from [caddy-events-exec](https://github.com/mholt/caddy-events-exec), which stock Caddy does not include (`caddy add-package github.com/mholt/caddy-events-exec`, or a custom build). With it, forward both events with curl:

```caddyfile
{
	events {
		on cert_failed exec /usr/bin/curl --disable --silent --show-error --fail --max-time 10 --noproxy "*" --output /dev/null --data-urlencode event=cert_failed --data-urlencode domain={event.data.identifier} --data-urlencode error={event.data.error} --data-urlencode renewal={event.data.renewal} http://127.0.0.1:12020/api/internal/acme/events
		on cert_obtained exec /usr/bin/curl --disable --silent --show-error --fail --max-time 10 --noproxy "*" --output /dev/null --data-urlencode event=cert_obtained --data-urlencode domain={event.data.identifier} --data-urlencode renewal={event.data.renewal} http://127.0.0.1:12020/api/internal/acme/events
	}
}
```

The exec handler starts the command without a shell, one argument per token, after replacing the placeholders, so an error text with spaces or quotes stays one argument. It runs in the background and does not delay issuance. curl sends no forwarding header, so `LocalhostOnly` admits it. Use the same address as the permission endpoint. Without the plugin, Caddy refuses a config with an `events ... exec` subscription; leave the block out.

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
    → LocalhostOnly middleware (401 unless a direct local call)
      → AskHandler (parses domain)
        → Application.domain_allowed?(domain)
          → CustomDomain.load_by_display_domain
            → nil? → 403 Forbidden
            → custom_domain.serving_authorized? && custom_domain.ready?
              (has an organization, DNS TXT verified?)
              → 200 OK / 403 Forbidden

Caddy certificate event (cert_failed, cert_obtained)
  → events exec handler runs curl
    → POST /api/internal/acme/events
      → LocalhostOnly middleware (401 unless a direct local call)
        → EventsHandler
          → CustomDomain.load_by_display_domain (404 if none)
          → record_certificate_failure! / record_certificate_obtained!
            → 204 No Content
```

The app implements `should_skip_loading?` — it only loads when `features.domains.acme.enabled` is `true` in config. It uses `Rack::CommonLogger` in development (not the main app's `RequestLogger`) to stay self-contained.

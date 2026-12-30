---
labels: api, guest-routes, v3
---

# Guest Routes Architecture

Guest routes provide anonymous API access for secret operations via `/api/v3/guest/*`, mirroring authenticated `/api/v3/secret/*` endpoints.

## Use Cases

- Public sharing links work without recipient authentication
- Anonymous secret creation from homepage
- Lightweight integrations without API key management

## Route Mapping

| Operation | Guest Route | Authenticated Route |
| --------- | ----------- | ------------------- |
| Create | `POST /api/v3/guest/secret/conceal` | `POST /api/v3/secret/conceal` |
| Generate | `POST /api/v3/guest/secret/generate` | `POST /api/v3/secret/generate` |
| Metadata | `GET /api/v3/guest/secret/:identifier` | `GET /api/v3/secret/:identifier` |
| Reveal | `POST /api/v3/guest/secret/:identifier/reveal` | `POST /api/v3/secret/:identifier/reveal` |
| Receipt | `GET /api/v3/guest/receipt/:identifier` | `GET /api/v3/receipt/:identifier` |
| Burn | `POST /api/v3/guest/receipt/:identifier/burn` | `POST /api/v3/receipt/:identifier/burn` |
| Batch receipt lookup | `POST /api/v3/guest/receipts` | — |

The batch receipt lookup accepts an `identifiers` array (or a comma-separated
string) and returns at most 25 receipts. It uses the `receipt` guest-route toggle.

## Configuration

Toggle routes individually in `config.yaml`:

```yaml
site:
  interface:
    api:
      guest_routes:
        enabled: true # Global toggle
        conceal: true # Per-operation toggles
        generate: true
        reveal: true
        burn: true
        show: true
        receipt: true
```

Disabled routes return `403 Forbidden` with code `GUEST_ROUTES_DISABLED` (or `GUEST_{OPERATION}_DISABLED`). Authenticated users bypass these checks.

The answer to a burn has the receipt record, so the `receipt` toggle applies to
it too. With `burn` on and `receipt` off, a burn of a live secret burns the
secret and answers with `success` and `details` and no `record`. A burn request
that burns nothing, because the secret is already gone, gets `403 Forbidden`
with code `GUEST_RECEIPT_DISABLED`.

The web UI uses these routes for visitors without an account, so `API_ENABLED=false` leaves them on. See [Turning API access off](./rest-api.md#turning-api-access-off).

## Implementation

Entry point: `lib/onetime/logic/guest_route_gating.rb` - the `GuestRouteGating` module mixed into the V2 and V3 logic classes that apply these toggles (conceal, generate, reveal, show, receipt and burn).

Routes defined in `apps/api/v3/routes.txt` with `auth=noauth` strategy.

## Related

- [Secret Lifecycle](../product/secret-lifecycle.md) - State machine for secrets
- Issue #2190 - Original implementation

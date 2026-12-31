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

## Scope

The toggles in [Configuration](#configuration) apply to a guest: a request to
which the route gives no account. A request with valid credentials that the
route reads is not a guest, and the toggles do not apply to it. The V2 routes
in this table read an API key (Basic authentication) or a session, except the
routes under `/api/v2/guest/`: those read a session only, as the V3 routes in
this table do.

| Toggle | V3 routes | V2 routes |
| ------ | --------- | --------- |
| `conceal` | `POST /api/v3/guest/secret/conceal` | `POST /api/v2/secret/conceal`, `POST /api/v2/guest/secret/conceal` |
| `generate` | `POST /api/v3/guest/secret/generate` | `POST /api/v2/secret/generate`, `POST /api/v2/guest/secret/generate` |
| `show` | `GET /api/v3/guest/secret/:identifier`, `GET /api/v3/secret/:identifier/status`, `POST /api/v3/secret/status` | `GET /api/v2/secret/:identifier`, `GET /api/v2/guest/secret/:identifier`, `GET /api/v2/secret/:identifier/status`, `POST /api/v2/secret/status` |
| `reveal` | `POST /api/v3/guest/secret/:identifier/reveal` | `POST /api/v2/secret/:identifier/reveal`, `POST /api/v2/guest/secret/:identifier/reveal` |
| `receipt` | `GET /api/v3/guest/receipt/:identifier`, `POST /api/v3/guest/receipts` | `GET /api/v2/receipt/:identifier`, `GET /api/v2/guest/receipt/:identifier`, `PATCH /api/v2/receipt/:identifier` |
| `burn` | `POST /api/v3/guest/receipt/:identifier/burn` | `POST /api/v2/receipt/:identifier/burn`, `POST /api/v2/guest/receipt/:identifier/burn` |

The deprecated `/api/v2/private/...` paths use the same toggles as the
`/api/v2/receipt/...` paths.

Three request forms need two toggles:

- `GET .../secret/:identifier` with `continue=true` reveals the secret. A guest
  needs `show` and `reveal` for it.
- `POST .../secret/:identifier/reveal` without `continue` reveals nothing and
  answers with the secret view. A guest needs `reveal` and `show` for it.
- `POST .../receipt/:identifier/burn` of a secret that is already gone burns
  nothing and answers with the receipt. A guest needs `burn` and `receipt` for
  it.

A secret status answer is the secret view without the value, so the status
routes use `show`. The V3 status routes read a session only: a request with an
API key or with a bearer token is a guest there. With `show` off, a script with
a bearer token reads `GET /api/v3/secret/:identifier`, and a script with an API
key uses the V2 status routes.

A guest cannot update a receipt. With `receipt` off, `PATCH
/api/v2/receipt/:identifier` gives a guest the `403` refusal below, for a
receipt that exists and for one that does not. With `receipt` on, it gives
`401`, or `404` when there is no such receipt.

The incoming routes (`/api/incoming/...`) read no guest route toggle. The
incoming feature has its own settings (`features.incoming`).

API v1 (`/api/v1/...`) has no guest routes and reads no guest route toggle.
[`apps/api/v1/COMPAT.md`](../../apps/api/v1/COMPAT.md) lists its endpoints that
allow anonymous access.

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

The web UI gets these toggles when it loads. With `receipt` off and `burn` on,
its burn page (`/receipt/:identifier/burn`) does not read the receipt for a
visitor without an account. It shows the burn form with no data of the secret.
The form has a passphrase field, which the visitor leaves empty for a secret
that has no passphrase. The page shows the same form after the server answers
a read of the receipt with `GUEST_RECEIPT_DISABLED`. After the burn the page
shows the result and gives no link to the receipt page. When the server
refuses the burn with `GUEST_RECEIPT_DISABLED`, or does not find the receipt,
the page says that the information is no longer available.

The burn page does not read the `burn` toggle. With `burn` off it shows its
form, and the server refuses the burn with `GUEST_BURN_DISABLED`.

## Implementation

Entry point: `lib/onetime/logic/guest_route_gating.rb` - the `GuestRouteGating` module mixed into the V2 and V3 logic classes that apply these toggles (conceal, generate, reveal, show, receipt and burn).

Routes defined in `apps/api/v3/routes.txt` with `auth=noauth` strategy.

## Related

- [Secret Lifecycle](../product/secret-lifecycle.md) - State machine for secrets
- Issue #2190 - Original implementation

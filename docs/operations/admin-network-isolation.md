# Admin surface isolation (`site.admin.allowed_hosts` + `allowed_cidrs`)

Operator guide for restricting the Colonel admin surfaces to a trusted
**hostname** and a trusted **network**, as **defense-in-depth** on top of the
application's own authentication and authorization.

The two factors are independent and neither replaces the other:

| Factor | Config / env | Default |
|---|---|---|
| Host | `site.admin.allowed_hosts` / `ADMIN_ALLOWED_HOSTS` | **active** — canonical anchor hosts (+ `www.`) |
| Network | `site.admin.allowed_cidrs` / `ADMIN_ALLOWED_CIDRS` | inactive (opt-in) |

A request must pass every gate that is **active**. Failing either produces the
same 404. When both are inactive the middleware is a strict no-op.

## Upgrading

The host gate is new in #4062 and is **active without configuration**. Before
upgrading, confirm the hostname you use to reach `/colonel`:

- `features.domains.default` (`DEFAULT_DOMAIN`) or `site.host` (`HOST`), or a
  `www.` sibling of either → no change.
- Anything else — a tenant custom domain, a `LINK_DOMAINS` entry, an internal
  hostname → `/colonel` and `/api/colonel` return **404** on that hostname after
  the upgrade. Set `ADMIN_ALLOWED_HOSTS` to the hostname admin should be served
  on.
- No routable hostname at all (stock `HOST=localhost:3000`, or an install
  reached by bare IP) → no change; the gate self-disables. See [When the host
  gate goes inert](#when-the-host-gate-goes-inert).

If you do set `ADMIN_ALLOWED_HOSTS`, set it to something the gate can match: an
explicit list with no usable entry in it (an IP address, a `*.` pattern, a
non-ASCII name) **404s both admin surfaces** rather than quietly serving admin
everywhere, and says so at boot. See [When the allowlist cannot be
enforced](#when-the-allowlist-cannot-be-enforced).

If the app runs behind a reverse proxy that forwards the public hostname in a
header (`X-Forwarded-Host`, the one the application reads — see
[proxy-authority-header.md](proxy-authority-header.md)) rather than
rewriting `Host`, you **must** configure
`site.network.trusted_proxy` **with the proxy's own address ranges in
`cidrs`** — otherwise the admin gate refuses the forwarded host and both
surfaces 404. Filter mode with no explicit CIDRs trusts every private-network
peer as a proxy, which restores exactly the forwarded-host spoofing the
provenance rule exists to block. See [Behind a reverse proxy or load
balancer](#behind-a-reverse-proxy-or-load-balancer--required-for-both-gates).

**Rollback is one variable:** `ADMIN_ALLOWED_HOSTS=*` restores the pre-#4062
behavior — the host gate off, logged at WARN on boot. The CIDR gate is
unaffected by it. It is also the only value that turns the gate off on purpose;
nothing else does.

The middleware also moved below `Rack::DetectHost` (which is below
`StartupReadiness`), so a request to `/colonel` *while the app is still booting*
now returns 503 rather than 404.

## What it does

The Colonel admin console ships as two surfaces:

- `/colonel` (and `/colonel/*`) — the admin shell served by the core web app.
- `/api/colonel` (and `/api/colonel/*`) — the admin JSON API.

Both are already protected by **two app-layer auth layers** that always enforce:

1. `role=colonel` at the Otto router (`apps/web/core/routes.txt` for the shell,
   `apps/api/colonel/routes.txt`, scope `internal`, for the API), and
2. `verify_one_of_roles!(colonel: true)` (plus `cust.mailbox_verified?`) in the
   shell's page controller and in each API logic class.

`site.admin.allowed_hosts` and `site.admin.allowed_cidrs` add a **host layer**
and a **network layer** in front of those. A request that fails either receives
a **404** — not a 403 — on both surfaces, so the admin console is
*indistinguishable from absent* to an unauthorized host or network and does not
advertise its existence. Both are enforced by the `AdminNetworkIsolation` Rack
middleware (`lib/onetime/middleware/admin_network_isolation.rb`), a sibling of
the existing `HealthAccessControl` middleware.

Isolation is a **config posture, not a code fork**: the exact same app-layer
enforcement runs in every posture. Flipping either allowlist on or off never
changes the auth behavior beneath it on the two surfaces.

### The colonel role on other routes

The colonel role also works outside the two surfaces. The organization and
domain APIs let a colonel act in any organization without being a member.
Those routes serve customers, so they answer on every host and network, but the
colonel role is in force there only for a request that both active gates would
admit to `/colonel`.

On any other request (a tenant custom domain, an IP outside
`ADMIN_ALLOWED_CIDRS`) the account is an ordinary customer: it can use the
organizations it is a member of, with its role there, and gets the ordinary
refusal for every other one. Nobody is signed out. This applies to sessions and
to API tokens. When it takes the role out of force the app logs
`[system_role] role not in force`, with the account's public id and the reason.

An impersonation is colonel authority too. A request from a refused host or
network ends it, and the stop event in the audit trail says
`ended_by: admin_refused`. That request is still read-only; the ones after it are
the colonel's own. An entitlement preview is not applied to such a
request, and applies again on the next one that is admitted.

A sign-in older than the absolute bound of an admin session has the same effect,
from every host and network and with both gates inactive. See [Admin session
lifetime](colonel-admin-guide.md#admin-session-lifetime-4331).

Otherwise nothing changes while both gates are inactive. `bin/ots` and background
jobs are not affected.

To check it, request `GET /api/organizations/<extid>` for an organization the
colonel is not a member of: `200` from an allowed host and IP, `403` from any
other.

### Route-level network requirements

Individual routes can require more than the surface-wide posture above. There
are **two tokens**, and the difference between them is what happens on an
install that has not configured admin isolation at all.

| Token | Routes carrying it | Where isolation is **fully configured** | Everywhere else |
|---|---|---|---|
| `network=admin` | 1 — `GET /api/colonel/system/proxy-headers` | enforced | **404, always** |
| `network=admin_if_configured` | 17 — the tier-1 destructive verbs (#4332) | enforced | falls through; the surface-wide gates and the app-layer controls apply |

"Fully configured" means all of:

1. `ADMIN_ALLOWED_HOSTS` explicitly names an enforceable admin hostname
   (the canonical-host **fallback** does not count — it is not a choice you
   made — and `ADMIN_ALLOWED_HOSTS=*` turns the host gate off, so it does not
   count either);
2. `ADMIN_ALLOWED_CIDRS` contains at least one parseable range;
3. the request itself passes both allowlists.

Only a posture where **both** hold satisfies a route requirement:

| Posture | `ADMIN_ALLOWED_HOSTS` | `ADMIN_ALLOWED_CIDRS` | Route requirement | Boot line |
|---|---|---|---|---|
| A | unset, no routable anchor (stock self-hosted) | unset | advisory | INFO |
| B | unset — served by the canonical anchor fallback | unset | advisory | INFO |
| C | set to a real hostname | unset | advisory | **WARN** |
| D | `*` (host gate off) | set | advisory | **WARN** |
| — | unset — canonical anchor fallback | set | advisory | **WARN** |
| E | set to a real hostname | set | **enforced** | none |

The WARN rows are the ones worth an operator's attention: exactly one of the two
halves is configured, so the posture looks restricted and enforces no route
requirement. Note that neither the anchor fallback nor `*` counts as the host
half — the first is not a choice you made, the second turns the gate off.

**Why the destructive routes do not use the strict token.** `network=admin` has
no fall-through and no opt-out. Annotating the seventeen destructive colonel
verbs with it would return `404` — to an authenticated colonel, from localhost,
with no diagnosis beyond a server WARN — on every install in postures A–D, which
is every install that has not deliberately configured both allowlists. That is a
breaking change dressed as hardening, so the destructive routes carry
`network=admin_if_configured` instead.

**What the annotation is worth in posture A.** Honestly: not much on the request
path, since a request that reaches the route has already passed whatever
surface-wide gates are active. Its value is (i) it **fails closed** if
`AdminNetworkIsolation` ever leaves the middleware stack or a route moves
outside the `/colonel*` prefixes — the requirement is denied when the
middleware's verdict is missing entirely, not treated as advisory; (ii) it is a
one-variable hard enforcement option for operators who want it; and (iii) it is
a machine-readable, testable statement of which routes are destructive, checked
in CI against `apps/api/colonel/destructive_actions.rb`.

**Which routes carry it.** Exactly the seventeen tier-1 verbs — the irreversible,
credential-revoking or privilege-granting ones:

| Method | Path (under `/api/colonel`) |
|---|---|
| `DELETE` | `/secrets/:secret_id` |
| `POST` | `/users/:user_id/email` |
| `POST` | `/users/:user_id/role` |
| `DELETE` | `/users/:user_id` |
| `POST` | `/users/:user_id/sessions/revoke-all` |
| `DELETE` | `/users/:user_id/sessions/:session_handle` |
| `DELETE` | `/sessions/:session_handle` |
| `POST` | `/domains/:extid/transfer` |
| `DELETE` | `/domains/:extid/configs/:kind` |
| `DELETE` | `/domains/:extid` |
| `POST` | `/organizations/:org_id/transfer-ownership` |
| `POST` | `/organizations/:org_id/members` |
| `POST` | `/organizations/:org_id/members/:member_id/role` |
| `DELETE` | `/organizations/:org_id/members/:member_id` |
| `DELETE` | `/organizations/:org_id` |
| `POST` | `/queues/dlq/:queue/purge` |
| `POST` | `/queues/dlq/:queue/messages/:message_id/discard` |

**Which routes deliberately do not.** The tier-2 routes — unverify,
suspend, domain repair/override, domain-config upsert, the entitlement-override
verbs, DLQ replay, rate-limit reset — are reversible. A network
requirement is the one control in this area that fails as a **silent 404**, so it
covers the tier-1 set only; widening it trades a real bricking risk for
little. The tier-2 verbs still require server-side confirmation, and the tier-1
verbs still require confirmation *and* step-up re-authentication regardless of
posture (see
[colonel-admin-guide.md](colonel-admin-guide.md#destructive-actions-what-the-server-now-requires)).
The tier lists themselves live in `apps/api/colonel/destructive_actions.rb`, and
a spec fails if a route is annotated that is not tier 1, or a tier-1 route is not
annotated.

**Two seams worth knowing**, both deliberate and both unchanged by #4332:

- A route-requirement denial is a `404`, not a `403`, and carries no reason. It
  is indistinguishable from "this endpoint does not exist" — including from an
  authenticated colonel on the wrong network.
- That denial body (`{"error":"Not Found"}`) is **not** byte-identical to the
  colonel router's own not-found body
  (`{"error":"Not Found","error_type":"NotFound"}`), so a network-gated route is
  distinguishable from an undefined one by a caller who looks. Closing that seam
  is not worth a change to the shared error shape.

Which mode is in force is announced once at boot — see [The boot
log](#the-boot-log). The proxy-header diagnostic is the one route on the strict
token; see [Proxy header diagnostic](proxy-header-diagnostic.md).

## Host allowlist (`site.admin.allowed_hosts`)

Without a host gate the admin surfaces answer on **every hostname the app
serves**, including tenant custom domains and operator link-pool domains
(`features.domains.link_domains`). Session cookies are host-only and
custom-domain sign-in is off by default, so this is not by itself a takeover
path — but on a custom domain with sign-in enabled, a colonel who signs in there
gets the full admin console on a hostname the tenant controls in DNS. The gate
removes the surface rather than relying on those defaults holding.

**Unset or empty (the default) is active, not off.** The allowlist falls back to
the deployment's canonical *anchor* hosts — `features.domains.default` and
`site.host` — plus their `www.` siblings (an anchor configured as
`www.example.com` also admits `example.com`). A stock canonical deployment sees
no behavior change; custom domains and link-pool domains stop serving admin.

```bash
# Serve admin on its own hostname (recommended)
ADMIN_ALLOWED_HOSTS=admin.example.com
```

Details that matter:

- The host is taken from the **validated detected host** (`Rack::DetectHost`),
  which only honors a forwarded host header when the peer is trusted — see
  [Behind a reverse proxy or load balancer](#behind-a-reverse-proxy-or-load-balancer--required-for-both-gates).
  It is never read from a raw `Host` header.
- **Explicit entries match literally** — list the `www.` form too if you need
  it. The `www.` tolerance applies only to the canonical fallback.
- Matching is case-insensitive, port-stripped and trailing-dot-stripped. ASCII
  A-labels only: give an internationalized domain in its `xn--` punycode form. A
  non-ASCII entry can never match, so it is dropped and named in a boot WARN —
  and if it was the *only* entry, both admin surfaces 404.
- **Patterns are not supported.** `*.example.com` matches nothing: it is dropped
  and named in a boot WARN, and a list of nothing but patterns 404s both admin
  surfaces. List each hostname explicitly.
- **A nil or unresolvable detected host is a 404** while the gate is active.
- **A forwarded host from an untrusted peer is a 404** while the gate is active
  — see [Behind a reverse proxy or load
  balancer](#behind-a-reverse-proxy-or-load-balancer--required-for-both-gates).
- `ADMIN_ALLOWED_HOSTS=*` disables the host gate, logged at WARN on boot. The
  CIDR gate is unaffected. **A `*` anywhere in the list turns the gate off** —
  a `*` beside named hosts does not enforce those hosts, it ignores them (and
  names them in a second WARN). Remove the `*` to enforce them.
- **A percent-encoded spelling of an admin path is still an admin path.**
  `/%63olonel` and `/colonel%2Fsettings` are gated exactly like `/colonel`,
  because that is what the router serves them as.
- Both allowlists are resolved **once, at boot**. A config or env change needs a
  restart.

### When the host gate goes inert

`Rack::DetectHost` never emits `localhost`, `localhost.localdomain`, an IP
literal, or anything else it does not consider a routable hostname — so on stock
local-dev (`HOST=localhost:3000`) and on bare-IP self-hosted installs there is
no detected host at all.

This applies to the **fallback only**. When `ADMIN_ALLOWED_HOSTS` is unset and
neither anchor (`DEFAULT_DOMAIN`, `HOST`) is a hostname the app could ever
detect, the host gate **self-disables** and logs at boot:

```
Admin host allowlist INACTIVE: no routable hostname configured
  source: "canonical anchors"
```

That keeps single-container installs working out of the box instead of locking
their operators out of `/colonel`. Set a routable hostname (via
`ADMIN_ALLOWED_HOSTS`, `HOST`, or `DEFAULT_DOMAIN`) to turn the gate on.

Nothing an operator writes into `ADMIN_ALLOWED_HOSTS` reaches this rule. A list
that was set but cannot be enforced does not go inert — it denies.

### When the allowlist cannot be enforced

If `ADMIN_ALLOWED_HOSTS` is **set and non-empty** but no entry survives — every
entry is an IP address, a `*.` pattern, a non-ASCII name, or not a hostname at
all — the host gate stays **active with an empty allowlist**: `/colonel` and
`/api/colonel` return 404 to every request, on every hostname. The rest of the
app is untouched. Boot logs a WARN naming each entry and why:

```
ADMIN_ALLOWED_HOSTS (site.admin.allowed_hosts) names no hostname the admin host
gate could ever match, so /colonel and /api/colonel return 404 to EVERY request:
"127.0.0.1": not a routable hostname — localhost forms and IP literals are never
detected as a host. Set it to a routable hostname the deployment answers on
(ADMIN_ALLOWED_HOSTS=admin.example.com), unset it entirely to allow the canonical
host only (on a localhost or bare-IP install that self-disables the gate
instead), or set it to * to disable the host gate deliberately.
```

Denying is deliberate. Every one of these values is an operator writing an
allowlist in order to **restrict** the admin surfaces; disabling the gate on a
typo would do the opposite of what was asked and serve `/colonel` on every
hostname the app answers on. The three ways out are the three in the message:
name a routable hostname, unset it, or ask for the gate to be off with
`ADMIN_ALLOWED_HOSTS=*`. Unsetting restores the canonical-anchor fallback,
which restricts to the canonical hosts only when an anchor (`DEFAULT_DOMAIN` /
`HOST`) is a routable hostname. On a localhost or bare-IP install the fallback
has nothing to anchor on, so unsetting **self-disables the gate** with a boot
WARN ([inert](#when-the-host-gate-goes-inert)) — it is not a hardening step
there.

**This does not stop the boot** (it did until #4062 shipped). The admin surfaces
are already fail-closed for this config, so aborting the process would take the
public site, the API and the health endpoints down over an admin-console-only
typo — an `ADMIN_ALLOWED_HOSTS=10.0.0.0/8` mixup with the adjacent
`ADMIN_ALLOWED_CIDRS` key would be a full outage. Contrast `LINK_DOMAINS`
(#4063), which *does* fail the boot: it has no fail-closed runtime backstop, so
there the process has to stop.

Common triggers:

| Value | Result |
|---|---|
| `ADMIN_ALLOWED_HOSTS=127.0.0.1` / `localhost` | boots with a WARN; both admin surfaces 404 — never detected as a host |
| `ADMIN_ALLOWED_HOSTS=*.example.com` | boots with a WARN; both admin surfaces 404 — patterns are not supported |
| `ADMIN_ALLOWED_HOSTS=ünïcode.example` | boots with a WARN; both admin surfaces 404 — supply the `xn--` form |
| `ADMIN_ALLOWED_HOSTS=*.example.com,admin.example.com` | boots; the pattern is dropped with a WARN, `admin.example.com` is enforced |
| `ADMIN_ALLOWED_HOSTS=*` | boots; host gate off, WARN |
| `ADMIN_ALLOWED_HOSTS=*,admin.example.com` | boots; host gate **off** (the `*` wins), both entries named in a WARN |
| unset / empty | boots; canonical anchors, or inert (above) |

Partial failures change nothing: as long as **one** entry is enforceable, the
rest are dropped with a WARN (`Ignoring unusable entries in
site.admin.allowed_hosts`) and the survivors are enforced.

## The default posture is open — what the allowlists do and do not do

Before the details: **with both allowlists unset — the shipped default — the
Colonel surfaces are reachable from any network, on any hostname the app serves
that the host gate's anchor fallback admits.** Nothing on this page is enforcing
anything on a stock install beyond that fallback.

What is left holding the door in that posture:

- `role=colonel` at the Otto router, on `/colonel` and every `/api/colonel` route;
- `verify_one_of_roles!(colonel: true)` (plus `cust.mailbox_verified?`) for the
  `/colonel` page and in every colonel logic class;
- and, since epic #4323: server-side confirmation on 33 routes, a step-up (sudo)
  window on the 17 destructive ones, four rate-limit buckets on
  `/api/colonel/*`, and a shorter idle/absolute session bound on the admin API.
  See [colonel-admin-guide.md](colonel-admin-guide.md).

That is a deliberate default, not an oversight: a single-container self-hosted
install cannot require a VPN, and a fail-closed network default would 404
`/colonel` on every one of them. But it is **a posture to change deliberately,
not a hardened baseline**. If operators reach your console over a VPN, an office
range or a bastion, set both allowlists — that is also what promotes the seventeen
destructive routes from an advisory network requirement to an enforced one (see
[Route-level network requirements](#route-level-network-requirements)).

Setting only one of the two gives you neither promotion **and** logs a boot WARN
saying so.

## Network allowlist (`site.admin.allowed_cidrs`)

### Default: no-op (self-hosted single-container)

When `site.admin.allowed_cidrs` is **unset or empty**, the network gate is a
strict **no-op** — the surfaces stay reachable from any IP and the auth layers
(plus the host gate above) are the remaining gates. This is the intended default
for self-hosted single-container installs, which cannot require a VPN. No new
configuration is required to keep this factor as it was — read
[the section above](#the-default-posture-is-open--what-the-allowlists-do-and-do-not-do)
for what that leaves in place.

### Cloud enablement (private CIDRs)

On a cloud deployment where operators reach the admin console over a VPN or
private network (e.g. Tailscale, WireGuard, an office range), set the allowlist
to the **private** ranges the surfaces should be reachable from:

```yaml
# etc/config.yaml
site:
  admin:
    allowed_cidrs:
      - 100.64.0.0/10   # Tailscale / CGNAT VPN range
      - 10.0.0.0/8      # internal RFC1918
```

Or via environment variable (comma-separated):

```bash
ADMIN_ALLOWED_CIDRS=100.64.0.0/10,10.0.0.0/8
```

Now a request to `/colonel` or `/api/colonel` from any IP outside those ranges
gets a 404; a request from inside passes through to the normal auth layers.

Use **private ranges only**. Do not put a public CIDR in `allowed_cidrs`;
network isolation is meant to limit the surface to a private/VPN network, and
the app-layer auth layers remain the gate for anyone who is on that network.

### CIDR precision and privacy masking

Client IPs are **privacy-masked before any middleware sees them** — IP masking
is on for every deployment, including direct-connect ones. IPv4 clients arrive
with the last octet zeroed (an effective `/24`), IPv6 clients at an effective
`/48`. Single-host entries — `10.0.0.5/32` for your VPN host, a Tailscale
node's `/128` — and anything else narrower than `/24` (IPv4) or `/48` (IPv6)
therefore **require the true-IP match support**: the verdict-only matcher the
IP-privacy layer installs, which answers allowlist membership against the real
client address without the unmasked address ever landing in the request
environment. Where the gate matches through that support, full `/32`–`/128`
precision works.

Where the matcher is absent from the request environment, the gate falls back
to comparing the resolved client IP directly. The privacy layer installs the
matcher on every path that masks — the two travel together — so a stack
missing the matcher is one that never masked, and the fallback still compares
the full-precision address. Fine entries misbehave only in a stack that masks
the IP without installing the matcher, which this stack does not produce; if
you must plan for one, keep entries at `/24` or coarser for IPv4 and `/48` or
coarser for IPv6 — the ranges in the example above already are. Background in
#3912.

## Behind a reverse proxy or load balancer — required for both gates

Each gate reads an input a proxy can rewrite, and each resolves that input the
same way the rest of the stack does:

- The **network** gate matches the **trusted-proxy-resolved** client IP — the
  same value used for ban checks, sessions and audit attribution, read from
  `env['otto.client_ip']`, which the universal IP-privacy middleware sets from
  `site.network.trusted_proxy`. A **raw `X-Forwarded-For` header cannot bypass
  the allowlist** — that is the point. **That value is also privacy-masked**:
  IPv4 arrives zeroed to its `/24` and IPv6 to its `/48`, so an entry finer
  than that needs the true-IP match support — see [CIDR precision and privacy
  masking](#cidr-precision-and-privacy-masking).
- The **host** gate matches the host `Rack::DetectHost` validated, and applies
  one extra check of its own: the forwarded host header (`X-Forwarded-Host`)
  is accepted **only** when
  `env['otto.via_trusted_proxy']` is true — i.e. `site.network.trusted_proxy` is
  configured and this peer passed it. Otherwise the forwarded host must agree
  with the `Host` header, or the request is refused. See [Forwarded hosts and
  the admin gate](#forwarded-hosts-and-the-admin-gate).

Consequently, if the app runs behind a reverse proxy, ingress, or load balancer,
you **must** also configure `site.network.trusted_proxy` (see `.env.reference`,
`TRUSTED_PROXY_*`) — and name the proxy's own address ranges in `cidrs`
(`TRUSTED_PROXY_CIDRS`) explicitly. Filter mode with no explicit CIDRs trusts
every private-network peer as a proxy, which restores exactly the
forwarded-host spoofing the provenance rule exists to block. Without
`trusted_proxy` at all, every request resolves to the proxy's own hop IP, and
either all requests are allowed (if that hop is inside the allowlist) or all
are denied. Example:

```yaml
site:
  network:
    trusted_proxy:
      enabled: true
      mode: filter          # depth mode is broken, see #4024
      cidrs:
        - 10.0.0.5/32       # the proxy's own address, not its whole subnet
  admin:
    allowed_cidrs:
      - 100.64.0.0/10
```

**With `trusted_proxy` disabled (the default), host detection falls back to a
legacy heuristic**: any peer connecting from a private or loopback address is
trusted to set a forwarded host header. That keeps single-container installs
behind a local proxy working, but it also means anything able to open a
connection from a private address — another container on the same network, an
SSRF egress — can choose the host the app sees (#4024). The client IP behind the
CIDR gate has the same dependency: with no trusted proxy declared it is resolved
from `REMOTE_ADDR`. Configure `trusted_proxy` — with the proxy's explicit
`cidrs` — on any deployment where a private-address peer is reachable.

Because that state qualifies both gates, it is reported on the same boot line
they are — `trusted_proxy: disabled` sitting next to `host_gate: active` is the
combination to look for. See [Verifying](#verifying).

### Forwarded hosts and the admin gate

The admin host gate does not rely on that heuristic. It accepts a detected host
only when one of these holds:

1. `env['otto.via_trusted_proxy']` is **true** — `site.network.trusted_proxy` is
   configured and this peer passed it; or
2. the request carries **no** forwarded host header at all; or
3. it carries one, but the detected host is **the same** as what the `Host`
   header alone would have produced — the header changed nothing.

Anything else is a 404 on both surfaces, logged as `Admin surface access denied:
forwarded host from an untrusted peer`.

RFC 7239 `Forwarded` is handled separately, because it is **not a host
source**: `Rack::DetectHost` never reads its `host=` parameter, so a request
carrying only `Forwarded` resolves on `Host` alone. `DetectHost` still
records the first `host=` value beside the detected host, and the gate, from
a peer that is not a configured trusted proxy, refuses the request when that
value names a host **other** than the one `Host` alone produced — the same
404 and the same log line as above. A `Forwarded` that
agrees with `Host`, or carries no `host=`, changes nothing and is admitted as
an ordinary `Host` request.

An edge that rewrites `Host` to the origin's own name and carries the public
hostname only in `Forwarded` is therefore outside the supported contract on
two counts, not one. Custom-domain routing is lost, and so is
`onetime.display_domain`: `HttpOriginOptions` stops matching the site's own
origin, so every state-changing request from that custom domain is rejected
with a 403 (most visibly SSO sign-in, which has no authenticity-token
fallback; see the `MIDDLEWARE_HTTP_ORIGIN` block in `.env.reference`). Fix
the edge: preserve `Host`, or send `X-Forwarded-Host` and configure
`site.network.trusted_proxy`.

Without this, on any install with `trusted_proxy` unset, a request to a tenant
custom domain carrying `X-Forwarded-Host: <your canonical host>` would reach the
admin console — the heuristic would trust it because the request arrived from
the proxy's private address.

The gate deliberately does **not** fall back to the `Host` header when it
refuses a forwarded one. In the topology this defends (Approximated-style
ingress with `trusted_proxy` unset) `Host` carries the *origin's* hostname —
typically the canonical one, which is on the allowlist — while the tenant
domain rides in a forwarded header. Falling back would admit exactly the
requests this exists to refuse.

The same holds for the headers the application no longer reads.
`Apx-Incoming-Host`, `X-Original-Host` and a comma-separated `X-Forwarded-Host`
never supply the detected host, but the gate still looks at the host each one
names: when it differs from the detected host, both admin surfaces 404 for that
request, from any peer, trusted or not. An edge that rewrites `Host` and still
carries the public host only in one of those is answered the way it was before
they stopped being read. The remedy is at the proxy: send one
`X-Forwarded-Host` and remove the others
([proxy-authority-header.md](proxy-authority-header.md)).

A value with userinfo (`user:pw@host`) names no host in any of these headers.
In `Apx-Incoming-Host`, `X-Original-Host`, a comma-separated
`X-Forwarded-Host` or `Forwarded` it is judged as a host that differs. As the
single `X-Forwarded-Host` from a trusted proxy it leaves the request with no
detected host, which the gate refuses; the request is not judged on `Host`
instead.

**If both admin surfaces started 404ing after this landed**, and your proxy
forwards the public hostname in a header rather than rewriting `Host`, that is
this rule. Two ways out:

```yaml
# Preferred — it is also what the CIDR gate, ban checks, sessions and audit
# attribution all need to be correct. List the proxy's own addresses in
# `cidrs`: filter mode with no explicit CIDRs trusts every private-network
# peer as a proxy, which restores exactly the forwarded-host spoofing this
# rule exists to block.
site:
  network:
    trusted_proxy:
      enabled: true
      mode: filter
      cidrs:
        - 10.0.0.5/32     # the proxy's own address
```

```bash
# Or turn the host gate off entirely.
ADMIN_ALLOWED_HOSTS=*
```

### nginx: the default `proxy_pass` erases the host

The other proxy-shaped 404: nginx rewrites `Host` to the upstream address
unless told otherwise, so a stock `proxy_pass http://127.0.0.1:3000;` hands the
app `Host: 127.0.0.1:3000` — an IP literal. `Rack::DetectHost` emits no host
for that, and while the host gate is active a request with no detected host is
denied, logged per request as `Admin surface access denied: no host could be
detected for this request`. No allowlist entry can fix it, because the
allowlist is never consulted. Forward the original host instead:

```nginx
location / {
    proxy_pass http://127.0.0.1:3000;
    proxy_set_header Host $host;                    # keep the client's hostname
    proxy_set_header X-Forwarded-For $remote_addr;  # overwrite, never append
}
```

(Caddy's `reverse_proxy` forwards `Host` unchanged by default, so it does not
have this failure mode.)

## Edge alternative: return 404 at the proxy (Caddy / nginx)

An edge rule depends on no input the app has to trust, so it holds even if the
app is misconfigured. Serve admin on its own hostname and 404 the admin paths on
every other vhost:

```caddy
# Admin answers only on its own hostname.
admin.example.com {
    reverse_proxy localhost:3000
}

# Every other vhost 404s the admin paths, whatever the app is configured to do.
example.com {
    @admin path /colonel* /api/colonel*
    respond @admin 404

    reverse_proxy localhost:3000
}
```

Self-hosted operators who want network isolation without turning on the
app-level CIDR allowlist can front the admin paths the same way, keeping the
single-container default (`allowed_cidrs` empty, network gate inactive) while
achieving the same posture at the proxy:

```caddy
example.com {
    @admin_untrusted {
        path /colonel* /api/colonel*
        not remote_ip 100.64.0.0/10 10.0.0.0/8 192.168.0.0/16
    }
    # Return 404 (indistinguishable-from-absent), not 403.
    respond @admin_untrusted 404

    reverse_proxy localhost:3000
}
```

Notes:

- Use `respond ... 404` (not `403`) to match the app middleware's
  indistinguishable-from-absent behavior.
- `remote_ip` matches Caddy's view of the connecting client. If Caddy itself is
  behind another proxy, use `client_ip` with `trusted_proxies` configured, so the
  match is not made against an intermediary hop.
- nginx equivalent: an `allow`/`deny` block on `location ~ ^/(api/)?colonel` that
  `return 404;` for untrusted addresses, using `set_real_ip_from` /
  `real_ip_header` if fronted by another proxy.

Every posture — app-level allowlists, an edge rule, or both — leaves the two
app-layer auth layers fully in force underneath.

## Recommended posture

- **Serve admin on its own hostname** (`admin.example.com`) and have the edge
  return 404 for `/colonel` and `/api/colonel` on every *other* vhost. Set
  `ADMIN_ALLOWED_HOSTS` to that hostname so the app enforces the same thing.
- Do not terminate the admin hostname on a wildcard vhost that also serves
  tenant custom domains.
- **Keep `ADMIN_ALLOWED_CIDRS`** (VPN/Tailscale/office ranges). Host and network
  are independent factors; neither replaces the other.
- `site.network.trusted_proxy` must be configured correctly — enabled, filter
  mode, the proxy's own address ranges named in `cidrs` — or **both** gates
  read attacker-influenceable inputs: filter mode with no explicit CIDRs
  trusts every private-network peer as a proxy, which restores exactly the
  forwarded-host spoofing the provenance rule exists to block. Depth mode is
  currently broken (#4024) — do not use it.

## Verifying

- On a host **not** on the allowlist (e.g. a tenant custom domain): `GET
  /colonel` and `GET /api/colonel` both return `404`, for an authenticated
  colonel and an anonymous request alike.
- On an allowlisted host: the request reaches the auth layers, exactly as
  before.
- From an IP **outside** the allowlist: `GET /colonel` and `GET /api/colonel`
  both return `404`.
- From an IP **inside** the allowlist: the request reaches the auth layers
  (e.g. `401/403` without a colonel session, `200` with one) — i.e. the
  middleware passes through.
- With `allowed_cidrs` empty: the network factor imposes nothing; reachability
  is decided by the host gate and the auth layers.
- With `ADMIN_ALLOWED_HOSTS` set to something unenforceable (`127.0.0.1`,
  `*.example.com`): the process starts and logs a WARN; `/colonel` and
  `/api/colonel` return 404 on every hostname. Everything else is served
  normally.
- With `ADMIN_ALLOWED_CIDRS` set to something unparseable (every entry
  malformed): same shape — the process starts, logs an error, and both admin
  surfaces 404 from every IP. An **empty** `ADMIN_ALLOWED_CIDRS` still means "no
  network gate"; that distinction is the point.
- A spoofed `X-Forwarded-For: <allowed-ip>` from an untrusted origin does **not**
  bypass the CIDR allowlist, and a spoofed `X-Forwarded-Host` does **not**
  bypass the host allowlist (`Apx-Incoming-Host` and `X-Original-Host` are not
  read as a host at all) — for the host gate
  a forwarded header counts only from a peer `site.network.trusted_proxy`
  vouched for, never from the private-address heuristic.
- A percent-encoded admin path (`/%63olonel`, `/colonel%2Fsettings`) returns the
  same 404 as `/colonel` on a denied host or from a denied IP.
- With **both** allowlists set (posture E): `GET /api/colonel/system/proxy-headers`
  returns something other than 404 from an allowed host and IP, and the boot log
  carries **no** advisory line. In every other posture that route is a 404 and
  the advisory line names the posture — that route is the cheapest probe for
  which mode you are in.
- The seventeen destructive routes behave the same in every posture *except* that
  in posture E they are additionally subject to the two allowlists. They are
  never taken away by the annotation alone.

### The boot log

One INFO line per process states the effective posture of both factors:

```
Admin surface isolation posture --
  {host_gate: "active", allowed_hosts: ["admin.example.com"],
   network_gate: "active", allowed_cidrs: ["100.64.0.0/10"],
   trusted_proxy: "enabled (mode=filter)",
   surfaces: ["/colonel", "/api/colonel"]}
```

Read it as three facts, not one:

- `host_gate` / `network_gate` — `active` or `inactive`. An `inactive` gate is
  distinguishable from a misconfigured one here without diffing config against
  source.
- `allowed_hosts` / `allowed_cidrs` — what is **effectively** enforced, after
  dropped entries. Shorter than what you configured means something was
  rejected; the WARN above it names it.
- `trusted_proxy` — `disabled`, `enabled (mode=filter)`, or
  `enabled (mode=depth)`, read from the same `site.network.trusted_proxy` state
  that configures the IP-privacy mount.

`host_gate: active` means the gate is comparing hosts. It does not mean the host
it compares is trustworthy: with `trusted_proxy: disabled` the detected host may
have been chosen by any peer on a private address, and the client IP behind
`network_gate` comes from `REMOTE_ADDR`. Both gates are only as good as that
line's third fact.

That line is emitted **once per process**, not once per mounted app. The
middleware is constructed for each of the app's mounts, all from the same
config; every message below is deduplicated the same way, so a repeated line
means a genuinely different posture, not a second mount.

Also emitted at boot, each only in its own case:

| Message | Level | Means |
|---|---|---|
| `Admin route network requirement is advisory (admin isolation is not configured)` | INFO | neither half is configured, so `network=admin_if_configured` falls through. Not a misconfiguration |
| `Admin route network requirement is ADVISORY: admin isolation is half-configured` | WARN | exactly one half is configured — see the posture table under [Route-level network requirements](#route-level-network-requirements). The payload carries both gate states and the fix |
| ``Admin host allowlist DISABLED by `*` `` | WARN | `ADMIN_ALLOWED_HOSTS` contains `*` — host gate off |
| ``Ignoring every other entry in site.admin.allowed_hosts: `*` disables the host gate`` | WARN | `*` was listed beside other entries; those entries do nothing |
| `Ignoring unusable entries in site.admin.allowed_hosts` | WARN | some entries dropped; each named with its reason |
| `Admin host allowlist INACTIVE: no routable hostname configured` | WARN | the unset/fallback case only — see [inert](#when-the-host-gate-goes-inert) |
| `Admin host allowlist has no enforceable entry; denying both admin surfaces` | WARN | an explicit list where nothing survived — see [above](#when-the-allowlist-cannot-be-enforced) |
| `Invalid CIDR in site.admin.allowed_cidrs, skipping: …` | WARN | an unparseable CIDR entry, with others still usable |
| `Admin CIDR allowlist has no usable range; denying both admin surfaces` | ERROR | a configured `ADMIN_ALLOWED_CIDRS` where **no** entry parsed |
| `Cannot read site.admin.allowed_hosts; denying both admin surfaces` | ERROR | the config could not be read at all (not the same as unset) |
| `Cannot read site.admin.allowed_cidrs; denying both admin surfaces` | ERROR | ditto, for the CIDR list |

`Onetime::Config` emits the operator-facing diagnostics at boot too: the
unenforceable-`ADMIN_ALLOWED_HOSTS` message quoted
[above](#when-the-allowlist-cannot-be-enforced), and a matching WARN for an
`ADMIN_ALLOWED_CIDRS` with unparseable entries — naming the entries, whether
any survive to enforce, and the way out. The reason arrives with the startup
log rather than only on the first admin request.

Per-request denials log at WARN with the host or IP that was refused. Four
distinct messages for four distinct refusals — the client cannot tell the
denials apart, but the operator can:

| Message | Means |
|---|---|
| `Admin surface access denied by host allowlist` | a host was detected and is not on the list |
| `Admin surface access denied: no host could be detected for this request` | `Rack::DetectHost` emitted nothing — a bare-IP or `localhost` `Host:` header, or a malformed name. The allowlist was never consulted, so no entry in it could have helped |
| `Admin surface access denied: forwarded host from an untrusted peer` | see [Forwarded hosts and the admin gate](#forwarded-hosts-and-the-admin-gate) |
| `Admin surface access denied by network isolation` | the client IP is outside `allowed_cidrs` |

The second one is the line to look for if you set `ADMIN_ALLOWED_HOSTS` to an IP
address: no hostname you write into the allowlist can match a request that has
no detected host. Behind nginx, the usual cause is a `proxy_pass` without
`proxy_set_header Host $host;` — see [nginx: the default `proxy_pass` erases
the host](#nginx-the-default-proxy_pass-erases-the-host). Reach admin on a
routable hostname, or set `ADMIN_ALLOWED_HOSTS=*` to turn the host gate off.

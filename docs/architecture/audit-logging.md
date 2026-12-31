# Audit Logging

How Onetime Secret records, retains, and presents accountability data. This
document uses the terminology proposed by ADR-021, which is currently
**Proposed**: **"audit log" is only the feature/entitlement label**
(`audit_logs`); the underlying data is two distinct event streams with different
sources, actor semantics, and retention. A third, operator-facing log exists
outside the entitlement entirely.

| Stream | User-facing name | Answers | Store / retention | Status |
|---|---|---|---|---|
| Secret Activity (#3633/#3635/#3637) | **Secret Activity** | what happened to a secret, and who acted | Valkey/Redis sorted sets, member and guest partitions with separate caps (default 10,000 rows each per org); identical fetches coalesce into one counted row | Shipped |
| Security Events (#2799) | **Security Events** | who did what to the account/org (login, MFA, SSO config) | SQL (`account_authentication_audit_logs`), TTL-based | Backend table live (Rodauth); product surface unstarted |
| Operator audit log | — (colonel-only) | what operators did in the admin console, and which sensitive things they looked at | `ColonelAuditEvent` (Familia; three capped sub-streams) | Shipped, colonel app only |

Do not conflate them. ADR-021 proposes that "audit log" in the strict,
actor-attributed compliance sense means Security Events; Secret Activity began
as access/usage telemetry and has since gained full actor attribution (see
below). The implementation keeps the two in separate stores with separate
retention; correlation happens at the presentation layer, not by merging
backends.

Code identifiers follow the stream names (#3977; ADR-021 Decision 5 proposes
the naming table): Secret Activity uses the `SecretActivity` prefix, the
operator log uses `ColonelAudit*`, the `SecurityEvent` prefix is reserved for
#2799, and the per-domain config loggers are `ConfigChangeLogger` /
`ChangeLogger` (log lines only, not a stream). The `audit_logs` entitlement
label and Rodauth's `account_authentication_audit_logs` table are intentionally
unchanged.

## Secret Activity

### Capture pipeline

Every event flows through one chokepoint on its way to the organization's
trail. Logic classes compute request-scoped facts (actor, network context) and
thread them down; the model layer validates and appends.

```
  Request layer (has cust / request context)          Model layer (no request context)
┌─────────────────────────────────────────┐
│ V1 and V2 secrets logic                 │
│  BaseSecretAction ─── 'created' ────────┼──┐
│  AccessTelemetry ── fetch kinds ────────┼──┤   ┌──────────────────────────────────────┐
│    (secret_get, status_get, previewed,  │  │   │ Receipt                              │
│     creator_status_get)                 │  │   │  Features::AccessTimeline            │
│  ShowReceipt (v1+v2) ─ receipt_viewed ──┼──┼──▶│                                      │
│  RevealSecret / BurnSecret /            │  │   │  record_access_event                 │
│   ShowSecret ── actor_context ──────────┼──┘   │   (per-receipt timeline,             │
│    │                                    │      │    cap 100, saturation guard)        │
│    ▼                                    │      │        │                             │
│  ActorAttribution                       │      │        ▼                             │
│   lifecycle_actor_context(secret)       │      │  record_org_secret_activity_event ◀── lifecycle
│   → {'actor' =>..., 'actor_id' =>objid} │      │   • normalize_actor_attrs            │   transitions
│  Security::RequestContext (ADR-022)     │      │     (CENTRALIZED validation)         │   (revealed!,
│   → net_ip_partial / net_ua_partial /   │      │   • forces receipt/secret            │   burned!,
│     net_ip_hash                         │      │     shortids after the splat         │   expired!,
└─────────────────────────────────────────┘      └────────────┬─────────────────────────┘   orphaned!)
                                                              ▼
                                                 ┌──────────────────────────────────────┐
                                                 │ Organization                         │
                                                 │  Features::SecretActivity            │
                                                 │  record_secret_activity_event        │
                                                 │  (one Lua script per write)          │
                                                 │  sorted sets `secret_activity_member`│
                                                 │   and `secret_activity_guest`        │
                                                 │   (score = last_at, member = id;     │
                                                 │   separate caps, default 10,000)     │
                                                 │  hashes `secret_activity_detail`     │
                                                 │   (id → JSON) and                    │
                                                 │   `secret_activity_count` (id → n)   │
                                                 └──────────────────────────────────────┘
```

Key files:

- `lib/onetime/models/organization/features/secret_activity.rb` — the store
- `lib/onetime/models/receipt/features/access_timeline.rb` — the chokepoint
  (`record_org_secret_activity_event`, `normalize_actor_attrs`) and the
  per-receipt timeline
- `lib/onetime/models/receipt/features/deprecated_fields.rb` — lifecycle
  transitions (CAS-gated; the audit emit fires only in the won-CAS branch, so
  each transition records exactly once — ADR-019)
- `apps/api/v2/logic/secrets/actor_attribution.rb`,
  `access_telemetry.rb`, `base_secret_action.rb` — request-layer capture
- `apps/api/v1/logic/secrets/actor_attribution.rb`, `access_telemetry.rb`,
  `base_secret_action.rb` — the v1 siblings (reveal / burn thread the same
  actor context; v1 records `created`, and `secret_get`/`previewed` only
  for a fetch that did not reveal — the v1 controller always reveals when it
  can — with no network context and no status endpoint)
- `lib/onetime/security/request_context.rb` — network-context reduction
  (ADR-022)

### Event kinds (11)

| Kind | Emitted when | Actor | Repeats share a row |
|---|---|---|---|
| `created` | secret concealed/generated in org context, or by a guest on the org's custom domain | `creator`, or `anonymous` for a guest | no |
| `status_get` / `secret_get` | a third party fetched the status/secret link | tri-state | yes |
| `previewed` | the creator opened their own secret link | tri-state (creator by construction, but **recorded**, never inferred) | yes |
| `creator_status_get` | the creator checked their own secret's status | tri-state | yes |
| `receipt_viewed` | the creator's receipt page loaded (once per receipt, atomic claim) | tri-state | no |
| `revealed` / `burned` | terminal lifecycle transition (CAS winner) | tri-state | no |
| `expired` / `orphaned` | system-detected transition, no acting individual | `system` | no |
| `reveal_failed_undecryptable` | reveal rolled back on undecryptable ciphertext | tri-state (threaded from the reveal) | yes |

"Repeats share a row" means identical events inside one coalesce window are
stored once with a count (see Event record). Lifecycle kinds happen at most
once per receipt, so each is its own row.

"Tri-state" is the computed discriminator (`creator` / `authenticated_other` /
`anonymous`). A fifth value, `unknown`, is the ADR-023 sentinel for an actor —
or an actor-subject relationship — that cannot be established (defensive
branches and the central validator's fail-safe); it never arises on a healthy
path and is id-carrying when an authenticated principal is known.

### Event record

Each organization has these keys (Familia related fields, so they are
removed with the organization):

| Key | Type | Holds |
|---|---|---|
| `secret_activity_member` | sorted set | ids of events on member-owned receipts, events with no receipt, and migrated legacy rows; score = `last_at` |
| `secret_activity_guest` | sorted set | ids of events on receipts a guest created (empty owner); score = `last_at` |
| `secret_activity_detail` | hash | id → the first occurrence's record as JSON (HSETNX) |
| `secret_activity_count` | hash | id → occurrences (HINCRBY) |
| `secret_activity_first_at` | hash | id → earliest occurrence, epoch seconds (kept at the minimum) |
| `secret_activity_trim` | hash | `<partition>:evicted` (rows the cap removed) and `<partition>:last_evicted_at` |
| `secret_activity_events` | sorted set | the pre-coalescing trail; migrated and deleted on first use (see Legacy trail) |

The record is string-keyed:

```
kind                                     — what happened
receipt, secret                          — SHORTIDS (see identifier policy below)
domain_id, domain                        — domain shortid and FQDN (custom-domain shares only)
actor                                    — creator | authenticated_other | anonymous | system | unknown
actor_id                                 — FULL customer objid (authenticated actors only)
net_ip_partial, net_ua_partial,          — privacy-reduced network context (ADR-022;
net_ip_hash, net_country                   fetch events only)
```

Reads add `id`, `count`, `first_at`, `last_at` (the score), and two fields
kept for clients that predate `id`: `at` (= `last_at`) and `nonce` (the `id`
for new rows, the original nonce for migrated legacy rows).

**Event id.** `e1:` plus the first 20 hex characters of SHA-256 over kind,
receipt, secret, actor, actor_id, net_ip_hash, net_ua_partial, net_country,
domain_id and a bucket. For the kinds that repeat (`secret_get`,
`status_get`, `previewed`, `creator_status_get`,
`reveal_failed_undecryptable`) the bucket is `floor(at / window)`, so the
same fetch from the same network and actor inside one window gets the same
id. Every other kind, and every kind when the window is 0, uses a random
bucket and never shares a row. Network context is part of the identity, so
two different clients fetching one link stay two rows.

**Write.** One Lua script (EVALSHA, with EVAL on NOSCRIPT) does HSETNX on
the detail, HINCRBY on the count, sets `first_at` to the minimum, `ZADD GT`
for `last_at` (requests sample their time before the write, so repeats can
arrive out of order; neither end moves the wrong way), and the trim: when
the partition is over its cap it reads the oldest ids, HDELs them from every
hash, ZREMRANGEBYRANK, and adds the number removed to the trim hash. All of
it is one atomic step.

**Read.** `secret_activity_page_with_total(offset:, limit:)` reads the newest
`offset + limit` event IDs and scores from each partition and counts both
partitions in one transaction. The sum of the two counts is the page's
`total`. A coalesced row counts once. The model merges the results by score
descending, then ID descending to match the tie order of ZREVRANGE. It
slices the page and fetches the details with one HMGET per hash after the
transaction. A row evicted before this lookup can be skipped. The API
resolves actors without recounting the events. Callers that need only the
rows can use `secret_activity_events_page(offset:, limit:)`.

**Legacy trail.** Before v0.27.0 the trail was one sorted set of event JSON
(`secret_activity_events`). The first write or read for an organization runs
a Lua script that moves every row into the member partition (id
`l1:<nonce>`, count 1, `first_at` = `last_at` = its time, its JSON as the
detail), deletes the legacy key, and applies the member cap, so existing
history counts toward `SECRET_ACTIVITY_MAX_EVENTS` and newer rows displace
it. Every write uses NX, so the script is idempotent. The migration
`20261127_01_migrate_secret_activity_legacy` does the same for every
organization at once.

**Domain owner.** A member can share on a custom domain that a different
organization owns. Events on that receipt go to the receipt's own
organization and also to the domain owner's trail, in the same partition, so
an organization sees all activity on its branded links. The audience is
bound when the secret is created: `spawn_pair` stamps `domain_org_id` on the
receipt when the domain's owner is not the receipt's `org_id`, and the
second write goes only to that stamped organization, never to a live domain
lookup. A later `Domains::Transfer` therefore does not give the new owner
the events of receipts shared before the move; receipts created after it
are stamped with the new owner. Receipts with no stamp (guests and same-org
members, whose `org_id` is already the owner, and receipts created before
the stamp existed) get no second write. An archived stamped owner is
skipped, and the second write fails on its own without affecting the
first.

### Actor model: recorded, not derived

The trail is a B2B compliance surface, so the stored event is the artifact.
Two rules follow (decided on #3637, with #3639):

1. **Actor is recorded at capture time on every kind.** The UI and exports
   must never derive an implied actor from event semantics (e.g. "`previewed`
   is creator-by-construction") — exported data must match what is rendered.
2. **`actor_id` is the full customer objid, never truncated.** NIST SP 800-53
   AU-3(f)/AU-10, PCI DSS 10.2.2 + Req 8, and the OWASP Logging Cheat Sheet
   all require the identifier to resolve uniquely to an individual; vendor
   practice (CloudTrail `principalId`, GitHub `actor_id`, GCP
   `principalEmail`) never truncates the actor. The repo's shortid convention
   does **not** transfer here: secret/receipt identifiers are shortened
   because the full identifier is a capability token (the identifier IS the
   link); a customer objid grants no access.

The two identifier conventions therefore coexist in one record: `receipt` /
`secret` stay shortids (capability-token policy), `actor_id` is full
(traceability policy). `normalize_actor_attrs` in
`Receipt#record_org_secret_activity_event` enforces the actor half centrally
for every event:

- unrecognized/missing actor fails safe to `unknown` with an error log
  (ADR-023: `anonymous` would assert "unauthenticated", a fact an actorless
  event cannot support; `unknown` never misattributes — the standing
  anonymous-guest `nil == nil` owner-check precedent). A valid `actor_id`
  riding along is kept: record what is known, mark the rest unknown;
- `anonymous` and `system` events never carry an `actor_id`;
- blank ids are dropped; ids containing `@` are dropped with an error log that
  never prints the value (an email must never enter the trail);
- no truncation.

Attribution itself (`lifecycle_actor_context`) runs the anonymous guard
*before* the ownership test, because `Secret#owner?` compares objids and an
anonymous caller (nil objid) fetching a guest-created secret (nil owner)
would otherwise match `nil == nil` and be misattributed as the creator.

### Identity resolution happens at read time

Email and display name **never enter the append-only trail** (GDPR
minimization: erasure requests never have to touch it, and a recorded email
would go stale). Instead, the read endpoint resolves identity per page:

- `ListSecretActivity` (`apps/api/organizations/logic/organizations/list_secret_activity.rb`,
  serving `GET /api/organizations/:extid/secret-activity`)
  collects the distinct `actor_id`s on the page and joins each through
  `OrganizationMembership.find_by_org_customer` — **active memberships only**,
  best-effort per actor (one bad record cannot fail the page).
- The response envelope carries the results as a side map, never by mutating
  events:

```
{ user_id, organization_id,
  records: [ <event>, ... ],            — verbatim trail events
  count, total,                         — page size / org-wide count (saturates at cap)
  details: { offset, limit,
             actors: { "<objid>": { email, extid }, ... } } }
```

- An objid absent from `actors` (removed member, out-of-org actor, legacy
  truncated id) renders in the UI as the bare objid — unresolved but unique,
  the same semantics as CloudTrail's deleted principals. There is **no
  backfill** of historical events (fabricating audit data), so pre-cutover
  8-char actor ids persist in old events and simply never resolve.

The frontend contract lives in
`src/schemas/api/organizations/responses/secret-activity.ts`; the pager in
`src/shared/composables/useSecretActivity.ts`.

### Retention and abuse bounds

Two caps, one TTL rule:

- **Per-receipt timeline**: newest 100 events (`ACCESS_EVENTS_MAX`); once a
  receipt's own timeline is saturated its *fetch* events stop fanning out to
  the org trail, so one hammered link (scanner, monitor) cannot evict every
  other receipt's history. Lifecycle transitions bypass the guard. The
  timeline key's TTL is clamped to its receipt's remaining TTL.
- **Org trail**: two partitions, each keeping its newest rows up to its own
  cap, no TTL (organizations are permanent records). Lowering a cap removes
  that partition's oldest rows on its next write. `receipt_viewed` is
  additionally bounded to once per receipt by an atomic claim (`claim_once!`),
  since the receipt page is not covered by the timeline saturation guard.
- **Why two partitions.** Anyone can create a secret on an organization's
  custom-domain homepage without signing in, so guest `created` events have
  no per-writer bound. With one shared cap, a guest flood would evict every
  member event. Guest events go to their own partition with its own cap, so
  a flood trims only older guest events. Coalescing does not bound creation
  floods (each `created` is its own row); it bounds repeated fetches, and the
  per-receipt saturation guard above still applies to them.
- **Settings** (`features.secret_activity` in `config.defaults.yaml`):

  | Setting | Env | Default | Meaning |
  |---|---|---|---|
  | `collect` | `SECRET_ACTIVITY_COLLECT` | true | false pauses writes; stored rows stay readable |
  | `max_events` | `SECRET_ACTIVITY_MAX_EVENTS` | 10,000 | member partition cap (minimum 100) |
  | `max_guest_events` | `SECRET_ACTIVITY_MAX_GUEST_EVENTS` | 10,000 | guest partition cap (minimum 100) |
  | `coalesce_window` | `SECRET_ACTIVITY_COALESCE_WINDOW` | 3600 | seconds; identical fetches in one window share a row; 0 turns coalescing off |

  The API returns the caps, the window and `trimmed` in `details.retention`.
  `trimmed` is true once a cap has actually removed a row (the trim hash), so
  reaching a cap exactly is not trimmed and raising a cap afterwards does not
  clear it. Rows the pre-v0.27.0 trail dropped under its own cap left no
  record and do not count. The Activity tab uses `trimmed` for the "older
  activity has been trimmed" notice.
- Append is best-effort everywhere: the trail never drives behavior, and a
  failed append must never break a state transition or read path.

The current implementation uses a cap, not a TTL, for Secret Activity
retention. ADR-021 proposes that Secret Activity not be marketed as a
long-horizon forensic archive. A durable export consuming the same fan-out point
is the designated path if that changes.

### Presentation

One display surface: the **Activity tab** of Organization Settings
(`/org/:extid/activity` → `SecretActivityTable.vue`). The `audit_logs`
entitlement (admin/owner roles on plans that include it, enforced server-side
by `require_entitlement_in!`) gates the panel **content only** — the tab is
always visible; unentitled users see an inline upgrade notice, never a hidden
tab (the entitlement-gated-skeleton trap). The table mounts lazily per tab
open, so each visit fetches fresh — desirable for an audit view.
A row with `count` above 1 shows a "×N" badge whose tooltip gives the first
and last times.

## Security Events

The strict-sense audit log (ADR-021 Decision 1): actor-attributed
account/auth/SSO events — login success **and** failure, MFA changes,
password changes, SSO config changes.

Current state:

- Rodauth writes `account_authentication_audit_logs` in the auth SQL database
  (full-auth mode). The first internal reader is the account-diagnose tooling
  (operations + CLI + colonel; #3944).
- The customer-facing product surface (#2799) is unstarted. When built, it
  follows ADR-021 Decision 4's visibility model: every event carries
  **actor / subject / org context**; the individual view is
  actor-or-subject-scoped; the org view is org-context-scoped plus
  subject-less org events — never "everything about this human" across orgs,
  and never detection internals in the individual view. Failed logins appear
  in **both** views.
- Retention: rows are deleted with the account when it is closed or purged
  (#4819). Nothing prunes the rows of live accounts by age yet (#3063).
  ADR-021 flags that a 90-day TTL would undersell SOC 2 expectations
  (≥12 months) if this stream is marketed as the compliance artifact;
  unresolved (ADR-021 open question 1).

## Operator audit log (colonel)

`ColonelAuditEvent` (formerly `AdminAuditEvent`; renamed in #3977) records
operator actions in the admin console and is rendered only by the colonel app
(`ColonelAuditLog.vue`). It sits outside the
`audit_logs` entitlement and outside ADR-021's two-stream model — it answers
"what did *our operators* do," not "what happened in a customer's org."
Mentioned here mostly to prevent the name collision; the one piece of its
contract this document owns is the target-identity policy below.

### Target identity: session verbs

An event's `target` is the public id of the acted-on resource, and for session
verbs that id is **never the raw session id**: a live sid is byte-identical to
the `onetime.session` bearer cookie, and the operator trail is count-capped
with no TTL, so a recorded sid persists a replayable credential (finding F-01,
#4330). Concretely:

- **Per-session verbs** — `session.delete`, `session.revoke`, and per-session
  read verbs such as `session.inspect`: `target` is
  `SessionMetadata.handle_for(sid)`, the same non-reversible handle the
  colonel console renders. One session therefore carries ONE identifier across
  every verb that touches it, so inspect/revoke/delete events correlate with
  each other and with the UI. When the verb has a customer scope
  (`session.revoke`), it goes in `detail` (`detail.custid`, the route param as
  the operator gave it); `detail` must not carry the raw sid either.
- **Per-customer verbs** — `session.revoke_all`: the verb acts on a customer,
  not one session, so `target` is the customer's extid (falling back to the
  raw route param only when it resolves to no customer), with the kill counts
  in `detail`.

History note: `session.delete` events written before #4330, and
`session.revoke` / `session.revoke_all` events written before this policy
landed, carry the old target values (raw sid; raw route custid). They are not
backfilled — pre-policy and post-policy events for the same session/customer
do not correlate by target.

### Three sub-streams, three budgets (#4335)

The operator log is one stream in ADR-021's sense — one prefix, one console,
one export — stored as **three separately-capped sorted sets**. The split is a
storage control, not a product distinction, and the read path merges them back
into one chronological feed tagged with a `trail` field.

| Sub-stream | Written by | Holds | Retention |
|---|---|---|---|
| `events` | `record` | operator MUTATIONS, and two bounded non-operator events (a preview that ended because its account is not a colonel, and an impersonation that stopped) | newest 10,000, no TTL |
| `security_events` | `record_security` | events an **unauthenticated** caller can cause — rate-limiter cap-hits, failed colonel sign-ins (#4339) — and customer **self-service** actions (listed below) | newest 1,000, 7 days |
| `access_events` | `record_access` | authenticated **observations** — curated sensitive reads and dry-run previews | newest 5,000, 30 days |

One invariant explains all three (the **write-frequency invariant** on the
model): a count-capped set with no TTL makes any high-volume writer an
eviction primitive against everything else in the same set. Rather than argue
per writer about rate limits, each class of writer gets its own budget, so no
volume of anonymous telemetry and no amount of console browsing can evict a
single purge or role change.

`access_events` is the newest and the reason CONTRACT 4 changed — see below.
Its retention sits deliberately between the other two: longer than anonymous
telemetry because an observation is an *attributed operator action* and "who
was looking at this account last week" is a real question; still bounded,
because an observation leaves no other mark to correlate against and a
permanent record of everything an operator ever looked at is itself
surveillance data worth ageing out.

### CONTRACT 4, restated (#4335)

The contract used to read *"audit is for mutations; reads never audit."* It now
reads:

> **Reads never write the OPERATOR trail. Curated sensitive reads write their
> own budgeted stream.**

What changed and why: the original phrasing protected `events` from
read-volume, and that protection is intact — no read has ever written there and
none does now. But it also meant the console could disclose a customer's email,
decrypt their live session, or export a year of usage with no record of who
looked, which is the gap #4335 closed. The two goals were never actually in
tension; they only looked that way while there was one collection.

**Curation principle** — an observation is recorded when it *exposes customer
material* or is a *bulk extraction*. Roughly 25 colonel read endpoints stay
unaudited and should: the site banner, the billing catalog, feature flags,
config read-outs and system status disclose nothing about a customer. The test
is the material, not the HTTP verb.

Recorded today:

| Verb | Surface | Why |
|---|---|---|
| `secret.receipt_view` | `GetSecretReceipt` | returns the owner's full email |
| `customer.diagnostics_view` | `GetAccountDiagnostics` | auth-log tail + sessions + lockout state for one person |
| `session.inspect` | `GetSessionDetail` | decrypts one live session (email, IP, UA, org) |
| `session.list_for_customer` | `ListCustomerSessions` | where one named person is signed in |
| `session.list` | `ListSessions` | every row carries email/IP/UA; `search` is a free-text index over addresses |
| `audit.list` / `audit.export` | list + export endpoints, `ots audit list` | reading the flight recorder is itself an operator action |
| `usage.export` | `ExportUsage` | up to 365 days, SCANs 10k secrets + every customer record |

Two notes on the edges. `POST /organizations/:org_id/investigate`
(`organization.investigate`, #4336) records to the **operator** trail rather
than here: it does not merely read local state, it issues an authenticated
outbound call to Stripe about a named customer, which is an action with an
effect outside this system. And a **dry-run preview** (#4337) is an observation
by the same test — it mutates nothing but enumerates exactly what a destructive
run would touch — so previews land here with `result: 'preview'`.

`record_access` is fail-open always, with no `fail_closed` keyword. Its writers
mutated nothing, so there is no destroyed-with-no-trail outcome for failing
closed to surface; all it could do is take the console down over a broken audit
write while an operator is trying to read something.

### Attempts, not just effects (#4337)

Two families of operator action changed nothing and therefore recorded
nothing. Both now record — and they go to **different trails**, which is the
distinction worth holding on to.

**Dry-run previews → the observation trail.** A preview mutates nothing, but it
enumerates exactly what a destructive run would touch: the message count a
purge would delete, the members and domains an org delete would take with it,
the addresses a replay would re-fire. That is reconnaissance, and several of
these ops default to `dry_run: true`, so the preview is the step an operator
always takes first — the one that used to leave no trace at all. Each records
one event with the op's **own verb and target** (so a preview and the apply
that followed read as one sequence when filtered by verb), `result: 'preview'`,
and `dry_run: true` in the detail. Volume lands on the budgeted stream by
design, never on the operator trail.

Covered: `org/reconcile`, `org/delete`, `org/transfer_ownership`,
`org/entitlement_override`, `memberships/entitlement_override`, `dlq/purge`,
`dlq/replay`, `domains/remove`, `domains/transfer`, `domains/repair`,
`domains/ensure_domain_configs`, `email/send_test`,
`email/sync_provider_feedback`, `customers/change_email`,
`customers/reconcile_role_index` (the last gated on a known actor, since its
report-only path is also reachable with `actor: nil` — ADR-023: never
fabricate an actor).

**No-change attempts → the operator trail.** Suspending an already-suspended
account, setting a role to the role it already holds, re-applying the current
plan: these ops used to return `:no_change` and skip the audit write under an
"only audit an actual change" rule. That rule was reading the trail as a log of
*effects*; it is a log of *what operators did*. Reaching for `colonel` on an
account that already holds it is the same reach for the same privilege, and a
trail that goes quiet for it can show nothing while an operator repeatedly
probes a privileged account. These record under the op's normal verb with
`detail: { outcome: 'no_change', ... }` — **not** `fail_closed`, since nothing
was destroyed or revoked.

Covered: `customers/set_suspension`, `customers/set_role`,
`customers/set_plan`, `customers/set_verification`, `memberships/set_role`,
`org/set_plan`, `customers/change_email`, `org/entitlement_override`,
`memberships/entitlement_override`, `memberships/add` (a repeat-add records
the role the member currently holds), `dlq/purge`, and `dlq/replay` (a live
purge or replay of an already-empty queue — the operator fired the verb;
whether a consumer emptied the queue first must not decide whether the trail
shows the attempt).

The second wave (`change_email`, the two `entitlement_override`s) surfaces its
`:no_change` status to the operator rather than silently skipping, and those
three — plus `dlq/replay`, whose `:empty` check precedes its dry-run branch —
can discover a no-change during a dry run. The two-trail split resolves that
interplay: a no-change discovered by a **live** call is a mutation attempt and
lands on the operator trail as above; one discovered by a **dry run** stays on
the observation trail as a preview (with `outcome: 'no_change'` added to the
preview detail), because previews never write operator-trail rows and
`dry_run: true` is most of these ops' default.
`customers/change_email` is the arguable member — asking to change an address
to itself carries less intent — but it is also the highest-value verb in the
trail, and a `:no_change` answer confirms the account currently holds the
requested address, so a repeated same-address probe is exactly the pattern the
trail must not go quiet on.

An op that *refuses* on no-change rather than skipping was already audited (the
refusal path) and is unchanged. `email/ingest_feedback`'s all-rejected-batch
path also stays unaudited on purpose: a batch that accepts nothing is an honest
pipeline outcome, not an operator reaching for a named target.

**One envelope for both families (#4366).** Both row shapes above were
re-typed by hand in every op, and the correctness of the whole feature rested
on ~28 hand-written kwarg lists agreeing with one another.
`Onetime::Operations::AuditAttempt` (`lib/onetime/operations/audit_attempt.rb`)
now owns the envelope, and an op composes it with `include`.
`record_no_change_attempt(detail)` writes the operator-trail row
(`ColonelAuditEvent.record`, `result: :success`);
`record_preview_observation(detail)` writes the observation-trail row
(`ColonelAuditEvent.record_access`, `result: 'preview'`).

The three marker fields the feature rests on are structural now rather than
conventional. `result:` is no longer a kwarg a call site types; it is decided
by which of the two methods you call. `outcome: 'no_change'` and
`dry_run: true` are merged into the detail **last**, so a call site cannot
displace them. And there is no `fail_closed` parameter to pass, so a
no-change row cannot be fail-closed by construction — a no-change destroyed
nothing, so there is no irrecoverable fact for a hard failure to protect, and
hard-failing an idempotent no-op would be a regression rather than a
safeguard. Ops recording an *applied* effect still call
`ColonelAuditEvent.record` directly and keep their `fail_closed: true`.

What stays at the call site is the detail hash, and the per-op security
rationale comment above the branch that decides to emit. Those comments are
genuinely per-op — why *this* verb's no-change is worth a row, why *these*
fields and not others — and they are the most valuable text in these files.
The module replaces none of them; it owns only the parts that must be
identical everywhere.

It is a **sibling** of `Onetime::AuditReason` rather than part of it. Reason
policy has real per-op variance the envelope does not:
`customers/set_suspension` keeps `reason:` present unconditionally on SUSPEND
but omit-when-absent on UNSUSPEND, so a module that auto-merged the reason
would break that shape. The two concerns compose at the call site instead —
`record_no_change_attempt(with_reason(purged: 0))`.

Three hooks carry the per-op parts: `audit_actor` (defaults to `@actor`),
`audit_verb` (defaults to the class's `AUDIT_VERB`), and `audit_target` (no
default — it raises `NotImplementedError` rather than let an op record a row
against nil). `audit_verb` is overridden where the verb is direction- or
action-dependent: `customers/set_suspension` (suspend vs unsuspend) and both
`entitlement_override` ops, whose verb is computed from `@action`.

Every op that records a preview or a no-change attempt composes the module —
`customers/change_email`, `customers/reconcile_role_index`,
`customers/set_role`, `customers/set_plan`, `customers/set_suspension`,
`customers/set_verification`, `dlq/purge`, `dlq/replay`,
`domains/ensure_domain_configs`, `domains/remove`, `domains/repair`,
`domains/transfer`, `email/send_test`, `email/sync_provider_feedback`,
`memberships/add`, `memberships/set_role`,
`memberships/entitlement_override`, `org/delete`, `org/entitlement_override`,
`org/reconcile`, `org/set_plan`, `org/transfer_ownership`. Nothing builds the
envelope inline any more, so `result:` and `dry_run:` rest on construction
rather than on review attention.

Folding in `email/sync_provider_feedback` CHANGED one row's shape, the only
payload change in the consolidation. Its preview detail never carried
`dry_run: true` — the applied and preview paths share one `sync_detail`
builder, and the two were told apart by `sync_status_stamped`, an inverted
proxy for the marker. Composing the envelope adds the real marker, which is
the point: `dry_run:` is now merged by construction on every observation row
without exception. Its unit spec asserts the key explicitly, since
`hash_including` would not notice it leaving again.

Two of the nine preview-only emitters folded in last carry a target their
call path threads as an argument rather than holding in an ivar
(`domains/remove` takes the plan, `org/reconcile` the org extid). Their
`audit_target` reads the ivar the op's own failure audit already reads —
`@domain.extid` and `@org.extid`, identical values at emit time, since both
dry-run paths return before the mutation that could move them — and the
threaded argument is underscored rather than dropped, so the emitters keep
signatures parallel to their applied-event siblings.

### What the security-telemetry stream holds (#4339)

`security_events` started as the home for rate-limiter cap-hits — the
throttles that an unauthenticated caller can drive
(`auth.reset_request_throttled` and its `email_login_request`,
`verification_resend`, `unlock_account_request`, `create_account`,
`login_source` and `conceal_secret` peers). It now also holds the cap-hits of
the per-customer limits on actions
that reach outside this system (`sso.diagnostics_throttled`,
`domain_sender.test_email_throttled`; `Onetime::Security::PerCustomerRateLimit`),
**failed colonel sign-ins**, and customer **self-service actions** (next
section).

| Verb | Emitted by | Trail |
|---|---|---|
| `colonel.signin` | `SyncSession` (full) / `AuthenticateSession` (simple) | `events` |
| `colonel.signin_failed` | `after_login_failure` hook (full) / `AuthenticateSession` failure funnel (simple) | `security_events` |

A successful colonel sign-in has been audited since the trail gained a signal
for operator *presence*. A failed one recorded nothing, and both emitters said
why: the operator trail is capped by count with no TTL, so an event an
unauthenticated caller can trigger is a log-eviction primitive against it. That
argument was correct and is why the success write stays a `record` into
`events` — but it stopped being an argument for recording *nothing* once the
store grew a second budget. So the highest-signal security event the trail
could hold, somebody working through passwords against a real admin account,
was the one event it did not hold.

Four properties are worth knowing:

- **Only real colonel accounts.** Nothing is recorded unless the attempted
  identity resolves to a Customer holding the colonel role. An event per
  submitted address would let anyone mint rows for strings they invented; the
  curated signal is "an actual admin account is being targeted."
- **The target is the obscured email**, as with every other event on this
  stream — never the raw address, never an extid (nobody has proven they are
  that account) and never an internal objid. Events ship to the external
  `ColonelAudit` sink at write time, so the payload has to be safe to leave the
  process. `detail` carries only `auth_mode` (`simple`/`full`) and a coarse
  `failure_reason` (`invalid_credentials` — Rodauth's login-failure hook cannot
  tell "no such account" from "wrong password", and the case where simple mode
  could tell records nothing anyway). No client IP: this event is for
  *detection*, and the origin is in the auth log line each site already writes.
- **No throttle of its own.** Budget separation is the control (the
  write-frequency invariant above): a flood here evicts only other anonymous
  telemetry, and the login rate limiter already gates the surrounding path.
  At most one event per failed attempt.
- **Two verbs, not a parent and a child.** `colonel.signin_failed` is
  deliberately *not* spelled `colonel.signin.failed`: the reader's verb filter
  matches exactly or as a dotted category prefix, so the dotted spelling would
  silently widen the existing `colonel.signin` filter from "who signed in" to
  "who tried". As siblings each is separately filterable and `colonel` still
  rolls both up — which matters more than usual here, since the two live in
  different collections with different retention.

The shared guard lives in `Onetime::ColonelSigninFailure` (the
`Onetime::AuditReason` shape: one small module under `lib/onetime/` owning one
cross-cutting audit concern), so the two auth modes cannot drift on the lookup,
the role gate, the obscured target or the fail-open rescue. It never raises: a
sign-in failure must fail the same way, at the same speed, whether or not the
audit write worked.

Out of scope: the Rodauth SQL audit log
(`account_authentication_audit_logs`) is a separate stream with its own writer
and is untouched.

### Customer self-service actions

A customer acting on their own account, workspace or domain writes the
security trail, never the operator trail, for the reason the security trail
exists: any customer can repeat the action at will, and on the count-capped,
no-TTL operator trail each repeat would evict an operator record.

| Verb | Self-service path | How it is routed |
|---|---|---|
| `customer.purge`, and the `organization.delete` / `session.revoke_all` / `membership.remove` it composes | closing one's own account | `Customers::Purge` with `self_service: true` |
| `customer.change_email` (applied, refused, no-change) and the `session.revoke_all` it composes | redeeming one's own email-change link (`POST /api/account/confirm-email-change`, unauthenticated; a refused link stays live) | `Customers::ChangeEmail` with `self_service: true` |
| `organization.delete` | deleting one's own workspace (`DELETE /api/organizations/:extid`) | `Org::Delete` with `self_service: true` unless the caller is a colonel |
| `domain_sender.test_email_sent` | a domain's sender settings, "Send test" | `SendTestEmail` calls `record_security` unless the caller is a colonel |
| `sso.diagnostics_run` | a domain's SSO settings, "Check saved configuration" | `RunDiagnostics` calls `record_security` unless the caller is a colonel |

The same verbs from an operator surface (colonel API, `bin/ots`) still write
the operator trail. So does a colonel on the last three customer endpoints:
`require_entitlement_in!` lets a colonel through on any org or domain, and
that call is operator activity.

Self-service writes are fail-open, as every `record_security` write is: the
organization delete and session revoke-all that fail closed on an operator
path do not here, because a caller-drivable abort-on-write-failure is an
abort primitive (see `record_security`). An op's failure wrapper (`audit_failures`) is off for
a self-service call, so a raise there leaves no audit row on either trail;
the exception still propagates.

### A plan preview that the middleware ended

A plan preview (ADR-020) applies only while the session's account is a
mailbox-verified colonel. When the account is not, the preview middleware
(`Onetime::Middleware::EntitlementPreviewContext`) removes the preview from
the session and writes `entitlement_preview.end`. The event is best-effort:
it shows that a preview ended, and it is not an exact record of each end.

| Verb | Emitted by | Trail |
|---|---|---|
| `entitlement_preview.set`, `entitlement_preview.clear` | `SetEntitlementPreview` | `events` |
| `entitlement_preview.end` | `EntitlementPreviewContext` | `events` |

The request that ends a preview comes from an account that is not an
operator, but the event is in the operator trail, next to the set and clear
events. Three things limit how frequently the event is written:

- Only a colonel can start a preview, so the event needs a session in which
  a colonel started one.
- The end removes the preview keys from the session. After the request
  saves the session, the next request of the session writes nothing.
- A request tries to set the end claim below before it writes. For 60
  seconds, a request for the same account and the same preview values that
  finds the claim set does not write.

This is a limit on the rate. It is not one write for each preview: see
"Cases with more than one event" below. The `entitlement_preview` filter of
the console returns the three verbs together.

- **Actor and target are the account's extid**, as in the set event. `detail`
  carries the `planid` of the preview and `ended_by`: `role_removed`,
  `mailbox_unverified` or `account_missing`. It carries no session
  identifier, no key name of an override set and no email address.
- **The event is best-effort.** The middleware tries to write one event for
  each ended preview. This is not a guarantee. An ended preview can have no
  event, or more than one event. The cases are listed below. Do not use the
  events as an exact count of ended previews.
- **How the middleware tries to write one event.** The middleware removes the
  preview keys from the session, then writes the event. The next request of
  the session has no preview key and writes nothing. Requests that are in
  flight together each have the keys: one atomic claim (`SET NX`, 60 seconds,
  key `entitlement_preview:end:<digest>`) lets one of them write the event.
- **A probe request writes no event.** A request that is marked not to save
  the session (a probe path, `Onetime::Middleware::SessionSkip`) does not
  apply the preview, leaves the keys in the stored session and writes no
  event. The next request of the session that is not marked writes the
  event. A session that sends only probe requests after the end gets no
  event.
- **Other cases with no event.** A failed audit write (see "Fail-open"
  below). A session that cannot remove its keys: each request writes an
  error line and no event. A second end with the same account and the same
  preview values in the 60 seconds of the claim is not recorded. A preview
  with a plan id only has one claim for the account and the plan.
- **Cases with more than one event.** The event is written before the
  session is saved. If the stored session has the keys again after the
  60 seconds (the save failed, or a request that loaded the session earlier
  saved it afterwards), a later request records the end again. A datastore
  error on the claim does not stop the event, so requests in flight together
  can then each write one.
- **A session that names no account writes a log line and no event.** There
  is no account to record as actor or target.
- **Nothing is recorded where nothing ends**: a request on which the system
  roles are not in force (`Onetime::AdminReach`), and a request on which the
  account cannot be loaded. The preview keys stay in the session.
- **Fail-open.** The preview is removed before the write, so an audit failure
  cannot keep a preview active. A failed write leaves no stored event, and
  the request is still served.

### Write-failure posture (#4333)

`ColonelAuditEvent.record` is best-effort by default: a failed audit write is
logged and swallowed, because it must not break the operation that called it.
DESTRUCTIVE verbs opt out with `fail_closed: true` and raise
`Onetime::AuditWriteFailure` instead — customer purge, organization delete,
customer/membership role change, session delete/revoke/revoke-all, account
suspend/unsuspend, secret delete, DLQ purge, custom-domain remove, membership
remove. What they share: the action destroys or revokes the very records that
would otherwise evidence it. A self-service organization delete or session
revoke-all writes the security trail fail-open instead (see "Customer
self-service actions").

Be precise about the guarantee. Almost every call site records *after* its
mutation, so failing closed does **not** roll anything back and does not
prevent the destruction — it refuses to report success. The operator gets a
hard failure naming the verb and target rather than a green response over an
empty trail. Prevention would require recording before mutating; nothing does
today.

Every fail-closed call site also sits inside an `Onetime::AuditedFailure`
wrapper, which records a `result: :failure` event for whatever the op raises.
That wrapper is verb-preserving for every exception class **except this one**.
An escaping `AuditWriteFailure` is recorded under its own verb,
`audit.write_failure` (`Onetime::AuditedFailure::AUDIT_WRITE_FAILURE_VERB` —
one emitter, so the constant lives on the module), at the **original target**,
with the original verb in the detail as `failed_verb`:

```
verb: audit.write_failure   target: ur_abc   result: failure
detail: { failed_verb: 'customer.purge', error: '…', message: '…' }
```

Recording it under `customer.purge` instead would be actively wrong rather
than merely unhelpful. The follow-up write is fail-open and runs a moment
later, so a transient datastore blip typically lets it *succeed* — and the
only stored event for a purge that really did destroy the account would be an
affirmative `customer.purge / result: failure`. Anyone reconciling "did this
account get deleted?" would get a wrong answer instead of a visible gap. Read
the `audit.write_failure` pair as "the trail is missing an event for X", never
as "X failed". Same shape for `organization.delete`, `customer.set_role`,
`customer.suspend`, `session.revoke_all`, `secret.delete`, `queue.dlq.purge`,
`domain.remove` and `membership.remove`.

`audit` is a new leading category rather than a dotted child of the failing
verb on purpose: the reader matches a verb exactly or as a dotted prefix, so
`customer.purge.write_failure` would fold these straight back under the
`customer.purge` filter. The console needs no change to show them —
`VERB_CATEGORIES` in `ColonelAuditLog.vue` is a superset-tolerant convenience
menu, not an allowlist, so an uncategorised verb still lists under "All".

`record_security` is fail-open always and has no opt-out keyword: its writers
are reachable by unauthenticated callers, and an abort-on-write-failure mode
there would be an abort primitive over whatever path emitted the telemetry.
Refusal records inside otherwise fail-closed ops (`Memberships::Remove`,
`Memberships::SetRole`) also stay fail-open — a refusal mutated nothing.

### Durability: the sink is the record, Valkey is the cache (#4334)

After an event is successfully built, the write path attempts two destinations
**in this order**:

1. **The sink** — a structured log line on the dedicated `ColonelAudit`
   SemanticLogger category, emitted *before* the datastore write. Message
   `colonel.audit`, payload = the stored event plus `trail`
   (`events` / `security_events`). This is the durability story: it leaves the
   process immediately and nothing in the codebase can retract it.
2. **The cache** — the capped sorted sets. Recent, filterable, bounded; what
   the console, the export endpoint and the CLI query. Not an archive, and
   never sized to be one.

For a successfully built event, a Valkey outage, eviction, or trim cannot lose
an already-emitted sink record. The destinations are independent in both
directions: a sink failure is caught and logged and never costs the Redis write
or the caller; a datastore failure never un-emits the sink line. An event-build
failure happens before sink emission, so it leaves neither destination; the
audit-write failure is then the diagnostic signal.

By default the sink rides the console appender (stdout in server modes, stderr
under the CLI). An **optional syslog appender**, filtered to the `ColonelAudit`
category and **default off**, ships it separately — `audit.syslog` in
`etc/defaults/logging.defaults.yaml`, `LOG_AUDIT_SYSLOG=true` to enable, with
`LOG_AUDIT_SYSLOG_URL` / `_LEVEL` / `_FACILITY`. A local `syslog://` URL needs
no third-party gem; a remote `tcp://` / `udp://` URL needs `syslog_protocol`
(and `net_tcp_client` for TCP), which are not bundled — the appender is then
skipped with one boot warning and the stream still reaches stdout.

The sink's level is pinned in code (`SINK_LEVEL`), not read from the logging
config: the durability story must not go quiet because the application default
level was raised. Turning it off is a routing decision at the collector.

### Reading and exporting (#4334)

Three readers, one projection — `Onetime::ColonelAuditReader` (`lib/`, so the
CLI reaches it without an app autoloader) owns the merge of all three trails,
the `actor` / `verb` filter semantics, and the **field allowlist**
(`id, actor, verb, target, result, detail, created, trail`):

| Surface | Entry point | Body |
|---|---|---|
| Console list | `GET /api/colonel/audit` | JSON page + pagination |
| Console export | `GET /api/colonel/audit/export?format=csv\|ndjson` | `text/csv` / `application/x-ndjson` attachment |
| Shell | `bin/ots audit list [--limit] [--actor] [--verb] [--format text\|json\|csv\|ndjson]` | terminal table or a serialisation |

The export route is the one colonel route that is not `response=json`: Otto's
Logic-class handler never sees the Rack response and its JSON handler always
re-encodes the body, so the download uses the `Klass.method` route form
(precedent: `GET /ask Internal::ACME::AskHandler.call`). Because the body is not
JSON it has **no Zod schema** — documented in
`src/schemas/api/internal/responses/colonel-audit.ts`; the fields it serialises
are the same allowlist `colonelAuditEventSchema` already types. All three
surfaces mutate nothing and write nothing to the operator trail; each records
one observation of its own (CONTRACT 4, above).

`trail` was added to the allowlist by #4335 and is **appended**, so every
incumbent CSV column keeps its index. It exists because retention now differs
per sub-stream: without it a reader cannot tell whether a missing old row was
evicted by a count cap, expired by an age bound, or never written. The value is
derived at merge time from which collection a row came from — nothing is stored
on the member and no historical event needs backfilling — and it uses the same
names the sink has tagged its lines with since #4334, so a line in the log
stream and a row in the console are finally the same record.

**CSV cells are guarded against formula injection.** The trail carries operator
free text — the #4338 `reason`, the session-console search term, an identifier
that resolved to nothing — and a CSV export is a file somebody opens in Excel
or Sheets, where a cell beginning `=`, `+`, `-`, `@` (or a tab/CR the importer
strips before looking) is *executed* rather than displayed. `ColonelAuditReader`
therefore prefixes such a cell with an apostrophe, the standard "this is text"
marker, as the last step of CSV serialisation. It applies to the finished cell
string, so the JSON-encoded `detail` is covered too. Nothing stored changes,
and **NDJSON is untouched**: it has no formula problem, and adding a character
would corrupt the lossless serialisation its consumers parse.

### Retention narrows only via the constants (#4334)

`trim!`, `trim_security!` and `trim_access!` are public and used to take their
arguments at face value, so `trim!(0)` was a one-call wipe of the operator
trail — a destructive primitive on the audit API. All now **clamp in the
widening direction**: a cap below the trail's `MAX_*` constant is raised to it,
and a positive `max_age` below the trail's retention constant is raised to it
(a non-positive `max_age` still disables the age pass, which keeps *more*).
Narrowing retention is a change to the constants — a code change under review.

Stated honestly: this bounds the audit API, not the Familia collection behind
it. `ColonelAuditEvent.events.clear` still exists and is what test setup and
deliberate operator surgery use; no application code calls it, and the sink
above is untouched by anything done to Valkey.

### The operator's reason — optional now, required later (#4338)

The trail recorded *what* an operator did and to whom, and never *why*.
"`ur_colonel` purged `ur_alice`" cannot be told apart from a GDPR erasure, a
mistake, or an insider clearing their tracks without leaving the system to find
the ticket. Every destructive verb now takes an **optional** `reason:` and puts
it in its audit `detail`.

`Onetime::AuditReason` (`lib/onetime/audit_reason.rb`) is the one place the
rules live, so twelve ops cannot drift:

- **Blank is absent.** Stripped; an empty or whitespace-only reason is `nil`,
  never `""` — an empty string in the trail reads as "they gave a reason" when
  they did not.
- **Absent means unchanged.** With no reason the `detail` hash is
  byte-for-byte its pre-#4338 self; there is no `reason: nil` key. That is what
  lets this ship without touching a single incumbent expectation.
- **`MAX_LENGTH` is 255**, one under `MAX_DETAIL_VALUE_LENGTH`, so a reason that
  passes validation is never silently clipped on the way into storage.
  `reason` is deliberately *not* matched by `SENSITIVE_KEY_PATTERN`.

`customers/change_email` was the op that had not adopted the module: it did
not include `Onetime::AuditReason` and stored `@reason` raw, so a long
`--reason` from the CLI passed unvalidated and landed truncated by the audit
model's 256-char per-value bound — the silent clip `MAX_LENGTH` exists to
prevent. It now includes the module, normalizes both `@reason` and `@ticket`
through `normalize_reason`, and shares one `with_provenance` helper between
its no-change and applied events so the two rows carry identical provenance
(#4366).

It rides **inside `detail`**, not as a new top-level field: `ColonelAuditReader`'s
allowlist, the `colonelAuditEventSchema` Zod shape and the CSV header are one
linked contract, and `detail` is already rendered and exported as stored (the
CSV formula guard above is a spreadsheet-safety prefix on the cell, not an edit
to the value).

Surfaces: the console's `AdminConfirmDialog` grows an optional textarea
(`requestReason`) whose value is emitted with `confirm`; every destructive
colonel adapter reads it through one
`ColonelAPI::Logic::Base#operator_reason_param` (POST → body, DELETE → query
string, because DELETE bodies are not reliably parsed across this stack); and
the CLI peers take `--reason`.

It also rides the **no-change** events (#4337) and the **preview**
observations — an attempted-but-no-op action and a reconnaissance preview each
have a why. The one exception is the membership refusal events, whose `detail`
key `reason` already means the refusal *status* and predates this change: one
key cannot mean two things, and a refusal mutated nothing, so what a reviewer
needs there is why the *system* said no.

**Optional is this step, not the destination.** Nothing rejects a call that
omits a reason yet; the flip to required happens once every surface is
confirmed to be sending one, and it happens in `AuditReason` plus the adapters'
validation, not in each op.

## Cross-cutting rules

- **Never fabricate an actor** (ADR-023): where the actor or its relation to
  the subject cannot be established, record what is known and mark the rest —
  never a convenient default that asserts an unsupported fact. Attribution is
  best-effort observability: log the anomaly (`OT.le`), never raise into the
  consume path.
- **At-most-once emission** (ADR-019): lifecycle audit events fire only inside
  the won-CAS branch of their state transition; concurrent losers record
  nothing.
- **Privacy reduction at capture** (ADR-022): network context is stored only
  as partial IP (last IPv4 octet zeroed), stripped/truncated UA, and a keyed
  HMAC over the partial IP for correlation without disclosure. Raw IP / full
  UA are architecturally unavailable at the capture layer.
- **One authority per value** (ADR-027 spirit): actor validation lives in
  exactly one place (`normalize_actor_attrs`); identity resolution lives in
  exactly one place (`ListSecretActivity`); neither is duplicated per call site.

## Known divergences and open items

- ~~ADR-023's `unknown` actor is not yet in the recognized enum.~~ Resolved
  2026-08-02: ADR-023 ratified (Accepted). `unknown` is in
  `RECOGNIZED_ACTORS` (id-carrying), the nil-secret branch and the central
  validator's fail-safe both record it, and the frontend `KNOWN_ACTORS` +
  i18n label render it. Ratification also surfaced and fixed the v1
  reveal/burn paths, which threaded no actor context and recorded
  authenticated consumers as `anonymous` — see ADR-023's ratification note.
- ~~ADR-021's context table predates #3639/#3637.~~ Resolved 2026-08-02: a
  status note in ADR-021 marks the table's "Actor attribution: No" row as
  describing the pre-#3639 state; its terminology and scoping decisions
  stand.
- Security Events retention target and org-tier IP/geo granularity await
  counsel review (ADR-021 open questions 1–2).

## References

- [ADR-019](../adr/adr-019-at-most-once-secret-reveal.md) — At-most-once secret reveal (CAS claims the audit emit rides on)
- [ADR-021](../adr/adr-021-audit-log-terminology-and-stream-scoping.md) — Audit log terminology & event-stream scoping (Proposed)
- [ADR-022](../adr/adr-022-secret-activity-network-capture-privacy.md) — Secret Activity network-capture privacy stance
- [ADR-023](../adr/adr-023-audit-actor-attribution-accuracy.md) — Audit actor attribution accuracy (never fabricate an actor)
- Issues: #2799 (Security Events), #3633/#3635/#3637 (Secret Activity),
  #3639 (lifecycle actor), #3640 (network context)
- Full-objid decision record:
  https://github.com/onetimesecret/onetimesecret/issues/3637#issuecomment-5156586408

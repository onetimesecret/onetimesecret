# docs/specs/incoming-secrets/memo-design.md
---

# Incoming secrets: owner-shaped memo and request links

> **Status (2026-11-30):** Proposed. Nothing here is implemented. Prompted by a
> customer collecting secrets from their own customers who could not match
> anonymous submissions to the sender. Phase B (request links) shares this file
> while it is a proposal; split it into its own spec when it is scheduled.

## Problem

Incoming secrets are anonymous by design. The only context a submitter can add
is the memo, and today the memo is:

- optional on the frontend (`validateMemo` and `isFormValid` in
  `src/shared/composables/useIncomingSecret.ts`) and the backend
  (`CreateIncomingSecret#raise_concerns`);
- capped at 50 characters. On custom domains the cap is fixed
  (`IncomingConfig::DEFAULTS[:memo_max_length]`); the canonical domain reads
  `features.incoming.memo_max_length` (`INCOMING_MEMO_MAX_LENGTH`);
- labelled and prompted with fixed i18n strings (`incoming.memo_label`,
  `incoming.memo_placeholder`). `IncomingMemoInput` accepts a `placeholder`
  prop, but `IncomingSecretFormBody` never sets it; the label and `aria-label`
  are hardcoded; the `incoming.memo_hint` line is commented out.

Owners collecting secrets from outsiders (onboarding, support, HR, MSPs) get
blank or unhelpful memos and cannot tell who sent what.

The memo is plaintext. It is stored on `Receipt#memo`, echoed in the
`CreateIncomingSecret` response, included in the receipt's `safe_dump` for
anyone holding the receipt key, and shown in the notification email body
(deliberately not the subject). Anything below keeps that boundary: the memo
identifies a submission and never carries the sensitive content.

## Proposal

Two phases. Phase A answers the customer's request as asked. Phase B records
which link a submission came from, set by the owner rather than typed by the
submitter.

```mermaid
flowchart LR
  WS["Workspace domain settings<br/>recipients, passphrase_required, max_ttl<br/><b>+ memo_label, memo_prompt, memo_required</b><br/><b>+ request links (B)</b>"]
  IC["IncomingConfig settings_json<br/><b>+ memo_* keys</b>"]
  GC["GET incoming config<br/>RecipientResolver#config_data<br/><b>+ memo_label, memo_prompt, memo_required</b>"]
  F["Submission form<br/><b>owner copy, required check,<br/>memo first when required</b>"]
  C["CreateIncomingSecret<br/><b>reject blank when required</b><br/><b>consume request atomically (B)</b>"]
  M["Receipt + notification email<br/>memo in body<br/><b>+ Request: label (B)</b>"]
  WS --> IC --> GC --> F --> C --> M
  L["/incoming/r/&lt;id&gt; (B)"] -.-> F
```

Bold items are new.

### Phase A: per-domain memo settings

Three keys added to `IncomingConfig::SETTING_DEFAULTS`, alongside
`passphrase_required` and `max_ttl`:

| Key | Type | Default | Notes |
|---|---|---|---|
| `memo_label` | string, ≤ 40 chars, plain text | `nil` | Blank uses the translated default ("Memo") |
| `memo_prompt` | string, ≤ 80 chars, plain text | `nil` | Placeholder only. Blank uses the translated default. The hint line keeps the translated `incoming.memo_hint` so the same sentence is not shown twice |
| `memo_required` | boolean | `false` | Enforced on the server, not only in the form |

Storage and validation:

- String keys are normalized at the model level, so `apply_settings` and
  `create!` both get it: `sanitize_plain_text` (already included in
  `IncomingConfig`), strip, blank to `nil`, then the length check.
  `invalid_setting` only reports a bad key; it does not normalize.
- `PutIncomingConfig#validate_settings` accepts the new keys.
- Colonel needs no change: `ConfigRegistry` exposes no incoming settings and
  `IncomingConfig::FIELD_SPECS` covers `enabled` only.

Public config:

- `RecipientResolver#config_data` does not spread settings today; it derives
  fields such as `passphrase_input_required`. It gains `memo_label`,
  `memo_prompt` and `memo_required` the same way.
- Canonical domain: `config_data` uses `settings = {}` for canonical today, so
  canonical support is new behaviour. Add `features.incoming.memo_required`,
  `memo_label` and `memo_prompt` to `etc/defaults/config.defaults.yaml`, with
  ERB coercion for the boolean (`ENV['INCOMING_MEMO_REQUIRED'] == 'true'`, per
  the String-leak note in `lib/onetime/config.rb`) and the same caps and
  sanitization for the operator strings.

Server enforcement:

- In `CreateIncomingSecret`, after the memo is sanitized and re-truncated in
  `resolve_recipient_and_config`, reject a memo that is blank after strip when
  required. This catches whitespace-only and tag-only memos. Follow the
  passphrase precedent:
  `raise_form_error ..., field: :memo, error_key: 'api.incoming.errors.memo_required'`.

Form behaviour:

- `IncomingMemoInput` gains `label` and `required` props. The asterisk shows
  whenever the memo is required, not only on error, and `aria-label` follows the
  label.
- `isFormValid` includes the memo check, mirroring `passphraseValid`, so the
  submit button stays disabled. Changing `validateMemo` alone leaves it enabled.
- When the memo is required it moves above the secret field, so the submitter
  answers "who are you" before pasting the secret. This applies to `/incoming`
  and the branded homepage (`BrandedHomepage.vue`), which embeds the same form
  body.
- Owner copy has one language and displays as written in every locale. The
  defaults stay translated. The settings hint says so.
- The notification email uses the owner's `memo_label` in place of "Memo:" when
  set (escaped with `h()` in HTML, as the memo is).

Owner settings form (`DomainIncomingConfigForm.vue`) adds the three controls
and a fixed warning:

> The memo is not encrypted. It is stored with the receipt and sent in the
> notification email. Ask for a reference, never for the sensitive thing itself.

```
Today                          Phase A (required)
┌──────────────────────────┐   ┌──────────────────────────┐
│ Recipient  [Support ▾]   │   │ Recipient  [Onboarding ▾]│
│ Secret     [..........]  │   │ Your company *           │
│ Memo                     │   │ [Company name or email   │
│ [Brief description (e.g.,│   │  domain]                 │
│  Password reset request)]│   │ Secret     [..........]  │
│ [Send securely]          │   │ [Send securely]          │
└──────────────────────────┘   └──────────────────────────┘
```

### Phase B: request links

A required memo gets an answer, but the submitter writes it. A request link
carries the answer in: the owner records who the link is for before sending it.
The label proves which link was used, not who used it. A forwarded link works
for whoever holds it, and the generic form on the same domain stays open unless
the owner closes it (see Open decisions).

Scope: custom domains only. The canonical domain has no owning domain record to
bind a request to.

```mermaid
sequenceDiagram
  actor O as Owner
  participant S as Server
  actor C as Customer
  participant I as Recipient inbox
  O->>S: Create request (label, public note, recipient?, expiry, uses)
  S-->>O: /incoming/r/<random id>
  O->>C: Sends link by their own channel
  C->>S: GET request (rate limited): public note, recipient display name
  C->>S: POST secret + memo + request_id
  S->>S: All validation, then atomic check-and-decrement, then spawn_pair
  S->>I: Email body: "Request: Acme Corp, onboarding" + memo
```

`IncomingRequest` (new model, per domain):

| Field | Notes |
|---|---|
| `id` | From the same generator as receipt and secret identifiers. The URL carries nothing readable |
| `domain_id` | Must match the custom domain the form is served on |
| `label` | Internal, plain text, ≤ 80 chars. Shown to the owner and in the email, never to the submitter |
| `public_note` | Optional, plain text, ≤ 160 chars, shown on the form |
| `recipient_email` | Optional fixed recipient. Stored as the email, not the hash, because the hash is `SHA256(email:site_secret)` and dangles if the secret rotates. If the email is no longer a recipient on the domain, the request fails closed |
| `expires_at` | See "Expiry and states" below |
| `uses_left` | Default 1 |
| `created_by` | Owner customer objid |

Server rules:

- **Fixed recipient is enforced on the server.** When the request has one,
  `CreateIncomingSecret` ignores the client-supplied `recipient`. A locked
  dropdown alone would let any client redirect the submission.
- **Use counting is atomic.** A Lua check-and-decrement (as in
  `incoming_rate_limiter.rb` and `Receipt`) runs after every other validation
  (recipient, memo, passphrase, rate limit) and immediately before
  `spawn_pair`. Failed validation consumes nothing. If `spawn_pair` raises
  after the decrement, the use is refunded.
- **Lookups are throttled and uniform.** The unauthenticated GET and any POST
  with an invalid `request_id` go through a per-IP limit; today only POST is
  limited. Unknown, wrong-domain, expired, revoked and used-up ids all return
  the same not-found response.
- **Owner text is escaped everywhere.** `label` and `public_note` are sanitized
  on write and rendered as text (Vue interpolation, `h()` in HTML email).

Receipt and owner view:

- `Receipt` stores `request_id` and `request_label` (new `spawn_pair`
  keywords). Neither is a `safe_dump` field. `safe_dump` has no viewer context
  and goes back to the anonymous submitter and the unauthenticated batch
  endpoint, so adding them would leak the internal label.
- The owner sees request activity through an owner-authenticated Domains API
  serializer that reads `IncomingRequest` (created, uses left, last used).
  Incoming receipts have no owner of their own (`'anon'`, no `org_id`), so
  there is no other owner-side receipt view to extend.

Expiry and states:

- The record keeps a tombstone (revoked, expired or used up) for 30 days past
  `expires_at`, then expires. The per-domain index is pruned on read and by the
  same expiry.
- The submitter sees one state: "This link is no longer valid". This matches
  the uniform not-found rule. The owner sees the precise state.
- Deleting the domain or its incoming config deletes its requests. Deleting the
  creating customer leaves requests in place for the domain's other owners.

Email:

- Add the label to the enqueue payload in `CreateIncomingSecret`, the view
  binding in `lib/onetime/mail/views/incoming_secret.rb` and
  `lib/onetime/mail/samples/incoming_secret.yml`. Templates show a "Request:"
  line in the body, never the subject.

Frontend:

- Route `/incoming/r/:id` with `sentryScrubParams: true`, like
  `/incoming/:receiptKey`. Server routing and log redaction already cover
  `/incoming/*`. Add any new static API action to `INCOMING_API_ACTIONS` in
  `request_logger.rb`.

## Options considered

| Approach | Answers "who" | Submitter can falsify | Leaks in URL | Effort | Verdict |
|---|---|---|---|---|---|
| Custom memo label, prompt, required (A) | From the submitter | Yes | No | Small | Do first |
| Opaque request links (B) | Which link was used | Only by using a forwarded link | No | Medium | Do second |
| Prefill memo from `?memo=` | From the URL | Yes, editable | Yes | Tiny | Skip |
| Owner-defined extra fields | From the submitter | Yes | No | Large | Skip |

`?memo=` puts the customer's name in server logs, browser history and referrer
headers, and the submitter can edit it. Extra fields turn the form into a form
builder and add more unencrypted data next to every secret.

## Code changes

Phase A:

| File | Change |
|---|---|
| `lib/onetime/models/custom_domain/incoming_config.rb` | Keys in `SETTING_DEFAULTS`; normalize and validate |
| `apps/api/domains/logic/incoming_config/put_incoming_config.rb` | Accept keys in `validate_settings` |
| `lib/onetime/incoming/recipient_resolver.rb` | Derive the keys in `config_data`; canonical reads `features.incoming.memo_*` |
| `etc/defaults/config.defaults.yaml`, `lib/onetime/config.rb`, `.env.reference` | Canonical defaults and env vars |
| `src/schemas/contracts/config/section/features.ts`, `src/schemas/shapes/config/section/features.ts` | Canonical config schema |
| `apps/api/incoming/logic/create_incoming_secret.rb` | Reject blank memo when required |
| `lib/onetime/mail/views/incoming_secret.rb`, `incoming_secret.*.erb` | Owner memo label in the email |
| `src/schemas/api/incoming/responses/config.ts` | Public config fields with defaults |
| `src/schemas/shapes/domains/incoming-config.ts` | `incomingSettings` block (PUT payload and admin response) |
| `src/shared/stores/incomingStore.ts` | Getters |
| `src/shared/composables/useIncomingSecret.ts` | `validateMemo` and `isFormValid` |
| `IncomingSecretFormBody.vue`, `IncomingMemoInput.vue`, `BrandedHomepage.vue` | Props, reorder, restored hint |
| `src/apps/workspace/components/domains/DomainIncomingConfigForm.vue` | Three controls and the plaintext warning |

Locale strings, English first, other locales through the usual translation pass:

| File | Keys |
|---|---|
| `locales/content/en/workspace-domains.json` | Owner settings (`web.domains.incoming.*`) |
| `locales/content/en/api-incoming-errors.json` | `api.incoming.errors.memo_required` |
| `locales/content/en/feature-incoming.json` | Submitter form strings |
| `locales/content/en/email.json` | Phase B "Request:" label |

Phase B:

| Area | Change |
|---|---|
| New `IncomingRequest` model | Fields and rules above |
| `lib/onetime/models/receipt.rb` | `request_id`, `request_label` fields and `spawn_pair` keywords; not in `safe_dump` |
| Incoming API | Rate-limited GET by id (public note, recipient display name); POST accepts `request_id` |
| Domains API | Create, list, revoke; owner serializer |
| Mail | Payload, view, sample, templates |
| Frontend | Route, banner, locked recipient, "no longer valid" state; workspace list with copy link |

The V2 receipt contract (`apps/api/v3/logic/receipt_shape.rb`) and
`src/schemas/contracts/receipt.ts` are unchanged because the new receipt fields
stay out of `safe_dump`.

## Tests

Phase A:

- `spec/api/v3/incoming_sharing_controls_spec.rb` asserts the exact settings
  keys; extend it to the new keys.
- `try/features/incoming/*`: settings normalization, required enforcement
  (blank, whitespace-only, tag-only), canonical YAML path.
- `src/tests/schemas/api/incomingSchema.spec.ts`,
  `src/tests/schemas/shapes/domains/incoming-config.spec.ts`,
  `src/tests/composables/useIncomingSecret.spec.ts` (submit disabled when
  required and blank).
- Contract fixture `src/tests/contracts/fixtures/api-v3-http/incoming-config.json`
  and `spec/integration/simple/api_v3_schema_capture_spec.rb`.
- `e2e/all/incoming-secrets.spec.ts`: custom label and prompt render, required
  memo blocks submit.

Phase B adds: concurrent POSTs on a single-use link create one secret; fixed
recipient overrides the client value; uniform not-found across unknown,
wrong-domain, expired and used-up ids; GET throttling; `request_label` absent
from every submitter-facing response.

## Open decisions

- **Entitlement.** Phase A under `incoming_secrets`; request links under the same
  entitlement or a higher tier?
- **Memo length.** Allow a per-domain `memo_max_length` (the backend already
  sanitizes to 500), or keep 50?
- **Memo position.** Always move a required memo above the secret, or make it
  its own setting?
- **Request-only mode.** Add a per-domain setting that accepts only
  request-link submissions and closes the generic form?
- **Public note default.** Optional, or default to the internal label? Defaulting
  saves a step but can show the customer a label written for internal use.
- **Use limit default.** One, or a few for customers who send several items?

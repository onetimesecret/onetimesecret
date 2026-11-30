# docs/specs/incoming-secrets/memo-design.md
---

# Incoming secrets: owner-shaped memo and request links

> **Status (2026-11-30):** Proposed. Nothing here is implemented. Prompted by a
> customer collecting secrets from their own customers who could not match
> anonymous submissions to the sender.

## Problem

Incoming secrets are anonymous by design. The only context a submitter can add
is the memo, and today the memo is:

- optional on the frontend (`validateMemo` in `src/shared/composables/useIncomingSecret.ts`)
  and the backend (`CreateIncomingSecret#raise_concerns`);
- capped at 50 characters (`IncomingConfig::DEFAULTS[:memo_max_length]`, not
  overridable per custom domain);
- labelled and prompted with fixed i18n strings (`incoming.memo_label`,
  `incoming.memo_placeholder`). `IncomingMemoInput` accepts a `placeholder`
  prop, but `IncomingSecretFormBody` never sets it. The `incoming.memo_hint`
  line is commented out.

Owners collecting secrets from outsiders (onboarding, support, HR, MSPs) get
blank or unhelpful memos and cannot tell who sent what.

The memo is plaintext: stored on `Receipt#memo` and shown in the notification
email body (deliberately not the subject). Anything below keeps that boundary.
The memo identifies a submission; it never carries the sensitive content.

## Proposal

Two phases. Phase A answers the customer's request as asked. Phase B answers the
underlying need ("who sent this") without trusting the submitter.

```mermaid
flowchart LR
  WS["Workspace domain settings<br/>recipients, passphrase_required, max_ttl<br/><b>+ memo_label, memo_prompt, memo_required</b><br/><b>+ request links (B)</b>"]
  IC["IncomingConfig settings_json<br/><b>+ memo_* keys</b>"]
  GC["GET incoming config<br/>RecipientResolver#config_data<br/><b>+ memo_label, memo_prompt, memo_required</b>"]
  F["Submission form<br/><b>owner copy, required check,<br/>memo first when required</b>"]
  C["CreateIncomingSecret<br/><b>reject blank when required</b><br/><b>stamp request (B)</b>"]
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
| `memo_prompt` | string, ≤ 80 chars, plain text | `nil` | Placeholder and hint line. Blank uses the translated default |
| `memo_required` | boolean | `false` | Enforced on the server, not only in the form |

Why this path:

- `settings_json` already holds per-domain incoming policy. `apply_settings`
  merges partial updates and `invalid_setting` validates each key.
- `RecipientResolver#config_data` already carries settings to the public form,
  so the new keys travel in the same response.
- "Required" must be enforced in `CreateIncomingSecret`, as the passphrase is.
  A UI-only check is bypassed by any API client.
- Canonical domain and self-hosted installs read the same keys from
  `features.incoming.memo_*` in YAML (`INCOMING_MEMO_REQUIRED`,
  `INCOMING_MEMO_LABEL`, `INCOMING_MEMO_PROMPT`), so one code path serves both.

Form behaviour:

- Owner label and prompt replace the defaults when set.
- When the memo is required it moves above the secret field, so the submitter
  answers "who are you" before pasting the secret.
- Owner copy has one language and displays as written in every locale. The
  defaults stay translated. The settings hint says so.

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

```mermaid
sequenceDiagram
  actor O as Owner
  participant S as Server
  actor C as Customer
  participant I as Recipient inbox
  O->>S: Create request (label, public note, recipient?, expiry, uses)
  S-->>O: /incoming/r/<random id>
  O->>C: Sends link by their own channel
  C->>S: GET request (public note, fixed recipient)
  C->>S: POST secret + memo + request_id
  S->>S: Check domain, expiry, uses left; stamp receipt; use one
  S->>I: Email body: "Request: Acme Corp, onboarding" + memo
```

`IncomingRequest` (new model, per domain):

| Field | Notes |
|---|---|
| `id` | Random, unguessable. The URL carries nothing readable |
| `domain_id` | Must match the domain the form is served on |
| `label` | Internal. Shown to the owner and in the email, never to the submitter |
| `public_note` | Optional text shown on the form ("API credentials for onboarding") |
| `recipient` | Optional fixed recipient hash; the dropdown locks |
| `expires_at` | Record TTL at expiry |
| `uses_left` | Default 1. Rejected once exhausted |
| `created_by` | Owner customer objid |

Receipt gains `request_id` and `request_label`. The label is safe-dumped only to
the owner side.

Single-use ids also limit spam on that link. The existing per-IP and
per-recipient-hash rate limits stay in front.

## Options considered

| Approach | Answers "who" | Spoofable | Leaks in URL | Effort | Verdict |
|---|---|---|---|---|---|
| Custom memo label, prompt, required (A) | Mostly, from submitter | Yes | No | Small | Do first |
| Opaque request links (B) | Yes, owner-set | No | No | Medium | Do second |
| Prefill memo from `?memo=` | Yes, editable | Yes | Yes | Tiny | Skip |
| Owner-defined extra fields | Yes | Yes | No | Large | Skip |

`?memo=` puts the customer's name in server logs, browser history and referrer
headers, and the submitter can edit it. Extra fields turn the form into a form
builder and add more unencrypted data next to every secret.

## Code changes

Phase A:

| File | Change |
|---|---|
| `lib/onetime/models/custom_domain/incoming_config.rb` | Add keys to `SETTING_DEFAULTS`; validate in `invalid_setting` |
| `apps/api/domains/logic/incoming_config/put_incoming_config.rb` | Accept keys in `validate_settings` (admin serializer already spreads `settings`) |
| `lib/onetime/incoming/recipient_resolver.rb` | Return keys from `config_data`; canonical reads `features.incoming.memo_*` |
| `etc/defaults/config.defaults.yaml` | `memo_required`, `memo_label`, `memo_prompt` under `features.incoming` |
| `apps/api/incoming/logic/create_incoming_secret.rb` | Reject blank memo when required, new error key |
| `src/schemas/api/incoming/responses/config.ts` | Schema fields with defaults |
| `src/shared/composables/useIncomingSecret.ts` | `validateMemo` enforces required |
| `IncomingSecretFormBody.vue`, `IncomingMemoInput.vue` | Pass label and prompt, restore hint, reorder when required |
| `src/apps/workspace/components/domains/DomainIncomingConfigForm.vue` | Three controls and the plaintext warning |
| `locales/content/en/feature-incoming.json` | Error and settings strings |

Phase B:

| Area | Change |
|---|---|
| New `IncomingRequest` model | Fields above, indexed per domain |
| `lib/onetime/models/receipt.rb` | `request_id`, `request_label` |
| Incoming API | GET request by id (public note, recipient only); POST accepts `request_id` |
| Domains API | Create, list, revoke requests |
| `lib/onetime/mail/templates/incoming_secret.*.erb` | "Request:" line in body, never subject |
| Frontend | Route `/incoming/r/:id`, banner, locked recipient, expired and used-up states; workspace list with copy link |

## Open decisions

- **Entitlement.** Phase A under `incoming_secrets`; request links under the same
  entitlement or a higher tier?
- **Memo length.** Allow a per-domain `memo_max_length` (backend already
  sanitizes to 500), or keep 50?
- **Memo position.** Always move a required memo above the secret, or make it
  its own setting?
- **Public note default.** Optional, or default to the internal label? Defaulting
  saves a step but can show the customer a label written for internal use.
- **Use limit default.** One, or a few for customers who send several items?

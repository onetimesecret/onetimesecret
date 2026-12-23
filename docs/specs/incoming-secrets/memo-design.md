# Incoming Secrets on custom domains

**Phase A** lets a domain owner ask for a short reference such as a support
ticket number. **Phase B** proposes a link tied to one recipient and case.
Both phases apply only to custom domains. The main site keeps its existing
configuration and behaviour, except that its form asks for plain text in
the same way (see [Sender experience](#sender-experience)). There are no new
installation settings.

## Problem

A support team receiving an anonymous secret may have several open tickets.
A blank memo gives the recipient no way to match the submission to the right
conversation. An owner can ask for a reference without asking for a name or
email address. A sender can mistype a ticket number. A reference does not
verify who sent it.

See the [review of existing behaviour](incoming-secrets-review.md). The
interactive Phase A mockups used during design are kept out of the tree.
They are a design aid, not a description of the shipped form, and are in
the repository history at
[`702fba55ad`](https://gitlab.com/onetimesecret/onetimesecret/-/blob/702fba55adaff1273a12d6eed11bc0c2c143e811/docs/specs/incoming-secrets/phase-a-mockups.html).

## Phase A — configurable memo field

### Domain settings

Use the existing **Configure Incoming Secrets** screen and permissions.
Store three values alongside the other domain settings in
`IncomingConfig`. Existing records with missing keys use the defaults.

| Setting | Default | Behaviour |
|---|---|---|
| `memo_label` | `null` | Plain text, up to 40 characters. Blank restores the translated label. |
| `memo_prompt` | `null` | Plain text, up to 80 characters. Use as the placeholder only. Blank restores the translated placeholder. |
| `memo_required` | `false` | A boolean. Turning it on requires a reference and moves the field before the secret. |

Show counts, explain where the field appears and tell owners that custom
text appears as written in every language. Keep the warning independent
of the editable copy.

> The memo is stored in plain text on the receipt and included in the
> notification email. Ask for a reference such as a ticket number.
> Keep passwords and keys in the Secret field.

Use the same normalization for creation and updates. Check types before
converting values. Sanitize plain text, trim Unicode whitespace, map blank
copy to `null`, then validate length in Unicode code points. Reject
overlong values without clipping. Omitted keys on update keep their values.

Memo edits require an explicit save. Discard restores the saved settings.
Changing recipients or pausing intake must neither publish nor erase draft
edits. Keep the draft after a failed save. On success, use the normalized
response. Account for memo-only changes when deciding if a configuration
exists, can be deleted or needs saving.

### Sender experience

Expose the three effective values in the custom domain's public config.
Handle older responses with no memo settings. Render owner text literally.
Use the same form on the branded homepage and at `/incoming`.

| Mode | Order | Submission |
|---|---|---|
| Optional (default) | Recipient, secret, optional memo | Accept an empty memo. |
| Required | Recipient, memo with a visible asterisk, secret | Require a nonblank reference even when no passphrase is needed. |

Keep the limit at 50 Unicode code points for both modes. Show a counter.
Make the visible label the accessible name. Associate the input with this
translated notice and any validation error. Keep the notice visible while
typing, including when the owner supplies a placeholder.

> This text appears in the notification email and on the receipt.
> Put passwords and keys in the Secret field.

Use native required semantics and disable submission while invalid. Recheck
the current domain settings on POST before creating a secret. Treat missing,
null, empty, Unicode whitespace and markup that sanitizes to empty as blank.
Reject other non-string values and references over the limit with a field
error instead of silently shortening them. A stale form cannot override the
current requirement. Keep entered data available for correction.

In the form, on the main site too, ask for plain text when a reference
contains tags or character references. The server strips or decodes them,
so text shaped like a tag, such as `<CASE-246>`, would arrive shorter than
typed or empty, and the browser's count of text with block tags can differ
from the server's. The API keeps stripping markup as described above.

### Notification and receipt

Confirm submission without promising email delivery. Include the normalized
memo and a snapshot of the configured label in the notification job so
subsequent settings changes cannot relabel a submission. Render the label
and memo as text in both email bodies, escaping both in HTML. Use the
translated default when no label was set, including for older queued jobs.
Keep the subject unchanged. The sender receipt keeps its generic memo
label. Omit empty memos from both surfaces. Leave the receipt schema alone.

### Phase B: recipient-specific request links

**Revised proposal · 2026-12-20.** An owner can send a customer a link for
ticket `CASE-246` addressed to Support. The recipient can match the submission
to the ticket even if the sender leaves an optional memo blank. Someone else
can use a forwarded link. The request identifies the case and destination.
Sender verification is a separate choice. Owners must always have the option
to allow anonymous submissions, including in request-only mode.

**Recommended first release.** Custom domains only. Each link has one fixed
recipient, one use, an explicit expiration and an optional public note that
starts blank. Enabling links keeps the general form available by default.
The owner copies the link and shares it through their own channel.

```mermaid
sequenceDiagram
  actor O as Owner
  participant S as Server
  actor C as Customer
  participant I as Recipient mailbox
  O->>S: Create request with label, recipient, expiry and optional public note
  S-->>O: /incoming/r/<random id>
  O->>C: Share link
  C->>S: Open request
  S-->>C: Recipient display name, public note and effective form rules
  C->>S: Submit secret with request_id and attempt_id
  S->>S: Validate and reserve the single use for this attempt
  alt Creation confirmed
    S->>S: Consume use and record notification work
    S-->>C: Secret submitted and receipt
    S->>I: Notify with internal request label and sender memo if present
  else Creation ruled out
    S->>S: Release this reservation once
    S-->>C: Submission failed
  else Outcome uncertain
    S-->>C: Submission pending
    S->>S: Reconcile this attempt before deciding its outcome
  end
```

#### Request details and visibility

| Proposed `IncomingRequest` field | Use |
|---|---|
| `id` | Opaque identifier from the receipt and secret identifier generator. Only this value appears in the link path. |
| `org_id`, `domain_id` | Issuing organization and custom domain. Both must still match. |
| `label` | Required internal reference, plain text, up to 80 characters. Visible to owners and in the recipient email body only. |
| `public_note` | Optional instructions, plain text, up to 160 characters. Never derive these from the internal label. |
| `recipient_email` | One normalized address chosen from the domain's current recipients. Resolve its current digest at submission. |
| `created_by`, `created_at`, `expires_at` | Creator, creation time and required future expiration. Request expiry is independent of the secret's lifetime. |
| `uses_left`, `last_used_at`, `revoked_at` | Start with one use. Record last use on confirmed creation and revocation separately. |

Sanitize owner text on write and render as text in Vue and with `h()` in HTML
mail. Keep the label, public note and sender memo separate. Show the effective
memo requirement in the owner's preview. Apply the domain's memo rules on the
linked form and show the email and receipt notice whenever the memo is visible.
Never prefill the memo from the label.

#### Availability and lifecycle

Use one domain intake decision across the branded homepage, direct form,
request lookup, recipient validation and submission. Recheck on POST even
if the form loaded while the domain was enabled. Require the owning
organization's entitlement, a ready domain configuration and `site.secret`.
Missing prerequisites take precedence over the selected mode.

| Effective mode | General form at `/incoming` and on the homepage | Request link | New submissions via API |
|---|---|---|---|
| Disabled or unavailable | Hidden | Unavailable | Reject all |
| Enabled | Available where configured | Accept valid links | Accept general or valid linked submissions |
| Request-only | Hidden | Accept valid links | Require a valid link |

Treat workspace visibility as a separate control. Keep homepage network
rules as an additional display check. The [operations guide](../../operations/custom-domain-policies.md#L59-62)
describes their current scope. “They do not restrict `/incoming` or
`POST /api/incoming/secret`, which use incoming-secret configuration and
authorization.”

- Use the [domain management checks](../../../apps/api/domains/logic/incoming_config/base.rb#L78-93)
  for create, list and revoke. Allow owners to revoke while paused. Prevent
  new requests while paused. Expiry continues during a pause. On resume,
  only otherwise valid links become available again.
- Revoke affected links on recipient removal or organization transfer.
  Re-adding an address or transferring the domain back cannot revive them.
  The issuing organization retains control when the creator leaves.
- Deleting the domain or Incoming configuration invalidates its links and
  removes their records and index entries. Resolve any pending writes before
  discarding the evidence needed to reconcile them. Cleanup cannot reopen a link.
- Show owners creation, expiry, remaining uses, last use, pending submissions,
  revocation and notification status. Keep history separate from public
  receipts. The retention period remains open.

#### Submission and confirmation

1. Rate-limit public lookups by IP. Return the fixed recipient's display
   name, public note and effective memo, passphrase, size and lifetime rules.
   Render the destination as read-only text. Reset clears sender input and
   keeps the request and destination.
2. Include `request_id` and a fresh opaque `attempt_id` inside the existing
   `secret` object. Reuse the attempt ID for retries of the same submission.
   Omit `recipient` for linked submissions. The general form still requires it.
3. Apply the POST IP limit once, including invalid requests. Check for a
   matching retry before treating a spent link as unavailable. For unknown,
   wrong-domain, expired, revoked or spent requests, give lookups and new
   attempts the same not-found result, *This link is no longer valid*.
   Never fall back to the general form.
4. For a new attempt, resolve the destination from the request and current
   domain recipients. Ignore any client recipient on a linked submission.
   Apply the recipient limit once to the resolved digest and use that
   destination for the receipt, response and mail. Validate the secret,
   memo and passphrase before reserving a use.
5. On confirmed creation show *Secret submitted* and the receipt. Omit
   **Send another** for a single-use link. Track notification separately.
   Include the internal label in the email body only, outside the sender memo.

#### Single-use accounting

The [current pair writer](../../../lib/onetime/models/receipt.rb#L687-703)
distinguishes `:incomplete` and `:unconfirmed`. Its comment explains the
latter. “Any other exception arrives without a verdict, e.g. a connection
lost after EXEC was sent, so it stays unconfirmed.” An exception alone
cannot justify restoring a use.

- Atomically reserve the available use for one attempt. Recheck eligibility
  at reservation. Persist the attempt, its request and the association needed
  to determine the write outcome across restarts. Prefer a single conditional
  write of the use and pair where supported.
- While pending, block other attempts. Within the retry window, match the
  original request, domain, organization and attempt. Return its pending or
  completed result without another reservation or recipient charge. The
  public link alone cannot retrieve a prior receipt. Reject conflicting reuse
  of an attempt ID.
- Confirmed creation consumes the use once. Record the notification work
  durably so recovery can resume it. Retry a failed notification for the
  same submission and recipient only while the destination remains eligible
  and the secret is available. Queue acceptance alone cannot confirm delivery.
- Release a reservation once only when creation is ruled out. For an
  incomplete write, lost acknowledgement or interrupted process, reconcile
  the specific attempt first. A timeout or missing expired records alone
  cannot establish that no pair was created. If the outcome remains unknown,
  keep it pending and surface it for review.

## Options considered

| Approach | Source of context | Limitation | Reference in URL | Effort | Verdict |
|---|---|---|---|---|---|
| Custom memo label, prompt, required (A) | Sender | Self-reported | No | Small | Do first |
| Opaque request links (B) | Owner's request | Forwardable | Opaque ID only | Medium | Do second |
| Prefill memo from `?memo=` | URL | Editable | Yes | Tiny | Skip |
| Owner-defined extra fields | Sender | Self-reported | No | Large | Skip |

`?memo=` puts the customer's name in server logs, browser history and referrer
headers, and the submitter can edit it. Extra fields turn the form into a form
builder and add more unencrypted data next to every secret.

## Code changes

### Phase A implementation

| Area | Change |
|---|---|
| Domain settings | Extend `IncomingConfig::SETTING_DEFAULTS` and share normalization with `PutIncomingConfig` before validation. Preserve the existing GET and PUT authorization. |
| Submission | Project custom-domain fields in `RecipientResolver#config_data`. Validate in `CreateIncomingSecret` independently of passphrase checks. Pass the label to the mail view and both templates. |
| Workspace | Update the domain schemas, `useIncomingConfig`, `DomainIncoming` and `DomainIncomingConfigForm`. Separate immediate actions from explicit saves. |
| Public form | Update the incoming response schema, store, `useIncomingSecret`, `IncomingSecretFormBody` and `IncomingMemoInput`. Share placement, disclosure and validation across both entry points. |
| Translations | Add English owner guidance, sender notice, form errors and API errors. Keep the default field copy and email label translatable. |

Phase B:

| Area | Change |
|---|---|
| `IncomingRequest` and submission attempts | Track ownership, expiry, reservations, outcomes and cleanup. Reconcile interrupted writes against `Receipt.spawn_pair`. |
| `IncomingConfig`, `RecipientResolver`, `HomepageConfig` | Share intake eligibility and mode checks. Preserve homepage display checks. |
| Incoming API and schemas | Add rate-limited request lookup. Distinguish general and linked POST bodies. Split IP and resolved-recipient checks. |
| Domains API and workspace | Create, list, copy and revoke links. Show owner-only activity and preview public instructions. |
| Mail | Pass the label through the job, view, sample and both templates. Track and retry notification independently. |
| Sender UI | Add `/incoming/r/:id` with `sentryScrubParams: true`, read-only destination, pending and unavailable states, and single-use confirmation. |
| Request logging | Update `INCOMING_API_ACTIONS` for new static actions. Check redaction of request and attempt IDs. |

Keep request and attempt metadata out of receipt `safe_dump`. No change to
the public receipt contract is proposed.

## Tests

### Phase A acceptance criteria

- Read existing settings, create and update the three fields, clear copy,
  reject wrong types, check normalized limits at 40/41 and 80/81, and prove
  a rejected update leaves the saved settings intact. Verify domain isolation
  and an unchanged main-site response.
- Exercise workspace save, failed save, discard, reload and deletion.
  Change recipients and toggle intake with an unfinished memo edit.
- Exercise the actual input on both entry points. Check accessible labels,
  disclosure, placement, placeholder, counter, reset and submit state.
  Test a changed requirement after loading and a required passphrase.
- Exercise the API independently. Check missing, null, whitespace, tag-only,
  non-string and overlong input, 50/51 code points including emoji, and
  optional blank submission. Invalid submissions create no pair or mail.
- Check the domain and public schemas against representative responses.
  Verify escaped HTML, text email, label changes after submission, older
  jobs and a generic receipt. Confirm omission when the memo is blank.

### Phase B acceptance criteria

#### Single-use scenarios

Start each case with a valid, unused link. Verify the stored secret and
receipt, available uses, attempt outcome and notification work independently.
Exercise recovery across a process restart as well as an immediate retry.

| Scenario | Expected result |
|---|---|
| Open or refresh the link, fail validation or hit a rate limit | No reservation, pair or notification. One use remains. A corrected submission can proceed once eligible. |
| Two different attempts submit concurrently | At most one reserves the use. With a successful write, exactly one pair exists, one use is consumed and only the winning attempt can retrieve its receipt. |
| The same attempt arrives twice while creation is in progress | The duplicate reports pending without another reservation, recipient charge or write. Conflicting input for the attempt is rejected. |
| Creation definitively fails before writing | Release the reservation exactly once. No pair or notification exists. Repeated recovery leaves one use available. |
| Process stops after reservation or the write result is unknown | Other attempts cannot proceed. A matching retry reports pending. Recovery releases the use only after proving no creation occurred. |
| Write is incomplete or evidence remains inconclusive | Keep the attempt pending for reconciliation. No success, notification or automatic release on timeout. |
| The pair was written but the acknowledgement was lost | Recovery confirms the original pair, consumes one use and schedules its notification once. A retry returns the original receipt. |
| Notification fails after confirmed creation | The receipt remains valid and the link spent. Retry only the notification for the same pair and destination. Stop if the recipient is removed or the secret expires. |
| Client loses the successful response and retries | The same attempt returns the same receipt without another pair, use or notification job. A fresh attempt gets the unavailable result. |
| Request expires or is revoked while pending | Reconcile the existing attempt. Neither completion nor release permits a new submission on the expired or revoked link. |

#### Form, API and lifecycle

- Exercise all three modes on the homepage, direct form, linked form,
  recipient validation and POST. Disable intake after loading a form and
  confirm the next submission is refused. Verify anonymous linked submissions
  in request-only mode and the separate homepage network check.
- Submit with no recipient and with a conflicting recipient on a linked form.
  Both use the fixed destination for counting, receipt and mail. The general
  form requires a selection. Check reset and single-use confirmation.
- Check lookup throttling, uniform unavailable responses and no general-form
  fallback. Test pause and resume, removal and re-addition, domain transfer,
  creator departure, configuration deletion and domain deletion.
- Verify a blank public note stays blank. Confirm the internal label appears
  in owner activity and both email bodies, and is absent from the subject,
  sender form, creation response, receipt and batch response.

## Open product decisions

### Phase B

| Decision | Recommendation pending approval |
|---|---|
| Entitlement | Use the existing `incoming_secrets` entitlement for both phases. Decide whether links need a higher tier. |
| Expiry | Require an explicit expiration. Choose a suggested duration and minimum and maximum lifetimes. |
| Request-only mode | Keep the general form open by default. Decide whether to offer request-only mode at launch. |
| Required memo | Apply the domain rule to linked submissions. Decide whether owners may waive a duplicate reference on a link. |
| Owner history | Decide which fields to retain, for how long and from which event. The earlier suggestion of 30 days after expiry needs justification. |
| Recovery | Decide who can resolve pending attempts, retry failed notifications and see failure details, and how long matching retries remain available. |
| Lifecycle | Confirm temporary pause, permanent invalidation on recipient removal or transfer, deletion with the configuration, and continuity when the creator leaves. |

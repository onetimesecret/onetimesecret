# Incoming Secrets review

**OneTime Secret · 20 December 2026 · [develop at `0cc1c7e318`](https://gitlab.com/onetimesecret/onetimesecret/-/commit/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74)**

Incoming Secrets suits a support team that needs a customer to send a secret to a known mailbox. The recipient needs a way to match that submission to the right conversation. A short, non-sensitive ticket reference works today if the sender remembers to enter it. The form cannot require the reference, verify the sender or tie a submission to a particular request.

This review describes the checked-out implementation and its defaults. Production settings, plan availability and live email delivery were outside the review.

## Status

This document is a record of the commit linked above. Its links and line numbers point at that commit. Compared with `develop` on 22 December 2026, the statements below describe behaviour that has changed. The rest was not rechecked. See [memo-design.md](memo-design.md) for the memo as built.

| Where | This review says | Current behaviour |
|---|---|---|
| Introduction and step 1 | The form cannot require the memo. | A custom domain can require the memo and set its label and placeholder (`memo_required`, `memo_label`, `memo_prompt`). The main site memo is optional. |
| Settings table, Memo, custom domain | “Optional, with a fixed prompt. Excess text is truncated by the server.” | On a custom domain a memo over 50 characters is refused with a field error. The main site truncates to its limit. |
| Saving and pausing | “An intervening auto-save can include pending edits.” | A recipient or enable auto-save sends that change only. Passphrase, lifetime and memo edits stay in the form until **Save Changes**. |
| Finding 1 | The English confirmation says the message was delivered. | The confirmation reads *Secret submitted* on custom domains and on the main site. The rest of the finding stands: the sender is not shown a notification failure and there is no retry. |
| Finding 3 | The memo input gives no notice, and custom labels and required memos are proposals. | Custom domains show the notice beside the memo field and support custom labels and required memos. The main site form shows no notice. Request links are a proposal. |

## What each person sees

1. **Sender** — Open `/incoming` without signing in, select one named recipient, enter text and optionally add a memo. A required passphrase appears when applicable. The form shows the effective expiry. There is no arbitrary email address, multi-select, attachment field or sender-chosen expiry. [Form](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/secret/components/incoming/IncomingSecretFormBody.vue#L109-192) · [Submitted fields](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/shared/composables/useIncomingSecret.ts#L157-188)
2. **Recipient** — The app requests an email with a one-time link on the submission domain. The body includes the memo and a passphrase notice when applicable. The sender needs a separate way to communicate a sender-chosen passphrase. The mail template includes neither the secret content nor the passphrase. [Email template](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/mail/templates/incoming_secret.txt.erb#L1-19) · [Notification](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/incoming/logic/create_incoming_secret.rb#L278-306)
3. **Sender after submission** — The confirmation offers a copyable reference, an option to send another secret and a receipt with status, recipient and memo. The receipt can offer Burn while the secret is available, depending on guest and UI settings. A receipt gives the sender a way to follow up. The recipient gets no verified sender identity from this form. [Confirmation](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/secret/conceal/IncomingSuccess.vue#L14-41) · [Receipt](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/secret/reveal/ShowReceipt.vue#L159-200) · [Guest controls](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/etc/defaults/config.defaults.yaml#L239-252)

## Settings and limits

| Control | Main site | Custom domain |
|---|---|---|
| Enable | `INCOMING_ENABLED` defaults to false. Configure `site.secret` and load recipients at startup. | In the workspace, open the domain’s **Configure Incoming Secrets** page. Add at least one recipient and turn on **Enabled**. The organization needs `incoming_secrets` and the installation needs `site.secret`. |
| Who configures it | Instance operator | Normally the owner. The permission check uses `manage_org`, access to the domain and the organization feature. `ORGS_INCOMING_SECRETS_ENABLED` defaults to false and controls workspace visibility. |
| Destinations | `INCOMING_RECIPIENT_1` through `_4` accept `email[,display name]`. YAML supports a longer list. Enabling with an empty list can render a form with no destination. | Up to 20 unique addresses per domain. Add or remove recipients in the workspace. There is no fallback to the main list. |
| Display names | A missing name defaults to the part before `@`. | Same fallback. Use distinct, public-facing labels such as *Support* and *Payroll*. The public list contains display names and identifiers. |
| Memo | `INCOMING_MEMO_MAX_LENGTH` defaults to 50. The server first limits input to 500 characters. | Fixed at 50 characters. Optional, with a fixed prompt. Excess text is truncated by the server. |
| Lifetime | `INCOMING_DEFAULT_TTL` starts at 604,800 seconds (7 days), subject to the site's guest and plan limits. | Starts at 7 days. `max_ttl` can shorten it. Enter at least 60 seconds or leave blank. A larger value cannot extend the starting lifetime. Organization, plan and instance limits also apply. |
| Passphrase | The instance can require one. A configured `INCOMING_DEFAULT_PASSPHRASE` takes precedence across both domain types. | The domain can require one for Incoming. Requirements from the instance, organization or domain brand also apply. The form prompts only if required and no operator default supplies it. |

[Operator defaults](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/etc/defaults/config.defaults.yaml#L1189-1240) · [Startup list](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/incoming/initializers/setup_incoming_recipients.rb#L27-85) · [Domain permissions](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/domains/logic/incoming_config/base.rb#L63-93) · [Domain model](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/models/custom_domain/incoming_config.rb#L33-53) · [Effective settings](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/incoming/recipient_resolver.rb#L160-198) · [Sharing policy](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/secret_sharing_policy.rb#L19-40)

**Saving and pausing.** Recipient changes and the enable switch auto-save. Use **Save Changes** for passphrase and lifetime edits. An intervening auto-save can include pending edits. Switching off Incoming stops new submissions and keeps the list. The public configuration still includes saved labels and identifiers while disabled. **Delete Incoming Secrets configuration** removes the settings and recipients. [Workspace actions](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/workspace/domains/DomainIncoming.vue#L94-109) · [Save behavior](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/shared/composables/useIncomingConfig.ts#L209-239) · [Disabled configuration](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/try/features/incoming/incoming_enabled_toggle_try.rb#L229-246) · [Delete](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/domains/logic/incoming_config/delete_incoming_config.rb#L66-81)

**Homepage.** With homepage management available (`homepage_secrets`), a ready domain can select **Incoming secrets form** for its branded homepage. If the form becomes unavailable, visitors see the private landing page. Restoring readiness restores the saved selection. The [homepage operations guide](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/docs/operations/custom-domain-policies.md#L59-62) describes the scope of network rules explicitly. “They do not restrict `/incoming` or `POST /api/incoming/secret`, which use incoming-secret configuration and authorization.” [Homepage implementation](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/models/custom_domain/homepage_config.rb#L371-420)

**Shared limits.** `SECRET_MAX_LENGTH` defaults to 10,000 bytes on the server. The form counts text length. At the default, 10,000 ASCII letters passed and 5,001 copies of é failed. Submission throttling defaults to 10 attempts per client IP and 30 per recipient identifier in a one-hour window, with a one-hour lockout. The operator controls these with `INCOMING_RATE_LIMIT_ENABLED`, `_MAX_PER_IP`, `_MAX_PER_RECIPIENT`, `_WINDOW` and `_LOCKOUT` under the same prefix. [Size check](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/logic/base.rb#L218-231) · [Text counter](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/secret/components/form/SecretContentInputArea.vue#L43-62) · [Rate limiter](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/security/incoming_rate_limiter.rb#L77-123)

## Findings and recommendations

1. **Correct the delivery confirmation first.** The [English confirmation](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/locales/content/en/feature-incoming.json#L94-100) says “Your secure message has been delivered.” The [submission handler](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/incoming/logic/create_incoming_secret.rb#L113-141) creates the receipt before trying to queue email and [logs enqueue errors](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/incoming/logic/create_incoming_secret.rb#L289-306). A simulated queue failure still returned success and a receipt. Use *Secret submitted* for creation. Show a distinct notification failure when known, with a way to retry the notification without creating a second secret.
2. **Clarify how to pause custom intake.** The [configuration comments](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/etc/defaults/config.defaults.yaml#L1193-1201) suggest setting `ORGS_INCOMING_SECRETS_ENABLED=false` for emergency shutdown. I observed a ready custom form configuration with that flag and `INCOMING_ENABLED` both false. The [workspace](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/workspace/domains/DomainIncoming.vue#L142-175) reads the organization flag. The [public resolver](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/incoming/recipient_resolver.rb#L45-63) reads the domain's own readiness. Document the domain switch as the pause control and distinguish it from hiding the editor.
3. **Explain the memo beside the field.** Show this notice whenever the field is visible, including on the branded homepage. Suggested copy — *This text appears in the notification email and on the receipt. Use a reference such as a ticket number. Put passwords and keys in the secret field.* The [current input](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/apps/secret/components/incoming/IncomingMemoInput.vue#L54-110) gives no such warning. Custom labels, required memos and recipient-specific request links are [proposals](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/docs/specs/incoming-secrets/memo-design.md#L4-9).
4. **Show the effective limits before submission.** Use a byte-aware counter and flag an empty main-site list during setup. For a domain with a one-hour maximum and a shorter organization limit, show the shorter value in the editor as well as the public form.

## Integration boundaries

- The [public API](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/incoming/routes.txt#L22-24) provides `GET /api/incoming/config`, `POST /api/incoming/validate` and `POST /api/incoming/secret`. Validation checks membership in the configured list. It cannot verify mailbox delivery. The separate [domain settings API](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/domains/routes.txt#L55-58) supports GET, PUT and DELETE at `/api/domains/:extid/incoming-config`.
- **Email is the built-in delivery channel.** The [schema](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/src/schemas/shapes/domains/incoming-config.ts#L40-45) says “Reserved setting. Incoming delivery continues by email.” This describes `email_disabled`. The [integration tests](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/spec/api/v3/incoming_sharing_controls_spec.rb#L21-94) also exercise delivery with regular organization recipient email disabled. There is no active owner-configured webhook or shared Incoming inbox in the reviewed flow.
- **Receipt and creation responses differ.** The [implemented receipt specification](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/docs/specs/receipt-page-structure/receipt-source-field.md#L16-19) says “The link (and its `secret_identifier` bearer key) must not ship in the receipt payload for these secrets.” The [receipt projection](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/lib/onetime/models/receipt/features/safe_dump_fields.rb#L74-79) suppresses that field. The [creation response](https://gitlab.com/onetimesecret/onetimesecret/-/blob/0cc1c7e3186000857dae8e2cfdfdb05a9356cc74/apps/api/incoming/logic/create_incoming_secret.rb#L129-141) separately includes a secret record with identifiers. A broader recipient-only access guarantee is unsupported by this review.

## Product direction after review

- **Sender identity.** Keep an anonymous submission option available to organization owners. Consider verified sender identity as a separate owner choice. A memo is self-reported. A request link identifies which request was used, even when someone forwards it.
- **Matching submissions.** Review the [memo and request link proposal](memo-design.md) together with the sender notice above. A required reference could help on a general form. A recipient-specific link could supply the reference when the owner already knows the request.
- **Consistent controls.** Make it clear which settings affect workspace visibility, homepage access and submission. Apply the same intake decision on the direct form, embedded form, request links and submission API.
- **Ideas to explore later.** Shared Incoming inbox, webhook delivery and submissions to multiple recipients. Attachments are out of scope for now.

## Verification

789 existing checks passed with billing disabled in the local test lanes, including tests that simulate billing decisions. The counts exclude repeat runs. Five additional one-off local checks passed with synthetic records and a stubbed mail publisher. These exercised the queue exception, both site switches off, disabled labels, memo truncation and byte counting. No live mailbox or deployed browser flow was tested.

| Suite | Passed |
|---|---:|
| Vue components, composables, stores and schemas | 350 |
| Ruby API examples | 22 |
| Ruby unit examples | 86 |
| Ruby tryouts | 331 |
| Additional local checks | 5 |

<details>
<summary>Reproduce the 789 existing checks from the reviewed checkout</summary>

```sh
OTS_SETUP_SKIP_BROWSERS=1 bin/setup --test

pnpm exec vitest run \
  src/tests/stores/incomingStore.spec.ts \
  src/tests/composables/useIncomingSecret.spec.ts \
  src/tests/apps/workspace/domains/DomainIncoming.spec.ts \
  src/tests/schemas/api/incomingSchema.spec.ts \
  src/tests/apps/workspace/components/domains/DomainIncomingConfigForm.spec.ts \
  src/tests/composables/useIncomingConfig.spec.ts \
  src/tests/schemas/shapes/domains/incoming-config.spec.ts \
  src/tests/apps/secret/views/BrandedHomepage.spec.ts \
  src/tests/apps/secret/conceal/IncomingForm.spec.ts \
  src/tests/apps/workspace/components/domains/DomainHomepageSelector.spec.ts \
  src/tests/apps/secret/components/IncomingSecretFormBody.spec.ts \
  src/tests/apps/workspace/components/domains/DomainHomepageNetworkAccess.spec.ts

tests/lanes/run api \
  --only spec/api/v3/incoming_sharing_controls_spec.rb \
  --only spec/api/v3/api_v3_incoming_provenance_spec.rb \
  --only spec/api/account/get_permissions_spec.rb:230

tests/lanes/run unit \
  --only spec/unit/onetime/incoming/recipient_resolver_spec.rb \
  --only spec/unit/onetime/mail/views/incoming_secret_spec.rb \
  --only apps/api/domains/spec/logic/incoming_config/i18n_error_keys_spec.rb \
  --only apps/web/core/spec/views/serializers/domain_serializer_spec.rb:547 \
  --only apps/web/core/spec/views/serializers/config_serializer_spec.rb:1961 \
  --only spec/unit/onetime/models/custom_domain/homepage_config_effective_spec.rb

tests/lanes/run unit \
  --only try/unit/mail/templates/incoming_secret_try.rb \
  --only try/unit/security/incoming_rate_limiter_try.rb \
  --only try/features/incoming/91_incoming_routes_try.rb \
  --only try/features/incoming/incoming_api_try.rb \
  --only try/features/incoming/incoming_config_model_try.rb \
  --only try/features/incoming/incoming_config_schema_separation_try.rb \
  --only try/features/incoming/incoming_config_timestamp_try.rb \
  --only try/features/incoming/incoming_config_try.rb \
  --only try/features/incoming/incoming_enabled_toggle_try.rb \
  --only try/features/incoming/incoming_timestamp_update_try.rb \
  --only try/features/incoming/put_homepage_config_secrets_mode_try.rb \
  --only try/features/incoming/put_incoming_config_recipients_try.rb \
  --only try/features/incoming/recipient_resolver_config_try.rb \
  --only try/features/incoming/recipient_resolver_site_secret_try.rb \
  --only try/features/incoming/recipient_resolver_try.rb
```

</details>

// src/shared/composables/useEmailConfig.ts

/**
 * Composable for managing per-domain email configuration.
 *
 * Follows the useBranding lifecycle pattern:
 * - initialize: fetch current config (404 = unconfigured, not error)
 * - saveConfig: auto-selects PUT (new) vs PATCH (update)
 * - deleteConfig: removes config, domain reverts to global sender
 * - validateDomain: triggers DNS record verification
 * - discardChanges: resets form state to last-saved snapshot
 * - hasUnsavedChanges: computed diff between form and saved state
 *
 * @param domainExtId - Domain external ID for API calls
 */

import type { TestEmailConfigResponse } from '@/schemas/api/domains/responses/test-email-config';
import type { ApplicationError } from '@/schemas/errors';
import type { CustomDomainEmailConfig } from '@/schemas/shapes/domains/email-config';
import { useNotificationsStore } from '@/shared/stores';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useDomainsStore } from '@/shared/stores/domainsStore';
import { until } from '@vueuse/core';
import { storeToRefs } from 'pinia';
import { computed, onUnmounted, ref } from 'vue';
import { useI18n } from 'vue-i18n';

import { useAsyncHandler, type AsyncHandlerOptions } from './useAsyncHandler';
import { useDomainNotFoundRedirect } from './useDomainNotFoundRedirect';

export interface EmailConfigFormState {
  from_name: string;
  from_address: string;
  reply_to: string;
  enabled: boolean;
}

/**
 * Sender defaults applied to the form when a domain has no saved email config
 * yet. Lets an operator enable the custom sender without hand-typing an
 * address — the caller supplies `no-reply@<domain>` and a display name so the
 * form starts valid and only needs the "enabled" toggle flipped + Save.
 */
export interface EmailConfigDefaults {
  /** Default sender display name (e.g. the organization/workspace name). */
  fromName?: string;
  /** Default sender address (e.g. `no-reply@<domain>`). */
  fromAddress?: string;
}

/**
 * Canonical local part for the default sender address. A reserved, well-known
 * mailbox name (RFC 2142); kept here as the single source of truth so the
 * pre-filled default (`buildDomainEmailDefaults`) and the form's placeholder
 * i18n text stay in lockstep. See the consistency test in useEmailConfig.spec.
 */
export const NO_REPLY_LOCAL_PART = 'no-reply';

/** Sender display name is capped at 100 chars server-side; match that here. */
const FROM_NAME_MAX_LENGTH = 100;

/**
 * Build the sender defaults for a domain that has no saved email config yet.
 * Pre-fills `no-reply@<domain>` and a display name so the operator can enable
 * the custom sender by flipping the toggle and saving — without first having to
 * choose an address. Both fields remain editable.
 *
 * Kept as a pure function (rather than inline in the page component) so the
 * default-derivation rules are unit-testable in isolation.
 *
 * @param displayDomain - The custom domain (e.g. `mail.acme.example`). When
 *   absent the address is left blank — there is nothing to anchor `no-reply@`
 *   to, and a bare local part is not a valid sender address.
 * @param senderName - Preferred display name (e.g. the organization name);
 *   falls back to the domain, then to empty. A whitespace-only name counts as
 *   empty (it is free-text user input) so the fallback still applies. Capped at
 *   100 chars to match the from_name input's maxlength and the server-side limit.
 */
export function buildDomainEmailDefaults(
  displayDomain?: string,
  senderName?: string
): EmailConfigDefaults {
  const domain = displayDomain ?? '';
  // Trim before the fallback: a whitespace-only sender name would otherwise be
  // truthy here, survive as the from_name, and then get trimmed away by
  // createDefaultFormState — leaving a blank name even when a domain is present.
  const name = senderName?.trim() || domain;
  return {
    fromAddress: domain ? `${NO_REPLY_LOCAL_PART}@${domain}` : '',
    fromName: name.slice(0, FROM_NAME_MAX_LENGTH),
  };
}

function createDefaultFormState(defaults: EmailConfigDefaults = {}): EmailConfigFormState {
  return {
    from_name: defaults.fromName?.trim() || '',
    from_address: defaults.fromAddress?.trim() || '',
    reply_to: '',
    enabled: false,
  };
}

function configToFormState(config: CustomDomainEmailConfig): EmailConfigFormState {
  return {
    from_name: config.from_name,
    from_address: config.from_address,
    reply_to: config.reply_to ?? '',
    enabled: config.enabled,
  };
}

function senderPayload(draft: EmailConfigFormState): EmailConfigFormState {
  return {
    from_name: draft.from_name.trim(),
    from_address: draft.from_address.trim(),
    reply_to: draft.reply_to.trim(),
    enabled: draft.enabled,
  };
}

const senderFields = ['from_name', 'from_address', 'reply_to', 'enabled'] as const;

type SenderSnapshot = EmailConfigFormState & { created_at: number };

function snapshot(config: CustomDomainEmailConfig): SenderSnapshot {
  return { ...configToFormState(config), created_at: config.created_at.getTime() / 1000 };
}

function senderPatch(
  draft: EmailConfigFormState,
  saved: EmailConfigFormState,
  original: SenderSnapshot
) {
  const payload = senderPayload(draft);
  const edited = senderFields.filter((field) => draft[field] !== saved[field]);
  return {
    ...Object.fromEntries(edited.map((field) => [field, payload[field]])),
    expected: {
      created_at: original.created_at,
      ...Object.fromEntries(edited.map((field) => [field, original[field]])),
    },
  };
}

function matchesSubmission(
  submitted: EmailConfigFormState,
  previous: EmailConfigFormState | null,
  config: CustomDomainEmailConfig
) {
  // Both endpoints collapse ASCII whitespace in the display name. Compare
  // just the fields written by this request, leaving the draft untouched.
  const expected = senderPayload(submitted);
  expected.from_name = expected.from_name.replace(/[ \t\n\r\f\v]+/g, ' ');
  const current = configToFormState(config);
  return senderFields.every((field) =>
    (previous && submitted[field] === previous[field]) || current[field] === expected[field]
  );
}

function sameSender(a: EmailConfigFormState, b: EmailConfigFormState): boolean {
  return (
    a.from_name === b.from_name &&
    a.from_address === b.from_address &&
    a.reply_to === b.reply_to &&
    a.enabled === b.enabled
  );
}

// Take the saved value of each field that still has its baseline text. The
// others are edits, and stay as typed.
function mergeSender(
  current: EmailConfigFormState,
  baseline: EmailConfigFormState,
  saved: EmailConfigFormState
): EmailConfigFormState {
  return {
    from_name: current.from_name === baseline.from_name ? saved.from_name : current.from_name,
    from_address:
      current.from_address === baseline.from_address ? saved.from_address : current.from_address,
    reply_to: current.reply_to === baseline.reply_to ? saved.reply_to : current.reply_to,
    enabled: current.enabled === baseline.enabled ? saved.enabled : current.enabled,
  };
}

// Preserve explicit client errors, including the missing-domain redirect.
// Timeouts, server errors and unreadable responses leave the outcome uncertain.
function isSaveRejected(error: unknown): boolean {
  const failure = error as { response?: { status?: number }; status?: number; code?: unknown };
  const status = failure?.response?.status ?? failure?.status ?? failure?.code;
  return typeof status === 'number' && status >= 400 && status < 500 && status !== 408;
}

/* eslint max-lines-per-function: off */
export function useEmailConfig(domainExtId: string) {
  const domainsStore = useDomainsStore();
  const bootstrapStore = useBootstrapStore();
  const { cust } = storeToRefs(bootstrapStore);
  const notifications = useNotificationsStore();
  const { t } = useI18n();
  const redirectToNotFound = useDomainNotFoundRedirect();

  /** Whether the email validation endpoint is deployed and stable. */
  const isValidateEndpointStable = computed(
    () => cust.value?.feature_flags?.email_validate_endpoint ?? false
  );

  /** Whether the initial config fetch is in progress. */
  const isLoading = ref(false);
  /** Whether `initialize` has completed at least once. */
  const isInitialized = ref(false);
  /** Keep writes serialized through any follow-up read. */
  const isSaving = ref(false);
  const unconfirmedDraft = ref<EmailConfigFormState>();
  const needsSaveCheck = computed(() => unconfirmedDraft.value !== undefined);
  /** Whether a DNS validation request is in flight. */
  const activeValidation = ref<symbol>();
  const isValidating = computed(() => activeValidation.value !== undefined);
  /** Whether a delete request is in flight. */
  const isDeleting = ref(false);
  /** Whether a test email request is in flight. */
  const isTesting = ref(false);
  /** Result from the last test email attempt. */
  const testResult = ref<TestEmailConfigResponse | null>(null);
  /** Error message from the last failed test email attempt. */
  const testError = ref<string>('');
  /** The most recent API error, or null. */
  const error = ref<ApplicationError | null>(null);

  onUnmounted(() => {
    activeValidation.value = undefined;
  });

  /** The full config object from the API. Null = unconfigured (404). */
  const emailConfig = ref<CustomDomainEmailConfig | null>(null);

  /** Current form state (editable). */
  const formState = ref<EmailConfigFormState>(createDefaultFormState());

  /** Snapshot of form state at last save/load. Used for unsaved-changes detection. */
  const savedFormState = ref<EmailConfigFormState | null>(null);

  // Discard uses the latest saved values. A field hidden by a draft still
  // needs to be checked against the last value the editor actually saw.
  let original: SenderSnapshot | null = null;

  /** Sender defaults for an unconfigured domain (captured on initialize, reused
   *  after delete so the form returns to the `no-reply@<domain>` starting point). */
  const senderDefaults = ref<EmailConfigDefaults>({});

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => {
      if (err.code === 404) return redirectToNotFound();
      error.value = err;
    },
  };

  const { wrap } = useAsyncHandler(defaultAsyncHandlerOptions);

  // A second handler for save/delete actions that should NOT toggle
  // isLoading (which controls the full-page loading state). These actions
  // manage their own loading flags (isSaving, isDeleting).
  const { wrap: wrapAction } = useAsyncHandler({
    ...defaultAsyncHandlerOptions,
    setLoading: undefined,
  });

  // ---------------------------------------------------------------------------
  // Computed
  // ---------------------------------------------------------------------------

  /** Whether an email config exists for this domain. */
  const isConfigured = computed(() => emailConfig.value !== null);

  /** Whether the config is verified (DNS records confirmed). */
  const isVerified = computed(() => emailConfig.value?.verification_status === 'verified');

  /** Whether emails are using the fallback global sender. */
  const usesFallbackSender = computed(
    () => !isConfigured.value || !isVerified.value || emailConfig.value?.enabled === false
  );

  /** DNS records from the current config. */
  const dnsRecords = computed(() => emailConfig.value?.dns_records ?? []);

  /** Validation status from the current config. */
  const validationStatus = computed(() => emailConfig.value?.verification_status ?? 'pending');

  /** Last validated timestamp. */
  const lastValidatedAt = computed(() => emailConfig.value?.last_validated_at ?? null);

  /** Timestamp when DNS record check completed. */
  const dnsCheckCompletedAt = computed(() => emailConfig.value?.dns_check_completed_at ?? null);

  /** Timestamp when provider verification check completed. */
  const providerCheckCompletedAt = computed(
    () => emailConfig.value?.provider_check_completed_at ?? null
  );

  /** Last error from verification (e.g., "Provider status: not_found"). */
  const lastError = computed(() => emailConfig.value?.last_error ?? null);

  /** Whether the sender is still verified although its last check got no answer. */
  const lastCheckInconclusive = computed(
    () => emailConfig.value?.last_check_inconclusive ?? false
  );

  // Reverting the draft during a save can still leave a change to submit.
  const hasUnsavedChanges = computed(
    () =>
      isSaving.value ||
      needsSaveCheck.value ||
      (savedFormState.value !== null && !sameSender(formState.value, savedFormState.value))
  );

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  /**
   * Load the current email config for this domain.
   * 404 is treated as "unconfigured" (emailConfig = null), not an error.
   */
  const initialize = (defaults: EmailConfigDefaults = {}) =>
    wrap(async () => {
      error.value = null;
      senderDefaults.value = defaults;
      const config = await domainsStore.getEmailConfig(domainExtId);
      emailConfig.value = config;
      original = config && snapshot(config);

      if (config) {
        formState.value = configToFormState(config);
      } else {
        formState.value = createDefaultFormState(defaults);
      }
      savedFormState.value = { ...formState.value };
      isInitialized.value = true;
    });

  // Refresh untouched fields and acknowledge our own writes. A poll or a
  // different field's save must not accept a competing edit on our behalf.
  const refreshSnapshot = (config: CustomDomainEmailConfig, applied?: EmailConfigFormState) => {
    const next = snapshot(config);
    const saved = savedFormState.value;
    const prior = original;
    if (prior && saved) {
      for (const field of senderFields) {
        const draft = formState.value[field];
        if (draft === saved[field] || draft === next[field]) continue;
        if (applied && applied[field] !== saved[field]) continue;
        Object.assign(next, { [field]: prior[field], created_at: prior.created_at });
      }
    }
    original = next;
  };

  const recordSender = (config: CustomDomainEmailConfig | null, applied?: EmailConfigFormState) => {
    if (config) refreshSnapshot(config, applied);
    else original = null;
    if (config?.from_address !== emailConfig.value?.from_address) {
      activeValidation.value = undefined;
    }
    emailConfig.value = config;
    savedFormState.value = config
      ? configToFormState(config)
      : createDefaultFormState(senderDefaults.value);
  };

  const finishSave = (submitted: EmailConfigFormState) => {
    if (!savedFormState.value) return;
    const unchanged = sameSender(formState.value, submitted);
    formState.value = mergeSender(formState.value, submitted, savedFormState.value);
    if (!unchanged) return;
    notifications.show(t('web.domains.email.update_success'), 'success', 'top');
  };

  // A missing reply can follow a committed write. Never repeat the write to check it.
  const checkSavedSender = async (submitted: EmailConfigFormState) => {
    let config: CustomDomainEmailConfig | null;
    try {
      config = await domainsStore.getEmailConfig(domainExtId, { strict: true });
    } catch {
      unconfirmedDraft.value = submitted;
      return undefined;
    }

    unconfirmedDraft.value = undefined;
    // A different sender can have the same display name. Keep the draft
    // and its original precondition even if the conflict response was lost.
    if (config && original && config.created_at.getTime() / 1000 !== original.created_at) {
      emailConfig.value = config;
      notifications.show(t('api.domains.errors.sender_changed'), 'error', 'top');
      // Already reported. Do not replace this message with the transport error.
      return undefined;
    }

    const previous = savedFormState.value;
    const confirmed = config !== null &&
      matchesSubmission(submitted, original ? previous : null, config);
    recordSender(config, confirmed ? submitted : undefined);
    // The submitted text is still a draft. Only refresh the fields that were
    // not changed before the save or after it, so a field that was changed back
    // stays an edit. Keep the full draft if the sender was removed elsewhere.
    if (config && !confirmed && previous && savedFormState.value) {
      const draft = mergeSender(submitted, previous, savedFormState.value);
      formState.value = mergeSender(formState.value, submitted, draft);
    }
    return confirmed;
  };

  const retrySaveCheck = async () => {
    const submitted = unconfirmedDraft.value;
    if (!submitted || isSaving.value) return;
    isSaving.value = true;
    try {
      if (await checkSavedSender(submitted)) finishSave(submitted);
    } finally {
      isSaving.value = false;
    }
  };

  const writeSender = async (submitted: EmailConfigFormState) => {
    const saved = savedFormState.value;
    if (!saved) return false;
    try {
      const result = original
        ? await domainsStore.patchEmailConfig(domainExtId, senderPatch(submitted, saved, original))
        : await domainsStore.putEmailConfig(domainExtId, {
            ...senderPayload(submitted), create_only: true,
          });
      recordSender(result, submitted);
    } catch (err) {
      if (isSaveRejected(err)) throw err;

      const confirmed = await checkSavedSender(submitted);
      if (confirmed === undefined) return false;
      if (!confirmed) throw err;
    }
    return true;
  };

  const saveConfig = async () => {
    if (isSaving.value || isDeleting.value || needsSaveCheck.value) return;
    isSaving.value = true;
    error.value = null;

    const submitted = { ...formState.value };
    try {
      const saved = await wrapAction(() => writeSender(submitted));
      if (saved) finishSave(submitted);
    } finally {
      isSaving.value = false;
    }
  };

  /**
   * Delete the email config, reverting to the global sender.
   */
  const deleteConfig = async () => {
    if (isSaving.value || isDeleting.value || needsSaveCheck.value) return;
    isDeleting.value = true;
    error.value = null;

    try {
      await wrapAction(async () => {
        await domainsStore.deleteEmailConfig(domainExtId);
        activeValidation.value = undefined;
        emailConfig.value = null;
        original = null;
        formState.value = createDefaultFormState(senderDefaults.value);
        savedFormState.value = { ...formState.value };
        notifications.show(t('web.domains.email.delete_success'), 'success', 'top');
      });
    } finally {
      isDeleting.value = false;
    }
  };

  // A save can replace a completed check with an earlier snapshot. Wait
  // for it to settle and only apply a response for the current sender.
  const canApplyValidation = (sender: CustomDomainEmailConfig | null) =>
    !isSaving.value && emailConfig.value === sender;

  // The owner can edit the sender while either the initial request or a
  // follow-up read is in flight. Keep those edits and refresh the other fields.
  // An unconfirmed save still needs the earlier snapshot for its comparison.
  const applyValidation = (config: CustomDomainEmailConfig) => {
    emailConfig.value = config;
    if (needsSaveCheck.value || !savedFormState.value) return;
    refreshSnapshot(config);
    const saved = configToFormState(config);
    formState.value = mergeSender(formState.value, savedFormState.value, saved);
    savedFormState.value = saved;
  };

  const validateDomain = async () => {
    if (isValidating.value) return;
    const check = Symbol();
    activeValidation.value = check;
    const isCurrent = () => activeValidation.value === check;
    const sender = emailConfig.value;
    error.value = null;

    // Without the feature flag a 404 can mean the endpoint is missing.
    // Only the stable endpoint uses the standard domain error handler.
    const stable = isValidateEndpointStable.value;
    const request = async () => {
      try {
        return await domainsStore.validateEmailConfig(domainExtId);
      } catch (err) {
        if (!isCurrent()) return;
        if (stable) throw err;
        notifications.show(t('web.domains.email.validation_failed'), 'error', 'top');
      }
    };

    try {
      const response = stable ? await wrap(request) : await request();
      if (!isCurrent()) return;
      if (response?.record && canApplyValidation(sender)) applyValidation(response.record);
      // The POST queues the DNS and provider checks. Read their results separately.
      await pollForValidationResult(isCurrent);
    } finally {
      if (isCurrent()) activeValidation.value = undefined;
    }
  };

  /**
   * Check if validation has completed: a final status and both completion
   * timestamps. The status alone does not say so, since a verified sender
   * stays verified while it is checked again.
   */
  const isValidationComplete = (config: CustomDomainEmailConfig): boolean => config.verification_status !== 'pending'
      && config.dns_check_completed_at != null
      && config.provider_check_completed_at != null;

  const readValidation = async (isCurrent: () => boolean) => {
    const sender = emailConfig.value;
    const config = await domainsStore.getEmailConfig(domainExtId);
    // A save or its confirmation read can supersede this snapshot.
    if (isSaving.value) await until(isSaving).toBe(false);
    if (!isCurrent()) return 'done';
    if (!canApplyValidation(sender)) return 'superseded';
    if (!config) return 'pending';
    applyValidation(config);
    return isValidationComplete(config) ? 'done' : 'pending';
  };

  /** Poll ten times, allowing one replacement if a save overtakes the last read. */
  const pollForValidationResult = async (isCurrent: () => boolean) => {
    const maxAttempts = 10;
    let limit = maxAttempts;
    for (let attempt = 1; attempt <= limit; attempt++) {
      await new Promise((resolve) => setTimeout(resolve, 3000));
      if (!isCurrent()) return;
      try {
        const result = await readValidation(isCurrent);
        if (result === 'done') return;
        if (result === 'superseded' && attempt === maxAttempts) limit += 1;
      } catch (err: unknown) {
        // Stop on auth errors and retry transient failures.
        const status = (err as { response?: { status?: number } })?.response?.status;
        if (!isCurrent() || status === 401 || status === 403) return;
      }
    }
  };

  /**
   * Send a test email using the currently saved configuration.
   * Works even when enabled=false — lets users verify delivery before enabling.
   */
  const sendTestEmail = async () => {
    isTesting.value = true;
    testResult.value = null;
    testError.value = '';
    // The handler records the failure here; a stale one must not be read
    // as this send's.
    error.value = null;

    try {
      const result = await wrapAction(async () => await domainsStore.testEmailConfig(domainExtId));

      if (result) {
        testResult.value = result;
        if (result.success) {
          notifications.show(t('web.domains.email.test_email_sent'), 'success', 'top');
        } else {
          testError.value = result.message || t('web.domains.email.test_email_failed');
          notifications.show(testError.value, 'error', 'top');
        }
      } else {
        testError.value = testFailureMessage(error.value);
      }
    } finally {
      isTesting.value = false;
    }
  };

  /**
   * The inline message for a send that got no answer. A 429 is the
   * per-customer send limit (the API's LimitExceeded body carries
   * retry_after in seconds); everything else is a generic failure.
   */
  const testFailureMessage = (failure: ApplicationError | null): string => {
    if (failure?.code !== 429) return t('web.domains.email.test_email_failed');

    const retryAfter = Number(failure.details?.retry_after);
    if (!Number.isFinite(retryAfter) || retryAfter <= 0) {
      return t('web.domains.email.test_email_rate_limited');
    }
    return t('web.domains.email.test_email_rate_limited_retry', {
      minutes: Math.max(1, Math.ceil(retryAfter / 60)),
    });
  };

  /**
   * Reset form to last-saved state.
   */
  const discardChanges = () => {
    if (!isSaving.value && !needsSaveCheck.value && savedFormState.value) {
      // Confirmation can discover a replacement while the draft is still
      // visible. Discard must show the sender the next edit will compare.
      if (emailConfig.value) savedFormState.value = configToFormState(emailConfig.value);
      formState.value = { ...savedFormState.value };
      original = emailConfig.value && snapshot(emailConfig.value);
    }
  };

  return {
    // State
    isLoading,
    isInitialized,
    isSaving,
    needsSaveCheck,
    isValidating,
    isDeleting,
    isTesting,
    testResult,
    testError,
    error,
    emailConfig,
    formState,

    // Computed
    isConfigured,
    isVerified,
    usesFallbackSender,
    dnsRecords,
    validationStatus,
    lastValidatedAt,
    dnsCheckCompletedAt,
    providerCheckCompletedAt,
    lastError,
    lastCheckInconclusive,
    hasUnsavedChanges,

    // Actions
    initialize,
    saveConfig,
    retrySaveCheck,
    deleteConfig,
    validateDomain,
    sendTestEmail,
    discardChanges,
  };
}

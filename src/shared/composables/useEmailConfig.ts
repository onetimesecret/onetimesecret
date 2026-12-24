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
import { useRouter } from 'vue-router';

import { useAsyncHandler, type AsyncHandlerOptions } from './useAsyncHandler';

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

// A save compares against the raw fields at submit (before trimming).
// A DNS refresh compares against the last confirmed sender instead.
function applySavedFields(
  current: EmailConfigFormState,
  baseline: EmailConfigFormState,
  saved: EmailConfigFormState
) {
  if (current.from_name === baseline.from_name) current.from_name = saved.from_name;
  if (current.from_address === baseline.from_address) current.from_address = saved.from_address;
  if (current.reply_to === baseline.reply_to) current.reply_to = saved.reply_to;
  if (current.enabled === baseline.enabled) current.enabled = saved.enabled;
}

/* eslint max-lines-per-function: off */
export function useEmailConfig(domainExtId: string) {
  const domainsStore = useDomainsStore();
  const bootstrapStore = useBootstrapStore();
  const { cust } = storeToRefs(bootstrapStore);
  const notifications = useNotificationsStore();
  const { t } = useI18n();
  const router = useRouter();

  /** Whether the email validation endpoint is deployed and stable. */
  const isValidateEndpointStable = computed(
    () => cust.value?.feature_flags?.email_validate_endpoint ?? false
  );

  /** Whether the initial config fetch is in progress. */
  const isLoading = ref(false);
  /** Whether `initialize` has completed at least once. */
  const isInitialized = ref(false);
  /** Whether a save (PUT/PATCH) request is in flight. */
  const isSaving = ref(false);
  /** Whether a DNS validation request is in flight. */
  const isValidating = ref(false);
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
  /** Stop polling after unmount or removal of the configuration. */
  const pollingCancelled = ref(false);

  onUnmounted(() => {
    pollingCancelled.value = true;
  });

  /** The full config object from the API. Null = unconfigured (404). */
  const emailConfig = ref<CustomDomainEmailConfig | null>(null);

  /** Current form state (editable). */
  const formState = ref<EmailConfigFormState>(createDefaultFormState());

  /** Snapshot of form state at last save/load. Used for unsaved-changes detection. */
  const savedFormState = ref<EmailConfigFormState | null>(null);

  /** Sender defaults for an unconfigured domain (captured on initialize, reused
   *  after delete so the form returns to the `no-reply@<domain>` starting point). */
  const senderDefaults = ref<EmailConfigDefaults>({});

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => {
      if (err.code === 404) {
        return router.push({ name: 'NotFound' });
      }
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

  /** Whether the form has been modified since last save/load. */
  const hasUnsavedChanges = computed(() => {
    if (!savedFormState.value) return false;
    const current = formState.value;
    const saved = savedFormState.value;
    return (
      current.from_name !== saved.from_name ||
      current.from_address !== saved.from_address ||
      current.reply_to !== saved.reply_to ||
      current.enabled !== saved.enabled
    );
  });

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  /**
   * Load the current email config for this domain.
   * 404 is treated as "unconfigured" (emailConfig = null), not an error.
   */
  const initialize = (defaults: EmailConfigDefaults = {}) =>
    wrap(async () => {
      senderDefaults.value = defaults;
      const config = await domainsStore.getEmailConfig(domainExtId);
      emailConfig.value = config;

      if (config) {
        formState.value = configToFormState(config);
      } else {
        formState.value = createDefaultFormState(defaults);
      }
      savedFormState.value = { ...formState.value };
      isInitialized.value = true;
    });

  const acceptConfig = (config: CustomDomainEmailConfig, baseline: EmailConfigFormState) => {
    emailConfig.value = config;
    savedFormState.value = configToFormState(config);
    applySavedFields(formState.value, baseline, savedFormState.value);
  };

  /**
   * Save the current form state.
   * Auto-selects PUT (new config) vs PATCH (update existing).
   */
  const saveConfig = async () => {
    isSaving.value = true;
    error.value = null;
    const submitted = { ...formState.value };

    try {
      const result = await wrapAction(async () => {
        // Sender identity payload (no provider or api_key - uses installation defaults)
        const payload = {
          from_name: submitted.from_name.trim(),
          from_address: submitted.from_address.trim(),
          reply_to: submitted.reply_to.trim(),
          enabled: submitted.enabled,
        };

        if (isConfigured.value) {
          return await domainsStore.patchEmailConfig(domainExtId, payload);
        } else {
          return await domainsStore.putEmailConfig(domainExtId, payload);
        }
      });

      if (result) {
        acceptConfig(result, submitted);
        notifications.show(t('web.domains.email.update_success'), 'success', 'top');
      }
    } finally {
      isSaving.value = false;
    }
  };

  /**
   * Delete the email config, reverting to the global sender.
   */
  const deleteConfig = async () => {
    isDeleting.value = true;
    error.value = null;

    try {
      await wrapAction(async () => {
        await domainsStore.deleteEmailConfig(domainExtId);
        pollingCancelled.value = true;
        emailConfig.value = null;
        formState.value = createDefaultFormState(senderDefaults.value);
        savedFormState.value = { ...formState.value };
        notifications.show(t('web.domains.email.delete_success'), 'success', 'top');
      });
    } finally {
      isDeleting.value = false;
    }
  };

  // Both the validation POST and each poll return a full sender configuration.
  // A save or removal replaces the record while the check is in flight.
  const applyValidation = (
    config: CustomDomainEmailConfig,
    previous: CustomDomainEmailConfig | null
  ) => {
    // Poll again after a concurrent save. Its reply may still say pending
    // even when this check has finished.
    if (isSaving.value || emailConfig.value !== previous) return false;
    acceptConfig(config, savedFormState.value ?? formState.value);
    return true;
  };

  /**
   * Trigger DNS record validation for the domain's email config.
   * Updates the local config with refreshed validation status.
   *
   * When the `email_validate_endpoint` feature flag is enabled, uses the
   * standard `wrap` error handler. Otherwise falls back to direct error
   * handling because the validate endpoint may not exist yet (backend #2803)
   * and a 404 here means "endpoint missing", not "domain not found".
   */
  const validateDomain = async () => {
    if (isValidating.value) return;
    isValidating.value = true;
    pollingCancelled.value = false;
    error.value = null;

    const previous = emailConfig.value;

    if (isValidateEndpointStable.value) {
      try {
        const response = await wrap(
          async () => await domainsStore.validateEmailConfig(domainExtId)
        );
        if (response?.record) applyValidation(response.record, previous);
      } finally {
        // Poll for result — the POST returns immediately, without completion
        // timestamps, while a background worker performs DNS lookups. Without
        // polling the UI stays stuck on 'pending' until the user manually
        // refreshes.
        await pollForValidationResult();
        isValidating.value = false;
      }
    } else {
      try {
        const response = await domainsStore.validateEmailConfig(domainExtId);
        if (response.record) applyValidation(response.record, previous);
      } catch {
        notifications.show(t('web.domains.email.validation_failed'), 'error', 'top');
      } finally {
        await pollForValidationResult();
        isValidating.value = false;
      }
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

  /**
   * Fetch and update email config from the store.
   */
  const updateEmailConfig = async (retryIfSuperseded = false): Promise<boolean> => {
    try {
      const previous = emailConfig.value;
      const config = await domainsStore.getEmailConfig(domainExtId);
      if (!config) return false;

      // A failed save leaves this result usable. A successful save replaces
      // the record, so allow one fresh read if there are no polls left.
      if (isSaving.value) await until(isSaving).toBe(false);
      if (pollingCancelled.value) return true;
      if (!applyValidation(config, previous)) {
        return retryIfSuperseded ? updateEmailConfig() : false;
      }
      return isValidationComplete(config);
    } catch (err: unknown) {
      // Break on non-retriable auth errors; retry transient failures
      const status = (err as { response?: { status?: number } })?.response?.status;
      if (status === 401 || status === 403) return true; // Signal to stop polling
      return false;
    }
  };

  /**
   * Poll the GET email-config endpoint until the validation has completed
   * or the maximum number of attempts is reached. The background
   * worker typically completes within 1-3 seconds, so 3s intervals for
   * up to 30s covers even degraded-DNS scenarios.
   */
  const pollForValidationResult = async (intervalMs = 3000, maxAttempts = 10): Promise<void> => {
    for (let attempt = 0; attempt < maxAttempts; attempt++) {
      await new Promise((resolve) => setTimeout(resolve, intervalMs));
      if (pollingCancelled.value) return;
      const shouldStop = await updateEmailConfig(attempt === maxAttempts - 1);
      if (shouldStop) return;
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
    if (savedFormState.value) {
      formState.value = { ...savedFormState.value };
    }
  };

  return {
    // State
    isLoading,
    isInitialized,
    isSaving,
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
    deleteConfig,
    validateDomain,
    sendTestEmail,
    discardChanges,
  };
}

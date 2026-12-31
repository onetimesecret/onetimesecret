// src/shared/composables/useSignupConfig.ts

/**
 * Composable for managing per-domain signup validation configuration.
 *
 * Follows the useSsoConfig lifecycle pattern (minus credential handling):
 * - initialize: fetch current config (record null = unconfigured, not error)
 * - saveConfig: PUT full replacement
 * - deleteConfig: removes config (falls back to global signup policy)
 * - discardChanges: resets form state to last-saved snapshot
 * - hasUnsavedChanges: computed diff between form and saved state
 *
 * Auth-override semantics (ADR-024, shared with useSigninConfig via
 * useAuthOverrideState):
 * - Unconfigured domains are SEEDED from the inherited global state
 *   (response `details`), so the signup-enabled control shows what actually
 *   runs — there is no separate display path.
 * - Every save materializes an explicit override (`enabled: true` via
 *   asExplicitOverride). Saving pins the domain against future changes to
 *   the workspace defaults; deleteConfig unpins.
 *
 * @param domainExtId - Domain external ID for API calls
 */

import type { PutSignupConfigRequest } from '@/schemas/api/domains/requests/signup-config';
import type { SignupConfigDetails } from '@/schemas/api/domains/responses/signup-config';
import { createError, type ApplicationError } from '@/schemas/errors';
import type {
  CustomDomainSignupConfig,
  SignupValidationStrategy,
} from '@/schemas/shapes/domains/signup-config';
import { SignupConfigService } from '@/services/signup-config.service';
import { useNotificationsStore } from '@/shared/stores';
import { computed, onScopeDispose, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter } from 'vue-router';

import { type AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';
import { asExplicitOverride, createAuthOverrideState } from './useAuthOverrideState';

/**
 * Form state for signup configuration.
 */
export interface SignupConfigFormState {
  validation_strategy: SignupValidationStrategy;
  allowed_signup_domains: string[];
  /** Also allow the domain's own registrable domain (domain_allowlist only). */
  allow_base_domain: boolean;
  enabled: boolean;
  signup_enabled: boolean;
  autoverify: boolean;
}

/**
 * Seed form state for an unconfigured domain from the inherited global
 * state (ADR-024): the signup-enabled control shows what actually runs, and
 * the first explicit save materializes this snapshot plus the user's edits.
 */
function createSeededFormState(details: SignupConfigDetails | null): SignupConfigFormState {
  return {
    validation_strategy: 'passthrough',
    allowed_signup_domains: [],
    allow_base_domain: false,
    enabled: false,
    signup_enabled: details?.effective_enabled ?? false,
    autoverify: false,
  };
}

/**
 * Order-insensitive array equality check for string arrays.
 */
function arraysEqual(a: string[], b: string[]): boolean {
  if (a.length !== b.length) return false;
  const sortedA = [...a].sort();
  const sortedB = [...b].sort();
  return sortedA.every((val, idx) => val === sortedB[idx]);
}

function sameSettings(a: SignupConfigFormState, b: SignupConfigFormState): boolean {
  return (
    a.validation_strategy === b.validation_strategy &&
    a.allow_base_domain === b.allow_base_domain &&
    a.enabled === b.enabled &&
    a.signup_enabled === b.signup_enabled &&
    a.autoverify === b.autoverify
  );
}

// Carry only this editor's additions and removals onto the latest list.
// A union would bring back domains removed in the other editor.
function reviewDomains(saved: string[], draft: string[], latest: string[]): string[] {
  const removed = new Set(saved.filter((domain) => !draft.includes(domain)));
  const added = draft.filter((domain) => !saved.includes(domain) && !latest.includes(domain));
  return [...latest.filter((domain) => !removed.has(domain)), ...added];
}

/**
 * Convert API response to form state.
 */
function configToFormState(config: CustomDomainSignupConfig): SignupConfigFormState {
  return {
    validation_strategy: config.validation_strategy,
    allowed_signup_domains: config.allowed_signup_domains ?? [],
    allow_base_domain: config.allow_base_domain ?? false,
    enabled: config.enabled,
    signup_enabled: config.signup_enabled ?? false,
    autoverify: config.autoverify ?? false,
  };
}

/* eslint max-lines-per-function: off */
export function useSignupConfig(domainExtId: string) {
  const notifications = useNotificationsStore();
  const { t } = useI18n();
  const router = useRouter();

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------

  const isLoading = ref(true);
  const isInitialized = ref(false);
  const isSaving = ref(false);
  const saveNotice = ref<'review' | 'conflict' | 'unavailable' | null>(null);
  let disposed = false;
  onScopeDispose(() => {
    disposed = true;
  }, true);
  const isDeleting = ref(false);
  const error = ref<ApplicationError | null>(null);

  /** The full config object from the API. Null = unconfigured. */
  const signupConfig = ref<CustomDomainSignupConfig | null>(null);

  /**
   * Resolution details from the last API response (ADR-024): the global
   * capability and the resolver's effective output for this domain. The UI
   * displays these; it never re-derives them from the raw flags.
   */
  const details = ref<SignupConfigDetails | null>(null);

  /** Current form state (editable). */
  const formState = ref<SignupConfigFormState>(createSeededFormState(null));

  /** Snapshot of form state at last save/load. Used for unsaved-changes detection. */
  const savedFormState = ref<SignupConfigFormState | null>(null);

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

  // A second handler for save/delete actions that should NOT toggle isLoading.
  const { wrap: wrapAction } = useAsyncHandler({
    ...defaultAsyncHandlerOptions,
    setLoading: undefined,
  });

  // ---------------------------------------------------------------------------
  // Computed
  // ---------------------------------------------------------------------------

  /** Whether a signup config record exists for this domain. */
  const isConfigured = computed(() => signupConfig.value !== null);

  /** Whether per-domain signup validation is configured AND enabled. */
  const isEnabled = computed(() => signupConfig.value?.enabled ?? false);

  /**
   * Shared auth-override display state (ADR-024): effective/global
   * availability and the workspace-default flag that drives the badge.
   */
  const overrideState = createAuthOverrideState(signupConfig, details);

  /** Whether the form has been modified since last save/load. */
  const hasUnsavedChanges = computed(() => {
    if (!savedFormState.value) return false;
    const current = formState.value;
    const saved = savedFormState.value;
    return (
      !sameSettings(current, saved) ||
      !arraysEqual(current.allowed_signup_domains, saved.allowed_signup_domains)
    );
  });

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  const seedFormState = () => {
    formState.value = createSeededFormState(details.value);
  };

  const snapshotFormState = () => {
    savedFormState.value = {
      ...formState.value,
      allowed_signup_domains: [...formState.value.allowed_signup_domains],
    };
  };

  /**
   * Load the current signup config for this domain.
   * A null record means "unconfigured" — the form is seeded from the
   * inherited global state carried in details, not from static defaults.
   *
   * A response with neither record nor details (older backend 404 or a
   * payload that failed schema validation) fails loudly instead of seeding:
   * the seed is a guess about the inherited state, and a save would
   * materialize that guess as an explicit override (PR #3817, mirroring
   * useSigninConfig).
   */
  const readConfig = async () => {
    const response = await SignupConfigService.getConfigForDomain(domainExtId);
    if (response.record ? response.record.domain_id !== domainExtId : !response.details) {
      throw createError(t('web.COMMON.unexpected_error'), 'technical', 'error');
    }
    return response;
  };

  const initialize = () =>
    wrap(async () => {
      const response = await readConfig();
      signupConfig.value = response.record;
      details.value = response.details;

      if (response.record) {
        formState.value = configToFormState(response.record);
      } else {
        seedFormState();
      }
      snapshotFormState();
      isInitialized.value = true;
    });

  // A failed check must leave the form mounted and retryable.
  const { wrap: check } = useAsyncHandler({ notify: false });

  // This catches edits already saved in another tab. The API has no
  // conditional PUT, so a write between this read and the PUT can still race.
  const canReplaceConfig = async () => {
    const saved = savedFormState.value;
    if (!saved) return false;
    const latest = await check(readConfig);
    if (disposed) return false;
    if (!latest) {
      saveNotice.value = 'unavailable';
      return false;
    }

    const next = latest.record
      ? configToFormState(latest.record)
      : createSeededFormState(latest.details);
    const samePolicy = Boolean(latest.record) === isConfigured.value && sameSettings(saved, next);
    if (samePolicy && arraysEqual(saved.allowed_signup_domains, next.allowed_signup_domains)) {
      return true;
    }

    signupConfig.value = latest.record;
    details.value = latest.details;
    savedFormState.value = next;
    const draft = formState.value;
    if (
      samePolicy &&
      next.validation_strategy === 'domain_allowlist' &&
      draft.validation_strategy === 'domain_allowlist'
    ) {
      draft.allowed_signup_domains = reviewDomains(
        saved.allowed_signup_domains,
        draft.allowed_signup_domains,
        next.allowed_signup_domains
      );
      saveNotice.value = 'review';
    } else {
      // Do not carry edits across a reset, strategy change or changed flags.
      saveNotice.value = 'conflict';
    }
    return false;
  };

  /**
   * Save the current form state (PUT — full replacement).
   *
   * Always materializes an explicit override: `enabled: true` is forced here
   * (asExplicitOverride), never at individual call sites (ADR-024).
   */
  const saveConfig = async () => {
    if (isSaving.value || isDeleting.value || saveNotice.value === 'conflict') return;
    isSaving.value = true;
    error.value = null;

    try {
      if (!(await canReplaceConfig())) return;
      saveNotice.value = null;
      const result = await wrapAction(async () => {
        const payload: PutSignupConfigRequest = asExplicitOverride({
          validation_strategy: formState.value.validation_strategy,
          signup_enabled: formState.value.signup_enabled,
          autoverify: formState.value.autoverify,
        });

        // Only include the allowlist inputs when the strategy actually uses
        // them. Backend treats the omitted list as empty and the omitted flag
        // as false under PUT semantics, so switching away from
        // domain_allowlist clears both.
        if (formState.value.validation_strategy === 'domain_allowlist') {
          payload.allowed_signup_domains = formState.value.allowed_signup_domains;
          payload.allow_base_domain = formState.value.allow_base_domain;
        }

        return await SignupConfigService.putConfigForDomain(domainExtId, payload);
      });

      if (result?.record) {
        signupConfig.value = result.record;
        if (result.details) details.value = result.details;
        formState.value = configToFormState(result.record);
        snapshotFormState();
        notifications.show(t('web.domains.signup.update_success'), 'success', 'top');
      }
    } finally {
      isSaving.value = false;
    }
  };

  /**
   * Delete the signup config for this domain ("Reset to defaults"): unpins
   * the domain so it follows the workspace defaults again. The response
   * carries post-delete resolution details, so the reseeded form reflects
   * the now-inherited state without a refetch.
   */
  const deleteConfig = async () => {
    if (!isConfigured.value || isSaving.value || isDeleting.value || saveNotice.value === 'conflict') {
      return;
    }
    isDeleting.value = true;
    error.value = null;

    try {
      await wrapAction(async () => {
        const result = await SignupConfigService.deleteConfigForDomain(domainExtId);
        saveNotice.value = null;
        signupConfig.value = null;
        if (result.details) details.value = result.details;
        seedFormState();
        snapshotFormState();
        notifications.show(t('web.domains.signup.delete_success'), 'success', 'top');
      });
    } finally {
      isDeleting.value = false;
    }
  };

  /**
   * Reset form to last-saved state.
   */
  const discardChanges = () => {
    saveNotice.value = null;
    if (savedFormState.value) {
      formState.value = {
        ...savedFormState.value,
        allowed_signup_domains: [...savedFormState.value.allowed_signup_domains],
      };
    }
  };

  return {
    // State
    isLoading,
    isInitialized,
    isSaving,
    saveNotice,
    isDeleting,
    error,
    signupConfig,
    details,
    formState,

    // Computed
    isConfigured,
    isEnabled,
    hasUnsavedChanges,

    // Auth-override display state (ADR-024)
    globalEnabled: overrideState.globalEnabled,
    effectiveEnabled: overrideState.effectiveEnabled,
    isExplicitlyConfigured: overrideState.isExplicitlyConfigured,
    isWorkspaceDefault: overrideState.isWorkspaceDefault,
    isGloballyDisabled: overrideState.isGloballyDisabled,

    // Actions
    initialize,
    saveConfig,
    deleteConfig,
    discardChanges,
  };
}

// src/shared/composables/useIncomingConfig.ts

/**
 * Composable for managing per-domain incoming-secrets recipients
 * configuration.
 *
 * Follows the useSsoConfig lifecycle pattern:
 * - initialize: fetch current config (always returns a record; empty
 *   recipients + enabled=false means no IncomingConfig exists yet)
 * - saveConfig: persist explicit edits or just the immediate recipient/toggle action
 * - deleteConfig: DELETE the IncomingConfig record entirely
 * - addRecipient / removeRecipient: local form mutations (no server call)
 * - discardChanges: resets form state to last-saved snapshot
 * - hasUnsavedChanges: computed diff between form and saved state
 *
 * The admin endpoint returns plaintext `{email, name}` recipients so the
 * client can round-trip the existing list on save without the legacy
 * dual-state architecture. Anonymous-sender flows continue to use hashed
 * digests on a different endpoint.
 *
 * @param domainExtId - Domain external ID for API calls (string or ref)
 */

import type { ApplicationError } from '@/schemas/errors';
import type { PutDomainIncomingConfigRequest } from '@/schemas/api/domains/requests/incoming-config';
import type { CustomDomainIncomingConfig, DomainIncomingRecipient } from '@/schemas/shapes/domains/incoming-config';
import { IncomingConfigService } from '@/services/incomingConfig.service';
import { useNotificationsStore } from '@/shared/stores';
import { computed, getCurrentScope, ref, unref, type MaybeRef } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter } from 'vue-router';
import { type AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';

/**
 * Default maximum number of recipients allowed per domain. The backend
 * authoritative value is reported in the response and used at runtime;
 * this constant only seeds the ref before initialize() completes.
 */
const DEFAULT_MAX_RECIPIENTS = 20;

/**
 * Form state for incoming secrets recipients configuration.
 *
 * Recipients carry plaintext email + name. The admin endpoint round-trips
 * this shape; the anonymous-sender endpoint uses a separate hashed shape.
 */
export interface IncomingConfigFormState {
  /** Whether incoming secrets are enabled for this domain. */
  enabled: boolean;
  passphrase_required: boolean;
  max_ttl: number | null;
  memo_label: string;
  memo_prompt: string;
  memo_required: boolean;
  /** Array of recipients (plaintext email + display name). */
  recipients: DomainIncomingRecipient[];
}

function toFormState(record: Partial<CustomDomainIncomingConfig> = {}): IncomingConfigFormState {
  return {
    enabled: record.enabled ?? false,
    passphrase_required: record.passphrase_required ?? false,
    max_ttl: record.max_ttl ?? null,
    memo_label: record.memo_label ?? '',
    memo_prompt: record.memo_prompt ?? '',
    memo_required: record.memo_required ?? false,
    recipients: (record.recipients ?? []).map((r) => ({ ...r })),
  };
}

const manualFields = [
  'passphrase_required', 'max_ttl', 'memo_required', 'memo_label', 'memo_prompt',
] as const;

function changedSettings(current: IncomingConfigFormState, saved: IncomingConfigFormState) {
  return Object.fromEntries(
    manualFields.filter((key) => current[key] !== saved[key]).map((key) => [key, current[key]])
  );
}

/** Deep clone form state so snapshots stay independent of live mutations. */
function cloneFormState(state: IncomingConfigFormState): IncomingConfigFormState {
  return {
    ...state,
    recipients: state.recipients.map((r) => ({ ...r })),
  };
}

/** Order-sensitive recipient equality. Order may matter for display. */
export function recipientsEqual(
  a: DomainIncomingRecipient[],
  b: DomainIncomingRecipient[],
): boolean {
  if (a.length !== b.length) return false;
  return a.every((recipient, idx) => {
    const other = b[idx];
    return recipient.email === other.email && recipient.name === other.name;
  });
}

function formStatesEqual(
  a: IncomingConfigFormState,
  b: IncomingConfigFormState,
): boolean {
  return a.enabled === b.enabled && manualFields.every((key) => a[key] === b[key]) &&
    recipientsEqual(a.recipients, b.recipients);
}

export function hasIncomingSettings(saved: IncomingConfigFormState | null): boolean {
  return saved !== null && !formStatesEqual(saved, toFormState());
}

type ImmediateAction = 'enabled' | 'recipients';

// After a conflict keep only local additions. Never reintroduce a removed
// recipient or replace the name of an address already saved elsewhere.
function pendingAdditions(
  proposed: DomainIncomingRecipient[],
  original: DomainIncomingRecipient[],
  latest: DomainIncomingRecipient[],
) {
  const known = new Set([...original, ...latest].map((r) => r.email.toLowerCase()));
  return proposed.filter((r) => !known.has(r.email.toLowerCase()));
}

function buildPayload(
  current: IncomingConfigFormState,
  saved: IncomingConfigFormState,
  revision: string | undefined,
  action?: ImmediateAction
): PutDomainIncomingConfigRequest {
  // Always send the intended action, even when undoing a failed update.
  // An empty PUT or a recipient-only PUT would implicitly disable intake.
  if (action === 'enabled') return { enabled: current.enabled };
  const payload: PutDomainIncomingConfigRequest = action ? {} : changedSettings(current, saved);
  if (action === 'recipients' || !recipientsEqual(current.recipients, saved.recipients)) {
    payload.recipients = current.recipients.map((r) => ({ ...r }));
    payload.revision = revision ?? null;
    payload.enabled = current.enabled;
  } else if (current.enabled !== saved.enabled) {
    payload.enabled = current.enabled;
  }
  return payload;
}

// A route change replaces the editor, but its write can still be in flight.
// Share only completion, never a previous editor's settings or recipients.
const pendingWrites = new Map<string, Promise<void>>();

/* eslint max-lines-per-function: off */
export function useIncomingConfig(domainExtId: MaybeRef<string>) {
  const notifications = useNotificationsStore();
  const { t } = useI18n();
  const router = useRouter();
  const scope = getCurrentScope();

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------

  /** Whether the initial config fetch is in progress. */
  const isLoading = ref(false);
  /** Whether `initialize` has completed at least once. */
  const isInitialized = ref(false);
  /** Whether a save (PUT) request is in flight. */
  const isSaving = ref(false);
  /** Whether a delete request is in flight. */
  const isDeleting = ref(false);
  /** The most recent API error, or null. */
  const error = ref<ApplicationError | null>(null);

  /** Current form state (editable, plaintext recipients). */
  const formState = ref<IncomingConfigFormState>(toFormState());

  /** Snapshot of form state at last save/load. Used for unsaved-changes detection. */
  const savedFormState = ref<IncomingConfigFormState | null>(null);

  let savedRevision: string | undefined;
  const reloadReason = ref<'recipients' | 'delete' | null>(null);
  const needsReload = computed(() => reloadReason.value !== null);
  const editsBlocked = computed(() =>
    needsReload.value || isLoading.value || isSaving.value || isDeleting.value
  );

  /** Maximum recipients allowed (from server response or default). */
  const maxRecipients = ref<number>(DEFAULT_MAX_RECIPIENTS);

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => {
      // Only the active editor can redirect on a late 404.
      if (scope?.active === false) return;
      if (err.code === 404) {
        return router.push({ name: 'NotFound' });
      }
      error.value = err;
    },
  };

  const { wrap } = useAsyncHandler(defaultAsyncHandlerOptions);

  // Action wrapper that does not toggle isLoading; saveConfig/deleteConfig
  // own their own loading flags (isSaving/isDeleting).
  const { wrap: wrapAction } = useAsyncHandler({
    ...defaultAsyncHandlerOptions,
    setLoading: undefined,
  });

  function writeConfig<T>(operation: (extid: string) => Promise<T>) {
    const extid = unref(domainExtId);
    const request = wrapAction(() => operation(extid));
    const finish = () => {
      if (pendingWrites.get(extid) === pending) pendingWrites.delete(extid);
    };
    const pending = request.then(finish, finish);
    pendingWrites.set(extid, pending);
    return request;
  }

  // ---------------------------------------------------------------------------
  // Computed
  // ---------------------------------------------------------------------------

  const isConfigured = computed(() => hasIncomingSettings(savedFormState.value));

  /** Number of recipients in the form. */
  const recipientCount = computed(() => formState.value.recipients.length);

  /** Whether more recipients can be added. */
  const canAddMore = computed(
    () => formState.value.recipients.length < maxRecipients.value,
  );

  /** Whether the form has been modified since last save/load. */
  const hasUnsavedChanges = computed(() => {
    if (!savedFormState.value) return false;
    return !formStatesEqual(formState.value, savedFormState.value);
  });

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  function resetForm(record?: CustomDomainIncomingConfig) {
    savedRevision = record?.revision;
    reloadReason.value = null;
    if (record) maxRecipients.value = record.max_recipients;
    formState.value = toFormState(record);
    savedFormState.value = cloneFormState(formState.value);
  }

  /**
   * Load the current incoming config for this domain.
   *
   * The admin endpoint returns plaintext recipients so we populate
   * formState directly from the response. An empty record (no
   * IncomingConfig persisted yet) is a valid unconfigured state, not an
   * error.
   */
  const initialize = () =>
    wrap(async () => {
      error.value = null;
      const extid = unref(domainExtId);
      const pending = pendingWrites.get(extid);
      if (pending) await pending;
      if (scope?.active === false) return;
      const { record } = await IncomingConfigService.getConfigForDomain(extid);

      const saved = savedFormState.value;
      const additions = reloadReason.value === 'recipients' && saved
        ? pendingAdditions(formState.value.recipients, saved.recipients, record.recipients)
        : [];
      resetForm(record);
      formState.value.recipients.push(...additions);
      isInitialized.value = true;
    });

  function acceptSave(
    record: CustomDomainIncomingConfig,
    saved: IncomingConfigFormState,
    draft: Partial<IncomingConfigFormState>,
  ) {
    // A toggle can return a newer list while a failed edit is still
    // pending. Never attach its newer revision to that stale proposal.
    if (draft.recipients && !recipientsEqual(saved.recipients, record.recipients)) {
      reloadReason.value = 'recipients';
      return;
    }
    resetForm(record);
    Object.assign(formState.value, draft);
  }

  // A recipient edit or pause must never publish a half-written memo or
  // discard it when the server returns the saved settings.
  const saveConfig = async (
    { immediate }: { immediate?: ImmediateAction } = {}
  ): Promise<boolean> => {
    const saved = savedFormState.value;
    if (!saved || editsBlocked.value) return false;
    isSaving.value = true;
    error.value = null;

    try {
      const current = formState.value;
      const draft: Partial<IncomingConfigFormState> = immediate
        ? changedSettings(current, saved)
        : {};
      if (immediate === 'enabled' && !recipientsEqual(current.recipients, saved.recipients)) {
        draft.recipients = current.recipients;
      }
      const payload = buildPayload(current, saved, savedRevision, immediate);
      if (!Object.keys(payload).length) return true;
      const result = await writeConfig((extid) =>
        IncomingConfigService.putConfigForDomain(extid, payload)
      );

      if (result === 'changed') {
        reloadReason.value = 'recipients';
        return false;
      }

      if (!result) {
        // A lost response does not tell us whether the toggle took effect.
        // Keep the intended state dirty so a later edit cannot undo a pause.
        return false;
      }

      acceptSave(result.record, saved, draft);
      if (!immediate) {
        notifications.show(t('web.domains.incoming.update_success'), 'success', 'top');
      }
      return true;
    } finally {
      isSaving.value = false;
    }
  };

  /**
   * Delete the IncomingConfig record for this domain.
   *
   * Resets form state to the unconfigured default (disabled, no recipients).
   */
  const deleteConfig = async (): Promise<boolean> => {
    if (!isConfigured.value || editsBlocked.value) {
      return false;
    }
    const revision = savedRevision;
    isDeleting.value = true;
    error.value = null;

    try {
      // Missing revision (e.g. an older server) also requires a fresh read.
      const result = revision
        ? await writeConfig((extid) => IncomingConfigService.deleteConfigForDomain(extid, revision))
        : 'changed';
      if (result !== 'deleted') {
        if (result === 'changed') reloadReason.value = 'delete';
        return false;
      }
      resetForm();
      notifications.show(t('web.domains.incoming.delete_success'), 'success', 'top');
      return true;
    } finally {
      isDeleting.value = false;
    }
  };

  /**
   * Add a recipient to the form state.
   *
   * Local mutation only — no server call. Returns false if at capacity
   * or if the email is already present.
   */
  function addRecipient(email: string, name?: string): boolean {
    if (!canAddMore.value) {
      notifications.show(
        t('web.domains.incoming.max_recipients_reached', { max: maxRecipients.value }),
        'warning',
        'top',
      );
      return false;
    }

    const trimmedEmail = email.trim();
    const normalizedEmail = trimmedEmail.toLowerCase();
    const isDuplicate = formState.value.recipients.some(
      (r) => r.email.toLowerCase() === normalizedEmail,
    );

    if (isDuplicate) {
      notifications.show(t('web.domains.incoming.duplicate_recipient'), 'warning', 'top');
      return false;
    }

    const trimmedName = name?.trim();
    formState.value.recipients.push({
      email: trimmedEmail,
      name: trimmedName && trimmedName.length > 0 ? trimmedName : trimmedEmail.split('@')[0],
    });
    return true;
  }

  /** Remove a recipient from the form state by index. */
  function removeRecipient(index: number): void {
    if (index >= 0 && index < formState.value.recipients.length) {
      formState.value.recipients.splice(index, 1);
    }
  }

  async function discardChanges(): Promise<void> {
    const saved = savedFormState.value;
    if (!saved || editsBlocked.value) return;

    // A toggle may have reached the server even if the reply was lost.
    // Keep the warning and retry available until a read confirms the status.
    if (error.value && formState.value.enabled !== saved.enabled) {
      await wrap(async () => {
        const { record } = await IncomingConfigService.getConfigForDomain(unref(domainExtId), {
          timeout: 10_000,
        });
        resetForm(record);
        error.value = null;
      });
      return;
    }

    formState.value = cloneFormState(saved);
    error.value = null;
  }

  /** Update the enabled state in the form. */
  function updateEnabled(enabled: boolean): void {
    formState.value.enabled = enabled;
  }

  return {
    // State
    isLoading,
    isInitialized,
    isSaving,
    isDeleting,
    error,
    formState,
    savedFormState,
    needsReload,
    reloadReason,

    // Computed
    isConfigured,
    recipientCount,
    canAddMore,
    hasUnsavedChanges,
    maxRecipients,

    // Actions
    initialize,
    saveConfig,
    deleteConfig,
    addRecipient,
    removeRecipient,
    discardChanges,
    updateEnabled,
  };
}

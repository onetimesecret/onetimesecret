// src/shared/composables/useIncomingSecret.ts

import { navigationAttempt } from '@/router/navigationAttempts';
import { IncomingSecretPayload, IncomingSecretResponse } from '@/schemas/api/incoming';
import { AsyncHandlerOptions, createError, useAsyncHandler } from '@/shared/composables/useAsyncHandler';
import { reportedPassphraseIssue } from '@/shared/composables/usePassphraseRules';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useIncomingStore } from '@/shared/stores/incomingStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { openConfirmationPage } from '@/shared/utils/confirmationPage';
import { secretSize } from '@/shared/utils/secretSize';
import { incomingMemoHasMarkup, incomingMemoLength } from '@/shared/utils/incomingMemo';
import { refocus } from '@/shared/utils/refocus';
import axios from 'axios';
import { computed, getCurrentScope, onScopeDispose, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter } from 'vue-router';

interface IncomingSecretForm {
  memo: string;
  passphrase: string;
  secret: string;
  recipientId: string;
}

interface IncomingSecretOptions {
  /** Replaces the default after a submission: clear the form, open the confirmation page. */
  onSuccess?: (response: IncomingSecretResponse) => Promise<void> | void;
  /** Runs when a submitted secret is cleared from `form`, for a copy the view keeps itself. */
  onClear?: () => void;
  /**
   * Finds the field marked invalid. It gets the focus after a failed
   * submission when the control the sender used cannot have it back.
   */
  invalidField?: () => Element | null | undefined;
}

interface ValidationErrors {
  memo?: string;
  secret?: string;
  recipientId?: string;
  submission?: string;
}

type RejectedSetting = 'recipient' | 'passphrase' | 'expected_ttl';

function isSettingsRejection(field: unknown, key: unknown): field is RejectedSetting {
  return (
    (field === 'recipient' && key === 'api.incoming.errors.invalid_recipient') ||
    (field === 'expected_ttl' && key === 'api.incoming.errors.lifetime_changed') ||
    (field === 'passphrase' && key === 'api.secrets.errors.passphrase_required')
  );
}

/**
 * useIncomingSecret
 *
 * Orchestrates incoming secret creation workflow. Manages form state,
 * validation, and submission for incoming secrets feature.
 *
 * Responsibilities:
 * - Form state management
 * - Client-side validation
 * - API payload creation
 * - Form submission
 * - Response handling
 * - Navigation after success
 */
/* eslint-disable max-lines-per-function */
export function useIncomingSecret(options?: IncomingSecretOptions) {
  const scope = getCurrentScope();
  const incomingStore = useIncomingStore();
  const notifications = useNotificationsStore();
  const router = useRouter();
  const { t } = useI18n();

  const recipients = computed(() => incomingStore.recipients);
  const soleRecipient = computed(() =>
    recipients.value.length === 1 ? recipients.value[0] : undefined
  );

  // Form state
  const form = ref<IncomingSecretForm>({
    memo: '',
    passphrase: '',
    secret: '',
    recipientId: '',
  });

  const errors = ref<ValidationErrors>({});
  const isSubmitting = ref(false);
  const submission = ref({ number: 0, recipient: '' });

  // The last secret was submitted and its confirmation page did not open. The
  // form says so until the sender starts a new secret: the corner notice hides
  // after a few seconds, and an empty form would invite them to send it again.
  const justSubmitted = ref(false);
  let dismissSuccess: (() => void) | undefined;
  if (scope) onScopeDispose(() => dismissSuccess?.());
  const hasDraft = computed(() =>
    Boolean(form.value.secret || form.value.memo || form.value.passphrase)
  );
  watch(
    () => hasDraft.value || (!soleRecipient.value && !!form.value.recipientId),
    (started) => {
      if (!started) return;
      justSubmitted.value = false;
      dismissSuccess?.();
      dismissSuccess = undefined;
    }
  );

  // Computed
  const bootstrap = useBootstrapStore();
  const memoMaxLength = computed(() => incomingStore.memoMaxLength);
  const customDomain = computed(() => bootstrap.domain_strategy === 'custom');
  const memoLabel = computed(() =>
    customDomain.value ? incomingStore.config?.memo_label : undefined
  );
  const memoPrompt = computed(() =>
    customDomain.value ? incomingStore.config?.memo_prompt : undefined
  );
  // A domain owner can turn on the requirement after the sender opens the
  // form. A memo_required rejection is newer than the loaded settings, so it
  // applies until the settings are read again; they then say what is required.
  const requiredByServer = ref(false);
  watch(
    () => incomingStore.config,
    () => (requiredByServer.value = false)
  );
  const rejectedMemo = ref<{ value: string; message: string }>();
  const rejectedSetting = ref<RejectedSetting>();
  const settingsUnavailable = ref(false);
  const memoRequired = computed(
    () => customDomain.value && (requiredByServer.value || !!incomingStore.config?.memo_required)
  );
  const memoLength = computed(() =>
    customDomain.value ? incomingMemoLength(form.value.memo) : form.value.memo.length
  );
  const memoIssue = computed(() => {
    if (rejectedMemo.value?.value === form.value.memo) {
      return rejectedMemo.value.message;
    }
    // Checked before the blank and length checks, which count the text
    // without its markup: `<CASE-246>` counts as empty.
    if (incomingMemoHasMarkup(form.value.memo)) {
      return t('incoming.validation_reference_plain_text');
    }
    if (memoRequired.value && memoLength.value === 0) {
      return t('incoming.validation_reference_required');
    }
    if (memoLength.value > memoMaxLength.value && form.value.memo.trim()) {
      const max = memoMaxLength.value;
      return customDomain.value
        ? t('incoming.validation_reference_too_long', { max })
        : t('incoming.validation_memo_too_long', { max });
    }
    return undefined;
  });
  const secretMaxLength = computed(() => incomingStore.secretMaxLength);
  // A custom domain with no recipients cannot accept a submission. Apply
  // the same check here as on the branded homepage, including after discard.
  const isFeatureEnabled = computed(
    () =>
      incomingStore.isFeatureEnabled &&
      !incomingStore.isEntitlementBlocked &&
      (!customDomain.value || recipients.value.length > 0)
  );
  const recoveringDraft = computed(
    () =>
      !isFeatureEnabled.value &&
      (!!rejectedSetting.value || !!rejectedMemo.value) &&
      !!form.value.secret
  );
  const passphraseRequired = computed(
    () => incomingStore.config?.passphrase_input_required ?? false
  );
  const defaultTtl = computed(() => incomingStore.defaultTtl);
  // The server checks a required passphrase against the instance rules
  // (length, complexity); check the same rules here so the sender sees why
  // instead of a refused submit.
  const passphraseValid = computed(
    () =>
      !passphraseRequired.value ||
      !reportedPassphraseIssue(form.value.passphrase, {
        required: true,
        config: bootstrap.secret_options?.passphrase,
      })
  );
  // Dismiss only the rejection the sender just corrected. Other submission
  // errors still need to be visible after editing the form.
  watch([() => form.value.recipientId, passphraseValid], ([recipient, valid]) => {
    if (
      (rejectedSetting.value === 'recipient' && recipient) ||
      (rejectedSetting.value === 'passphrase' && valid)
    ) {
      errors.value.submission = undefined;
    }
  });
  const isFormValid = computed(() =>
    Boolean(
      !settingsUnavailable.value &&
      form.value.secret.trim() &&
      !secretSize(form.value.secret, secretMaxLength.value).overLimit &&
      form.value.recipientId &&
      passphraseValid.value &&
      !memoIssue.value
    )
  );

  // Two separate handlers because useAsyncHandler doesn't support per-call
  // option overrides. Consider adding wrap(operation, overrides?) signature
  // to useAsyncHandler if this pattern becomes common.

  // Config loading: no notifications, sets store error state
  const configHandlerOptions: AsyncHandlerOptions = {
    notify: false,
    setLoading: (loading) => (incomingStore.isLoading = loading),
    onError: (err) => {
      incomingStore.configError = err.message;
    },
  };

  const { wrap: wrapConfig } = useAsyncHandler(configHandlerOptions);

  // An earlier request can finish while a new draft or its confirmation is
  // open. Keep errors with their form and label results that outlive it.
  const submitHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => {
      const memoRefused = rejectedMemo.value?.value === form.value.memo;
      if (scope?.active === false) {
        const earlier = memoRefused || rejectedSetting.value
          ? t('incoming.previous_submission_rejected', submission.value)
          : t('incoming.previous_submission_unconfirmed', submission.value);
        notifications.enqueue(earlier, severity, 'top');
      } else if (!memoRefused) {
        // The memo field or draft recovery view already explains a rejected reference.
        errors.value.submission = message;
      }
    },
    setLoading: (loading) => (isSubmitting.value = loading),
  };

  const { wrap: wrapSubmit } = useAsyncHandler(submitHandlerOptions);

  // Validation
  const validateMemo = (): boolean => {
    errors.value.memo = memoIssue.value;
    return !memoIssue.value;
  };

  const validateSecret = (): boolean => {
    if (!form.value.secret.trim()) {
      errors.value.secret = t('incoming.validation_secret_required');
      return false;
    }

    errors.value.secret = undefined;
    return true;
  };

  const validateRecipient = (): boolean => {
    if (!form.value.recipientId) {
      errors.value.recipientId = t('incoming.validation_recipient_required');
      return false;
    }

    errors.value.recipientId = undefined;
    return true;
  };

  // Apply the default to an empty form, including after a settings refresh.
  // If a draft loses its recipient, the sender must confirm the replacement.
  watch(
    recipients,
    (available, previous) => {
      const { recipientId } = form.value;
      if (!hasDraft.value && (soleRecipient.value || previous?.length === 1)) {
        form.value.recipientId = soleRecipient.value?.digest ?? '';
        errors.value.recipientId = undefined;
      } else if (recipientId && !available.some((recipient) => recipient.digest === recipientId)) {
        form.value.recipientId = '';
        validateRecipient();
      }
    },
    { immediate: true }
  );

  const validateForm = (): boolean => {
    const memoValid = validateMemo();
    const secretValid = validateSecret();
    const recipientValid = validateRecipient();

    return memoValid && secretValid && recipientValid && isFormValid.value;
  };

  const clearValidation = () => {
    errors.value = {};
    rejectedMemo.value = undefined;
    // Clearing a draft cannot make settings the server rejected usable again.
    if (!settingsUnavailable.value) rejectedSetting.value = undefined;
  };

  /**
   * Creates API payload from form data
   */
  const createPayload = (): IncomingSecretPayload => ({
    memo: form.value.memo.trim() || '', // Empty string if no memo provided
    secret: form.value.secret,
    ...(customDomain.value && defaultTtl.value && { expected_ttl: defaultTtl.value }),
    ...(passphraseRequired.value && { passphrase: form.value.passphrase }),
    recipient: form.value.recipientId,
  });

  // Reads the domain's settings again for a form that is already open. The
  // store is called directly, without the loading and error states of
  // loadConfig below: a failed read must not replace the form, and what the
  // sender typed, with the config error state. The loaded settings stay in use.
  // Bound the wait while the controls are disabled and abort on timeout so
  // a late reply cannot replace the form once the sender resumes typing.
  const refreshSettings = () =>
    incomingStore.loadConfig({ timeout: 10_000 }).catch(() => undefined);

  // A failed read leaves the rejected settings in the store. Retry only the
  // read until the sender can see the current choices and requirements.
  const reloadRejectedSettings = async () => {
    if (scope?.active === false) return;
    const settings = await refreshSettings();
    // A successful retry must show a lifetime before the sender can confirm
    // it. Keep the prompt until they submit again or clear the draft.
    if (rejectedSetting.value === 'expected_ttl') {
      settingsUnavailable.value = !settings?.default_ttl;
      return;
    }
    settingsUnavailable.value = !settings;
    // The settings can be back to what the draft already meets. Nothing is
    // left to correct then, so no later edit would dismiss the rejection.
    if (!settingsUnavailable.value && form.value.recipientId && passphraseValid.value) {
      errors.value.submission = undefined;
    }
  };

  // Keep the localized message next to the rejected memo until it is corrected.
  const rejectMemo = async (message: string, key: unknown) => {
    // Mark the rejection before the store publishes any new settings. Both
    // pages decide whether to unmount this form as soon as the store changes.
    rejectedMemo.value = { value: form.value.memo, message };
    // A later visit shares the store. A read started by this old form would
    // supersede the new page's settings and could close it over a new draft.
    if (scope?.active !== false && key === 'api.incoming.errors.memo_required') {
      requiredByServer.value = true;
      // Read the settings again so the label, the prompt and the requirement
      // match what the server applies now. If the read fails, the rejection
      // alone keeps the memo required.
      await refreshSettings();
    }
    if (scope?.active !== false) errors.value.memo = message;
  };

  const handleSubmissionError = async (error: unknown): Promise<never> => {
    if (!customDomain.value || !axios.isAxiosError(error) || error.response?.status !== 422) {
      throw error;
    }
    const data = error.response.data;
    if (typeof data?.error !== 'string') throw error;
    if (data.field === 'memo') {
      await rejectMemo(data.error, data.error_key);
    } else if (isSettingsRejection(data.field, data.error_key)) {
      // Keep the draft mounted even if the new settings disable delivery.
      rejectedSetting.value = data.field;
      await reloadRejectedSettings();
    } else {
      throw error;
    }
    throw createError(data.error, 'human');
  };

  const clearForm = () => {
    form.value = {
      memo: '',
      passphrase: '',
      secret: '',
      recipientId: soleRecipient.value?.digest ?? '',
    };
    clearValidation();
  };

  /**
   * Opens the confirmation page of a submitted secret. `attempt` is
   * navigationAttempt(router) from before the request left. A sender who went
   * to another page meanwhile, or is on the way to one, stays there: the rule
   * useSecretConcealer applies. Without the confirmation page, for this reason
   * or because it did not open, a corner notice says that the secret was
   * submitted, and so does the form while the sender is still on it.
   */
  const openConfirmation = async (receiptKey: string, attempt: number | null) => {
    const stayed = attempt !== null && attempt === navigationAttempt(router);
    const page = { name: 'IncomingSuccess', params: { receiptKey } };
    if (stayed && (await openConfirmationPage(router, page))) return;
    // If a pending navigation is cancelled the form still needs its status.
    // If it completes, the labelled notice must survive the form's disposal.
    if (scope?.active !== false) justSubmitted.value = true;
    if (scope?.active === false || navigationAttempt(router) === null) {
      notifications.enqueue(t('incoming.previous_submission_accepted', submission.value), 'success', 'top');
      return;
    }
    dismissSuccess = notifications.show(t('incoming.submitted_title'), 'success', 'top');
  };

  const submit = async () => {
    errors.value.submission = undefined;
    const focused = document.activeElement;
    const result = await wrapSubmit(async () => {
      if (!isFeatureEnabled.value) {
        throw createError(t('incoming.validation_feature_disabled'), 'human');
      }

      if (!validateForm()) {
        throw createError(t('incoming.validation_form_errors'), 'human');
      }

      rejectedSetting.value = undefined;
      const payload = createPayload();
      // A later form can reload the recipient list before this reply arrives.
      const recipient = recipients.value.find((entry) => entry.digest === payload.recipient);
      submission.value = {
        number: incomingStore.nextSubmissionNumber(),
        recipient: recipient?.display_name.trim() || t('incoming.unnamed_recipient'),
      };
      const attempt = navigationAttempt(router);
      const response = await incomingStore
        .createIncomingSecret(payload)
        .catch(handleSubmissionError);

      if (options?.onSuccess) {
        await options.onSuccess(response);
      } else if (response.success && response.record?.receipt?.key) {
        // Cleared first, as in the creation forms: a sender who is still on
        // the form must not find a submitted secret there to send again.
        clearForm();
        options?.onClear?.();
        await openConfirmation(response.record.receipt.key, attempt);
      }

      return response;
    });

    // wrapSubmit has reported the failure and answers it with undefined. A
    // rejected memo can keep the submit button disabled, or be replaced by
    // the required one, so the focus then goes to the memo.
    if (result === undefined && scope?.active !== false) {
      await refocus(recoveringDraft.value ? null : focused, options?.invalidField);
    }
    return result;
  };

  /**
   * Resets form to initial state. On a custom domain it also reads the
   * domain's settings again, so a cleared form starts from the current ones.
   */
  const resetForm = () => {
    clearForm();
    if (settingsUnavailable.value) return reloadRejectedSettings();
    return customDomain.value ? refreshSettings() : undefined;
  };

  /**
   * Loads configuration from API
   * Errors are stored in incomingStore.configError for UI display
   */
  const loadConfig = () =>
    wrapConfig(async () => {
      await incomingStore.loadConfig();
    });

  return {
    // Form state
    form,
    errors,
    isSubmitting,
    submissionNumber: computed(() => submission.value.number),
    justSubmitted,
    recoveringDraft,
    settingsUnavailable,
    reloadRejectedSettings,
    discardDraft: clearForm,

    // Computed
    customDomain,
    memoLabel,
    memoPrompt,
    memoRequired,
    memoLength,
    memoMaxLength,
    secretMaxLength,
    isFeatureEnabled,
    recipients,
    soleRecipient,
    passphraseRequired,
    defaultTtl,
    isFormValid,

    // Validation
    validateMemo,
    validateSecret,
    validateRecipient,
    validateForm,
    clearValidation,

    // Operations
    submit,
    resetForm,
    loadConfig,
  };
}

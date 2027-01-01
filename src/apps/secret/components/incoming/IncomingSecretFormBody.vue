<!-- src/apps/secret/components/incoming/IncomingSecretFormBody.vue -->

<script setup lang="ts">
  /**
   * Incoming Secret Form Body
   *
   * The pure form for sending an incoming secret: recipient dropdown,
   * secret content, memo, and submit/reset actions. Extracted from the
   * /incoming route page (IncomingForm.vue) so the branded custom-domain
   * homepage can embed the same flow.
   *
   * Deliberately owns NO gating: callers decide whether the feature is
   * available (entitlement, enabled, recipients) and load the incoming
   * config before rendering this component. The route page keeps its
   * EmptyStates; the branded homepage degrades to its trust card.
   *
   * Optional branding props mirror SecretForm's contract so the embedded
   * form tracks the domain's brand color; without them the form renders
   * exactly as the /incoming route page always has.
   */
  import { useDurationFormat } from '@/shared/composables/useDurationFormat';
  import { useIncomingSecret } from '@/shared/composables/useIncomingSecret';
  import { usePassphraseRules } from '@/shared/composables/usePassphraseRules';
  import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
  import { refocus } from '@/shared/utils/refocus';
  import IncomingMemoInput from '@/apps/secret/components/incoming/IncomingMemoInput.vue';
  import IncomingRecipientDropdown from '@/apps/secret/components/incoming/IncomingRecipientDropdown.vue';
  import SecretContentInputArea from '@/apps/secret/components/form/SecretContentInputArea.vue';
  import { computed, ref } from 'vue';
  import { useI18n } from 'vue-i18n';

  interface Props {
    /** Brand color for the submit button (falls back to the brand classes). */
    primaryColor?: string;
  }

  const props = withDefaults(defineProps<Props>(), {
    primaryColor: '',
  });

  const { t } = useI18n();
  const { formatDuration } = useDurationFormat();
  // The content area keeps its own copy of the text, so clearing `form` does
  // not empty it.
  const secretContentRef = ref<InstanceType<typeof SecretContentInputArea> | null>(null);
  const clearSecretContent = () => secretContentRef.value?.clearTextarea();
  const formRef = ref<HTMLFormElement | null>(null);
  const draftRef = ref<HTMLTextAreaElement | null>(null);
  const retryRef = ref<HTMLButtonElement | null>(null);
  const confirmRef = ref<HTMLButtonElement | null>(null);
  const invalidField = () =>
    draftRef.value ?? retryRef.value ?? confirmRef.value ??
    formRef.value?.querySelector('[aria-invalid="true"], input:required:invalid');
  const {
    form,
    errors,
    isSubmitting,
    submissionNumber,
    justSubmitted,
    recoveringDraft,
    settingsUnavailable,
    reloadRejectedSettings,
    discardDraft,
    customDomain,
    memoLabel,
    memoPrompt,
    memoRequired,
    memoLength,
    memoMaxLength,
    secretMaxLength,
    passphraseRequired,
    defaultTtl,
    recipients,
    soleRecipient,
    isFormValid,
    validateMemo,
    validateSecret,
    validateRecipient,
    submit,
    resetForm,
  } = useIncomingSecret({
    onClear: clearSecretContent,
    invalidField,
  });

  // The host page needs only this flag. The draft stays in the form.
  defineExpose({ recoveringDraft });

  // Ask before the page unloads while secret content is unsubmitted (ADR-046
  // "Forced page load"). Registered only while there is content; a successful
  // submit clears the form before it navigates, which removes it.
  useUnsavedInputGuard(() => form.value.secret.trim().length > 0);

  // The same passphrase rules, hints and messages as the secret forms.
  const {
    errorText: passphraseError,
    minimumLengthHint,
    complexityHint,
    markInteracted: markPassphraseInteracted,
  } = usePassphraseRules(() => form.value.passphrase, { required: () => passphraseRequired.value });

  const handlePassphraseInput = (event: Event) => {
    markPassphraseInteracted((event.target as HTMLInputElement).value);
  };

  // The settings reply can remove this form. Wait for it before accepting
  // another draft, even though Clear Form empties the old one immediately.
  const refreshing = ref<'clear' | 'retry'>();
  const busy = computed(() => isSubmitting.value || !!refreshing.value);
  const canSubmit = computed(() => isFormValid.value && !busy.value);

  // Place required references first in both the visual and keyboard order.
  const memoProps = computed(() => ({
    customDomain: customDomain.value,
    label: memoLabel.value,
    placeholder: memoPrompt.value,
    required: memoRequired.value,
    charCount: memoLength.value,
    maxLength: memoMaxLength.value,
    modelValue: form.value.memo,
    error: errors.value.memo,
    disabled: busy.value,
  }));

  const handleMemoUpdate = (value: string) => {
    form.value.memo = value;
    validateMemo();
  };

  const handleRecipientBlur = () => {
    validateRecipient();
  };

  const confirmRecipient = () => {
    if (!soleRecipient.value || busy.value) return;
    form.value.recipientId = soleRecipient.value.digest;
    validateRecipient();
  };

  const handleSecretUpdate = (content: string) => {
    form.value.secret = content;
    if (errors.value.secret && content.trim()) {
      validateSecret();
    }
  };

  const handleSubmit = async () => {
    if (busy.value) return;
    await submit();
  };

  const handleRefresh = async (action: 'clear' | 'retry') => {
    if (busy.value) return;
    const focused = document.activeElement;
    const refresh = action === 'clear' ? resetForm() : reloadRejectedSettings();
    if (action === 'clear') clearSecretContent();
    if (!refresh) return;

    refreshing.value = action;
    try {
      await refresh;
    } finally {
      refreshing.value = undefined;
      // The retry button leaves the page after a successful read. With nothing
      // to correct, the message takes the focus.
      await refocus(focused, () => invalidField() ?? formRef.value?.querySelector('textarea'));
    }
  };
</script>

<template>
  <div class="overflow-hidden rounded-2xl bg-white shadow-lg dark:bg-slate-800">
    <!-- Exists from the first render: a status element is announced when its text changes -->
    <div
      role="status"
      data-testid="incoming-submitted-status">
      <p
        v-if="justSubmitted"
        class="border-b border-green-200 bg-green-50 px-8 py-4 text-sm font-medium text-green-800 sm:px-10 dark:border-green-800 dark:bg-green-900 dark:text-green-100">
        {{ t('incoming.submitted_title') }}
      </p>
    </div>

    <div
      v-if="recoveringDraft"
      class="space-y-4 p-6 sm:p-10">
      <p
        id="incoming-unsent"
        role="alert"
        class="font-medium text-gray-900 dark:text-white">
        {{ t('incoming.unsent_draft') }}
      </p>
      <textarea
        ref="draftRef"
        readonly
        dir="auto"
        rows="8"
        spellcheck="false"
        autocomplete="off"
        :value="form.secret"
        :aria-label="t('incoming.secret_content_label')"
        aria-describedby="incoming-unsent"
        class="block w-full rounded-lg border-gray-300 font-mono text-base text-gray-900 dark:border-gray-600 dark:bg-gray-900 dark:text-white"></textarea>
      <label v-if="form.memo" class="block text-sm font-medium">
        {{ memoLabel || t('incoming.memo_label') }}
        <input
          type="text"
          readonly
          dir="auto"
          autocomplete="off"
          :value="form.memo"
          aria-describedby="incoming-unsent"
          class="mt-1 w-full rounded-lg border-gray-300 dark:border-gray-600 dark:bg-gray-900" />
      </label>
      <button
        type="button"
        class="rounded-lg border border-gray-300 px-5 py-3 font-medium text-gray-800 hover:bg-gray-50 dark:border-gray-600 dark:text-white dark:hover:bg-gray-700"
        data-testid="incoming-discard-draft"
        @click="discardDraft">
        {{ t('incoming.discard_draft') }}
      </button>
    </div>

    <form
      v-else
      ref="formRef"
      @submit.prevent="handleSubmit"
      class="space-y-8 p-8 sm:p-10"
      data-testid="incoming-form">
      <div
        v-if="soleRecipient"
        class="mb-6 border-b border-gray-200 pb-5 text-[15px] font-medium dark:border-slate-600">
        <dl class="flex flex-wrap items-baseline gap-x-2.5 gap-y-1 text-gray-900 dark:text-white">
          <dt class="text-gray-600 dark:text-gray-300">
            {{ t('incoming.recipient_label') }}
          </dt>
          <dd
            id="incoming-recipient"
            class="min-w-0 text-[17px]/6 font-bold wrap-anywhere sm:text-lg/6">
            <bdi>{{ soleRecipient.display_name.trim() || t('incoming.unnamed_recipient') }}</bdi>
          </dd>
        </dl>
        <button
          v-if="!form.recipientId"
          ref="confirmRef"
          type="button"
          class="mt-2.5 text-brand-700 underline underline-offset-3 dark:text-brand-300"
          aria-describedby="incoming-recipient"
          :disabled="busy"
          data-testid="confirm-recipient"
          @click="confirmRecipient">
          {{ t('incoming.confirm_new_recipient') }}
        </button>
      </div>
      <IncomingRecipientDropdown
        v-else
        v-model="form.recipientId"
        :recipients="recipients"
        :error="errors.recipientId"
        :disabled="busy"
        @blur="handleRecipientBlur" />

      <IncomingMemoInput
        v-if="memoRequired"
        v-bind="memoProps"
        @update:model-value="handleMemoUpdate"
        @blur="validateMemo" />

      <div>
        <label
          for="secret-content"
          class="mb-2 block text-sm font-medium text-gray-700 dark:text-gray-300">
          {{ t('incoming.secret_content_label') }}
          <span
            v-if="errors.secret"
            class="text-red-500">
            *
          </span>
        </label>

        <SecretContentInputArea
          ref="secretContentRef"
          :initial-content="form.secret"
          :disabled="busy"
          :max-length="secretMaxLength"
          @update:content="handleSecretUpdate" />

        <span
          v-if="errors.secret"
          class="mt-1 block text-sm text-red-600 dark:text-red-400"
          data-testid="incoming-secret-error">
          {{ errors.secret }}
        </span>
      </div>

      <label v-if="passphraseRequired" class="block text-sm font-medium">
        {{ t('incoming.required_passphrase') }}
        <input
          v-model="form.passphrase"
          type="password"
          autocomplete="new-password"
          required
          data-testid="incoming-passphrase-input"
          :disabled="busy"
          :aria-invalid="passphraseError ? 'true' : undefined"
          aria-describedby="incoming-passphrase-hints"
          class="mt-1 block w-full rounded-md border-gray-300 dark:border-gray-600 dark:bg-gray-700"
          @input="handlePassphraseInput"
          @blur="markPassphraseInteracted()" />
        <span
          id="incoming-passphrase-hints"
          class="mt-1 block font-normal">
          <span
            v-if="minimumLengthHint"
            class="block"
            data-testid="incoming-passphrase-min-hint">{{ minimumLengthHint }}</span>
          <span
            v-if="complexityHint"
            class="block"
            data-testid="incoming-passphrase-complexity-hint">{{ complexityHint }}</span>
          <span class="block">{{ t('incoming.share_passphrase_separately') }}</span>
        </span>
        <span
          v-if="passphraseError"
          class="mt-1 block text-sm font-normal text-red-600 dark:text-red-400"
          role="alert"
          data-testid="incoming-passphrase-error">
          {{ passphraseError }}
        </span>
      </label>

      <IncomingMemoInput
        v-if="!memoRequired"
        v-bind="memoProps"
        @update:model-value="handleMemoUpdate"
        @blur="validateMemo" />

      <div v-if="settingsUnavailable" role="alert">
        {{ t('incoming.config_error_title') }}
        <button
          ref="retryRef"
          type="button"
          class="text-brand-700 underline underline-offset-3 dark:text-brand-300"
          :disabled="busy"
          data-testid="incoming-retry-settings"
          @click="handleRefresh('retry')">
          {{ refreshing === 'retry' ? t('incoming.loading_config') : t('incoming.retry_settings') }}
        </button>
      </div>
      <p
        v-else-if="errors.submission"
        role="alert"
        data-testid="incoming-submission-error"
        class="text-sm font-medium text-red-700 dark:text-red-300">
        {{ errors.submission }}
      </p>

      <!-- Action Buttons -->
      <p v-if="defaultTtl && !settingsUnavailable" class="text-sm text-gray-600 dark:text-gray-300">
        {{ t('incoming.expires_after_duration', { duration: formatDuration(defaultTtl) }) }}
      </p>
      <div
        class="flex flex-col gap-4 border-t border-gray-200 pt-8 dark:border-gray-700 sm:flex-row sm:items-center sm:justify-between">
        <button
          type="button"
          :disabled="busy"
          aria-live="polite"
          class="order-2 rounded-xl border-2 border-gray-300 bg-white px-6 py-3.5 text-base font-semibold text-gray-700 shadow-sm transition-all duration-200 hover:border-gray-400 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-slate-800 dark:text-gray-300 dark:hover:border-gray-500 dark:hover:bg-slate-700 sm:order-1"
          @click="handleRefresh('clear')"
          data-testid="incoming-form-reset">
          {{ refreshing === 'clear' ? t('incoming.loading_config') : t('incoming.reset_form') }}
        </button>

        <button
          type="submit"
          :disabled="!canSubmit"
          aria-live="polite"
          class="order-1 flex items-center justify-center gap-2 rounded-xl px-8 py-3.5 text-base font-semibold text-white shadow-md transition-all duration-300 sm:order-2"
          :class="
            canSubmit
              ? [
                'hover:scale-105 hover:shadow-lg active:scale-100',
                props.primaryColor ? '' : 'bg-brand-500 hover:bg-brand-600',
              ]
              : 'cursor-not-allowed bg-gray-400 opacity-60 dark:bg-gray-600'
          "
          :style="
            props.primaryColor && canSubmit
              ? { backgroundColor: props.primaryColor }
              : undefined
          "
          data-testid="incoming-form-submit">
          <svg
            class="size-5 text-white"
            fill="none"
            stroke="currentColor"
            stroke-width="2"
            viewBox="0 0 24 24"
            aria-hidden="true">
            <path
              stroke-linecap="round"
              stroke-linejoin="round"
              d="M3 8l7.89 5.26a2 2 0 002.22 0L21 8M5 19h14a2 2 0 002-2V7a2 2 0 00-2-2H5a2 2 0 00-2 2v10a2 2 0 002 2z" />
          </svg>
          {{ isSubmitting ? t('incoming.submitting') : t('incoming.submit_secret') }}
          <bdi v-if="isSubmitting && submissionNumber" dir="ltr">#{{ submissionNumber }}</bdi>
        </button>
      </div>
    </form>
  </div>
</template>

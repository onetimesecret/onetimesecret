<!-- src/apps/workspace/components/domains/DomainEmailConfigForm.vue -->

<script setup lang="ts">
/**
 * Domain Email Configuration Form
 *
 * Provides email provider selection and sender identity fields.
 * Mirrors the DomainSsoConfigForm pattern with provider-specific guidance,
 * auto PUT/PATCH selection, and delete support.
 */
import { useI18n } from 'vue-i18n';
import { computed, ref, watch } from 'vue';
import { z } from 'zod';
import OIcon from '@/shared/components/icons/OIcon.vue';
import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import type { EmailConfigFormState } from '@/shared/composables/useEmailConfig';
import type { TestEmailConfigResponse } from '@/schemas/api/domains/responses/test-email-config';

const emailSchema = z.string().email();

interface Props {
  formState: EmailConfigFormState;
  isConfigured: boolean;
  isSaving: boolean;
  needsSaveCheck?: boolean;
  isDeleting: boolean;
  isTesting: boolean;
  hasUnsavedChanges: boolean;
  provider?: string;
  testResult?: TestEmailConfigResponse | null;
  testError?: string;
  error?: string;
  displayDomain?: string;
  flexibleFromDomain?: boolean;
}

const props = defineProps<Props>();

const emit = defineEmits<{
  (e: 'update:formState', value: EmailConfigFormState): void;
  (e: 'save'): void;
  (e: 'retry-save-check'): void;
  (e: 'discard'): void;
  (e: 'delete'): void;
  (e: 'test'): void;
  /** Whether a save is currently possible — drives the header's Save button. */
  (e: 'can-save', value: boolean): void;
}>();

const { t } = useI18n();

// Local proxy for form state so we can emit updates
const localForm = computed({
  get: () => props.formState,
  set: (value: EmailConfigFormState) => emit('update:formState', value),
});

const updateField = <K extends keyof EmailConfigFormState>(
  key: K,
  value: EmailConfigFormState[K]
) => {
  emit('update:formState', { ...props.formState, [key]: value });
};

// Individual field models for v-model binding (handles autocomplete reliably)
const fromName = computed({
  get: () => props.formState.from_name,
  set: (value: string) => updateField('from_name', value),
});

const fromAddress = computed({
  get: () => props.formState.from_address,
  set: (value: string) => updateField('from_address', value),
});

const replyTo = computed({
  get: () => props.formState.reply_to,
  set: (value: string) => updateField('reply_to', value),
});

// Split input mode: local part editable, domain fixed to custom domain
const showSplitInput = computed(() =>
  !props.flexibleFromDomain && !!props.displayDomain
);

const fixedSuffix = computed(() => `@${props.displayDomain}`);
const matchesFixedDomain = (address: string) => {
  const at = address.indexOf('@');
  return at >= 0 && address.slice(at).toLowerCase() === fixedSuffix.value.toLowerCase();
};

// Keep the whole address editable until blur. While typing, a matching domain
// can still be the start of a longer one (example.com.au).
const editingFullAddress = ref(false);
const showSuffix = computed(() =>
  !editingFullAddress.value && (!fromAddress.value || matchesFixedDomain(fromAddress.value))
);
const splitAddress = computed({
  get: () => showSuffix.value ? fromAddress.value.split('@')[0] : fromAddress.value,
  set: (value: string) => {
    editingFullAddress.value = value.includes('@');
    if (!editingFullAddress.value) {
      fromAddress.value = value ? `${value}${fixedSuffix.value}` : '';
      return;
    }
    const address = value.trim();
    fromAddress.value = matchesFixedDomain(address)
      ? `${address.split('@')[0]}${fixedSuffix.value}`
      : value;
  },
});

// Validate the same address that saveConfig will send.
const validFromAddress = computed(() => {
  const address = fromAddress.value.trim();
  return (
    emailSchema.safeParse(address).success && (!showSplitInput.value || matchesFixedDomain(address))
  );
});
const showAddressError = computed(() => !!fromAddress.value && !validFromAddress.value);

const addressDescription = computed(() => {
  if (showAddressError.value) return 'email-from-error';
  return showSuffix.value ? 'email-from-suffix' : undefined;
});

const isFormValid = computed(() => {
  if (!localForm.value.from_name.trim() || !validFromAddress.value) return false;

  // reply_to is optional but must be valid if provided
  if (localForm.value.reply_to.trim() && !emailSchema.safeParse(localForm.value.reply_to.trim()).success) {
    return false;
  }

  return true;
});

// Delete confirmation
const showDeleteConfirm = ref(false);

// The header Update button and form submission must agree during removal.
const actionsDisabled = computed(() => props.isSaving || props.isDeleting || props.needsSaveCheck);
const canSave = computed(
  () => isFormValid.value && props.hasUnsavedChanges && !showDeleteConfirm.value && !actionsDisabled.value
);
watch(canSave, (value) => emit('can-save', value), { immediate: true });

const handleSave = () => {
  if (!canSave.value) return;
  emit('save');
};

const handleDelete = () => {
  if (!showDeleteConfirm.value || actionsDisabled.value) return;
  emit('delete');
  showDeleteConfirm.value = false;
};

const handleTestEmail = () => {
  if (!canTestEmail.value) return;
  emit('test');
};

/** Test email requires a saved config but not form validity or unsaved changes. */
const canTestEmail = computed(() =>
  props.isConfigured && !props.isTesting && !actionsDisabled.value
);

const providerDisplayName = computed(() => {
  // Parity-checked against the Ruby ProviderRegistry
  // (lib/onetime/mail/provider_registry.rb): keys must equal
  // provisioning_providers + 'inherit', labels must match descriptor labels.
  // See spec/unit/onetime/mail/frontend_provider_parity_spec.rb.
  const map: Record<string, string> = {
    ses: 'Amazon SES',
    sendgrid: 'SendGrid',
    lettermint: 'Lettermint',
    smtp2go: 'SMTP2GO',
    inherit: '',
  };
  return props.provider ? (map[props.provider] ?? '') : '';
});
</script>

<template>
  <form
    @submit.prevent="handleSave"
    class="space-y-6">
    <!-- Alerts -->
    <div
      v-if="needsSaveCheck"
      class="rounded-md bg-amber-50 p-4 text-sm text-amber-900
        dark:bg-amber-900/30 dark:text-amber-100">
      <p id="sender-save-status" role="alert">
        {{ t('web.domains.email.save_unconfirmed') }}
      </p>
      <button
        type="button"
        aria-describedby="sender-save-status"
        :disabled="isSaving"
        class="mt-2 font-semibold underline disabled:opacity-50"
        @click="emit('retry-save-check')">
        {{ t('web.domains.email.check_saved_settings') }}
      </button>
    </div>
    <BasicFormAlerts
      v-else-if="error"
      :error="error" />

    <!-- Form Fields Container -->
    <div>
      <!-- From Name -->
      <div>
        <label
          for="email-from-name"
          class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {{ t('web.domains.email.from_name_label') }}
          <span class="text-red-500" aria-hidden="true">*</span>
        </label>
        <input
          id="email-from-name"
          v-model="fromName"
          :disabled="isDeleting"
          type="text"
          required
          maxlength="100"
          :placeholder="t('web.domains.email.from_name_placeholder')"
          class="mt-1 block w-full rounded-md border-gray-300 shadow-sm focus:border-brand-500 focus:ring-brand-500 disabled:cursor-not-allowed disabled:bg-gray-100 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400 dark:disabled:bg-gray-800 sm:text-sm" />
      </div>

      <!-- From Address -->
      <div class="mt-6">
        <label
          for="email-from-address"
          class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {{ t('web.domains.email.from_address_label') }}
          <span class="text-red-500" aria-hidden="true">*</span>
        </label>

        <!-- Split input: local part + fixed domain -->
        <div v-if="showSplitInput" class="mt-1 flex">
          <input
            id="email-from-address"
            :value="splitAddress"
            :disabled="isDeleting"
            :aria-invalid="showAddressError || undefined"
            :aria-describedby="addressDescription"
            :class="showSuffix ? 'rounded-l-md' : 'rounded-md'"
            type="text"
            required
            autocomplete="off"
            :placeholder="t('web.domains.email.from_address_local_placeholder')"
            class="block w-full min-w-0 flex-1 border-gray-300 shadow-sm
              focus:border-brand-500 focus:ring-brand-500 disabled:cursor-not-allowed disabled:bg-gray-100 sm:text-sm
              dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400 dark:disabled:bg-gray-800"
            @input="splitAddress = ($event.target as HTMLInputElement).value"
            @blur="editingFullAddress = false" />
          <span
            v-if="showSuffix"
            id="email-from-suffix"
            class="inline-flex items-center rounded-r-md border border-l-0 border-gray-300 bg-gray-50 px-3 text-sm text-gray-500 dark:border-gray-600 dark:bg-gray-600 dark:text-gray-300">
            {{ fixedSuffix }}
          </span>
        </div>

        <!-- Full email input (flexible mode) -->
        <input
          v-else
          id="email-from-address"
          :value="fromAddress"
          :disabled="isDeleting"
          type="email"
          required
          autocomplete="off"
          :placeholder="t('web.domains.email.from_address_placeholder')"
          class="mt-1 block w-full rounded-md border-gray-300 shadow-sm focus:border-brand-500 focus:ring-brand-500 disabled:cursor-not-allowed disabled:bg-gray-100 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400 dark:disabled:bg-gray-800 sm:text-sm"
          @input="fromAddress = ($event.target as HTMLInputElement).value" />
        <p
          v-if="showSplitInput && showAddressError"
          id="email-from-error"
          role="status"
          class="mt-1 text-sm wrap-break-word text-red-600 dark:text-red-400">
          {{ t('web.domains.email.from_address_domain_hint', { suffix: fixedSuffix }) }}
        </p>
      </div>

      <!-- Reply-To Address -->
      <div class="mt-6">
        <label
          for="email-reply-to"
          class="block text-sm font-medium text-gray-700 dark:text-gray-300">
          {{ t('web.domains.email.reply_to_label') }}
        </label>
        <input
          id="email-reply-to"
          :value="replyTo"
          :disabled="isDeleting"
          type="email"
          autocomplete="off"
          :placeholder="t('web.domains.email.reply_to_placeholder')"
          class="mt-1 block w-full rounded-md border-gray-300 shadow-sm focus:border-brand-500 focus:ring-brand-500 disabled:cursor-not-allowed disabled:bg-gray-100 dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400 dark:disabled:bg-gray-800 sm:text-sm"
          @input="replyTo = ($event.target as HTMLInputElement).value" />
      </div>
    </div>

    <!-- Test Email -->
    <div class="rounded-lg border border-gray-200 bg-gray-50 p-4 dark:border-gray-700 dark:bg-gray-700/50">
      <div class="flex items-start justify-between">
        <div class="flex-1">
          <h4 class="text-sm font-medium text-gray-900 dark:text-white">
            {{ t('web.domains.email.test_email_title') }}
          </h4>
          <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
            {{ t('web.domains.email.test_email_hint') }}
          </p>
        </div>
        <button
          type="button"
          @click="handleTestEmail"
          :disabled="!canTestEmail"
          class="ml-4 inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-600 dark:text-gray-100 dark:ring-gray-500 dark:hover:bg-gray-500">
          <OIcon
            v-if="isTesting"
            collection="heroicons"
            name="arrow-path"
            class="size-4 animate-spin motion-reduce:animate-none"
            aria-hidden="true" />
          <OIcon
            v-else
            collection="heroicons"
            name="paper-airplane"
            class="size-4"
            aria-hidden="true" />
          {{ isTesting ? t('web.COMMON.processing') : t('web.domains.email.send_test') }}
        </button>
      </div>

      <!-- Test Result -->
      <div v-if="testResult || testError" class="mt-4">
        <!-- Success -->
        <div
          v-if="testResult?.success"
          role="status"
          aria-live="polite"
          class="rounded-md bg-green-50 p-4 dark:bg-green-900/20">
          <div class="flex">
            <OIcon
              collection="heroicons"
              name="check-circle-solid"
              class="size-5 text-green-400"
              aria-hidden="true" />
            <div class="ml-3">
              <h5 class="text-sm font-medium text-green-800 dark:text-green-200">
                {{ testResult.message }}
              </h5>
              <p v-if="testResult.details?.sent_to" class="mt-1 text-sm text-green-700 dark:text-green-300">
                {{ t('web.domains.email.test_email_sent_to', { email: testResult.details.sent_to }) }}
              </p>
            </div>
          </div>
        </div>

        <!-- Failure -->
        <div
          v-else-if="testResult && !testResult.success"
          role="alert"
          aria-live="assertive"
          class="rounded-md bg-red-50 p-4 dark:bg-red-900/20">
          <div class="flex">
            <OIcon
              collection="heroicons"
              name="x-circle-solid"
              class="size-5 text-red-400"
              aria-hidden="true" />
            <div class="ml-3">
              <h5 class="text-sm font-medium text-red-800 dark:text-red-200">
                {{ testResult.message }}
              </h5>
              <p v-if="testResult.details?.description" class="mt-2 text-sm text-red-700 dark:text-red-300">
                {{ testResult.details.description }}
              </p>
            </div>
          </div>
        </div>

        <!-- Error (exception) -->
        <div
          v-else-if="testError"
          class="rounded-md bg-red-50 p-4 dark:bg-red-900/20">
          <div class="flex">
            <OIcon
              collection="heroicons"
              name="exclamation-triangle-solid"
              class="size-5 text-red-400"
              aria-hidden="true" />
            <div class="ml-3">
              <p class="text-sm font-medium text-red-800 dark:text-red-200">
                {{ testError }}
              </p>
            </div>
          </div>
        </div>
      </div>
    </div>

    <!-- Enabled Toggle -->
    <div class="flex items-center justify-between rounded-lg border border-gray-200 bg-gray-50 p-4 dark:border-gray-700 dark:bg-gray-700/50">
      <div>
        <label
          for="email-enabled"
          class="text-sm font-medium text-gray-900 dark:text-white">
          {{ t('web.domains.enabled') }}
        </label>
        <p
          id="email-enabled-hint"
          class="mt-1 text-sm text-gray-500 dark:text-gray-400">
          {{ t('web.domains.email.config_description') }}
        </p>
      </div>
      <button
        id="email-enabled"
        type="button"
        role="switch"
        :disabled="isDeleting"
        :aria-checked="localForm.enabled"
        aria-describedby="email-enabled-hint"
        @click="updateField('enabled', !localForm.enabled)"
        :class="[
          'relative inline-flex h-6 w-11 flex-shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors duration-200 ease-in-out focus:outline-none focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 disabled:cursor-not-allowed disabled:opacity-50 dark:focus:ring-offset-gray-800',
          localForm.enabled ? 'bg-brand-600' : 'bg-gray-200 dark:bg-gray-600',
        ]">
        <span class="sr-only">{{ t('web.domains.enabled') }}</span>
        <span
          :class="[
            'pointer-events-none relative inline-block size-5 transform rounded-full bg-white shadow ring-0 transition duration-200 ease-in-out',
            localForm.enabled ? 'translate-x-5' : 'translate-x-0',
          ]">
          <span
            :class="[
              'absolute inset-0 flex h-full w-full items-center justify-center transition-opacity',
              localForm.enabled ? 'opacity-0 duration-100 ease-out' : 'opacity-100 duration-200 ease-in',
            ]"
            aria-hidden="true">
            <OIcon
              collection="heroicons"
              name="x-mark"
              class="size-3 text-gray-400" />
          </span>
          <span
            :class="[
              'absolute inset-0 flex h-full w-full items-center justify-center transition-opacity',
              localForm.enabled ? 'opacity-100 duration-200 ease-in' : 'opacity-0 duration-100 ease-out',
            ]"
            aria-hidden="true">
            <OIcon
              collection="heroicons"
              name="check"
              class="size-3 text-brand-600" />
          </span>
        </span>
      </button>
    </div>

    <!-- Provider indicator -->
    <p
      v-if="providerDisplayName"
      class="text-center text-xs text-gray-400 dark:text-gray-500">
      {{ t('web.domains.email.delivered_via', { provider: providerDisplayName }) }}
    </p>

    <!-- Secondary actions: Delete + Discard. The primary Save ("Update") lives
         in the page header (opt-in DomainHeader affordance); this row only
         appears when there's a saved config to delete or an edit to discard. -->
    <div
      v-if="isConfigured || hasUnsavedChanges || showDeleteConfirm"
      class="flex items-center gap-3 border-t border-gray-200 pt-6 dark:border-gray-700">
      <!-- Delete button (only when editing existing config) -->
      <template v-if="isConfigured && !showDeleteConfirm">
        <button
          type="button"
          @click="showDeleteConfirm = true"
          :disabled="actionsDisabled"
          class="inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-red-600 shadow-sm ring-1 ring-inset ring-red-300 hover:bg-red-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-red-400 dark:ring-red-700 dark:hover:bg-red-900/20">
          <OIcon
            collection="heroicons"
            name="trash"
            class="size-4"
            aria-hidden="true" />
          {{ isDeleting ? t('web.COMMON.processing') : t('web.COMMON.remove') }}
        </button>
      </template>

      <!-- Delete confirmation -->
      <div v-if="showDeleteConfirm" class="flex items-center gap-2">
        <span class="text-sm text-gray-600 dark:text-gray-400">
          {{ t('web.domains.are_you_sure_you_want_to_remove_this_domain') }}
        </span>
        <button
          type="button"
          @click="handleDelete"
          :disabled="actionsDisabled"
          class="inline-flex items-center rounded-md bg-red-600 px-3 py-1.5 text-sm font-semibold text-white shadow-sm hover:bg-red-500 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-red-500 dark:hover:bg-red-400">
          {{ t('web.COMMON.yes_delete') }}
        </button>
        <button
          type="button"
          @click="showDeleteConfirm = false"
          :disabled="isDeleting"
          class="inline-flex items-center rounded-md bg-white px-3 py-1.5 text-sm font-semibold text-gray-700 shadow-sm ring-1 ring-inset ring-gray-300 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-200 dark:ring-gray-600 dark:hover:bg-gray-600">
          {{ t('web.COMMON.word_cancel') }}
        </button>
      </div>

      <!-- Discard button -->
      <button
        v-if="hasUnsavedChanges && !showDeleteConfirm"
        type="button"
        @click="emit('discard')"
        :disabled="actionsDisabled"
        class="inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-700 shadow-sm ring-1 ring-inset ring-gray-300 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-200 dark:ring-gray-600 dark:hover:bg-gray-600">
        {{ t('web.domains.email.discard_changes') }}
      </button>
    </div>
  </form>

  <!-- Live region for status announcements -->
  <div
    aria-live="polite"
    aria-atomic="true"
    class="sr-only">
    <span v-if="error">{{ error }}</span>
  </div>
</template>

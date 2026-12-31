<!-- src/apps/workspace/components/domains/DomainIncomingConfigForm.vue -->

<script setup lang="ts">
/**
 * Domain Incoming Secrets Configuration Form
 *
 * The composable owns the editable list and the last server snapshot.
 * Show both when an immediate recipient edit is still unconfirmed.
 */
import { useI18n } from 'vue-i18n';
import { computed, ref, watch } from 'vue';
import { z } from 'zod';
import OIcon from '@/shared/components/icons/OIcon.vue';
import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import { incomingMemoLength } from '@/shared/utils/incomingMemo';
import { MEMO_LABEL_LIMIT, MEMO_PROMPT_LIMIT } from '@/schemas/shapes/domains/incoming-config';
import { hasIncomingSettings, recipientsEqual, type IncomingConfigFormState } from '@/shared/composables/useIncomingConfig';
import { useInheritedPassphraseRequirement } from '@/shared/composables/useInheritedPassphraseRequirement';

const emailSchema = z.string().email();

interface Props {
  formState: IncomingConfigFormState;
  savedFormState: IncomingConfigFormState | null;
  isLoading?: boolean;
  isSaving?: boolean;
  isDeleting?: boolean;
  needsReload?: boolean;
  hasUnsavedChanges?: boolean;
  maxRecipients?: number;
  error?: string;
  /** The organization that owns the domain, whose sharing controls apply above this form. */
  orgid?: string;
  /** Whether the domain's brand settings require a passphrase for every secret on it. */
  domainPassphraseRequired?: boolean;
}

const props = withDefaults(defineProps<Props>(), {
  isLoading: false,
  isSaving: false,
  isDeleting: false,
  hasUnsavedChanges: false,
  maxRecipients: 20,
  savedFormState: null,
});

const emit = defineEmits<{
  (e: 'update:enabled', value: boolean): void;
  (e: 'update:passphraseRequired', value: boolean): void;
  (e: 'update:maxTtl', value: number | null): void;
  (e: 'update:memoLabel', value: string): void;
  (e: 'update:memoPrompt', value: string): void;
  (e: 'update:memoRequired', value: boolean): void;
  (e: 'save'): void;
  (e: 'delete'): void;
  (e: 'discard'): void;
  (e: 'addRecipient', email: string, name?: string): void;
  (e: 'removeRecipient', index: number): void;
}>();

const { t } = useI18n();

// The installation, the owning organization or the domain's brand settings
// can already require a passphrase. The incoming config's stored value is
// left as it is; only its display is locked.
const inheritedPassphrase = useInheritedPassphraseRequirement(
  () => props.orgid,
  () => props.domainPassphraseRequired
);

const inheritedPassphraseHint = computed(() => {
  switch (inheritedPassphrase.value) {
    case 'instance':
      return t('web.domains.incoming.passphrase_required_by_instance');
    case 'organization':
      return t('web.domains.incoming.passphrase_required_by_organization');
    case 'domain':
      return t('web.domains.incoming.passphrase_required_by_domain');
    default:
      return '';
  }
});

// ---------------------------------------------------------------------------
// Local state for the add-recipient row
// ---------------------------------------------------------------------------

const newEmail = ref('');
const newName = ref('');
const emailError = ref<string | null>(null);
const hasRecipientDraft = computed(() => !!(newEmail.value.trim() || newName.value.trim()));

defineExpose({ hasRecipientDraft });

// ---------------------------------------------------------------------------
// Computed
// ---------------------------------------------------------------------------

const isEnabled = computed(() => props.formState.enabled);

const recipientCount = computed(() => props.formState.recipients.length);

// A successful switch clears the previous error without saving recipient edits.
const recipientsDiffer = computed(() =>
  !!props.savedFormState && !recipientsEqual(props.formState.recipients, props.savedFormState.recipients)
);
const showRecipientWarning = computed(() => recipientsDiffer.value && !props.isSaving && !props.needsReload);

const canAddMore = computed(() => recipientCount.value < props.maxRecipients);

const isAddFormValid = computed(() => {
  const email = newEmail.value.trim();
  if (!email) return false;
  return emailSchema.safeParse(email).success;
});

const hasAnyRecipients = computed(() => recipientCount.value > 0);

const canDelete = computed(() => hasIncomingSettings(props.savedFormState));

const memoFields = computed(() => [
  {
    id: 'incoming-memo-label',
    label: t('web.domains.incoming.memo_label'),
    value: props.formState.memo_label,
    limit: MEMO_LABEL_LIMIT,
    update: (value: string) => emit('update:memoLabel', value),
  },
  {
    id: 'incoming-memo-prompt',
    label: t('web.domains.incoming.memo_prompt'),
    value: props.formState.memo_prompt,
    limit: MEMO_PROMPT_LIMIT,
    update: (value: string) => emit('update:memoPrompt', value),
  },
].map((field) => ({ ...field, count: incomingMemoLength(field.value) })));

const memoTooLong = computed(() => memoFields.value.some((field) => field.count > field.limit));

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

function validateEmail(email: string): string | null {
  const trimmed = email.trim();

  if (!trimmed) {
    return t('web.domains.incoming.validation_email_required');
  }

  if (!emailSchema.safeParse(trimmed).success) {
    return t('web.domains.incoming.validation_invalid_email');
  }

  const normalizedEmail = trimmed.toLowerCase();
  const isDuplicate = props.formState.recipients.some(
    (r) => r.email.toLowerCase() === normalizedEmail,
  );

  if (isDuplicate) {
    return t('web.domains.incoming.validation_duplicate_email');
  }

  return null;
}

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

function handleAddRecipient(): void {
  if (props.isSaving || props.isDeleting) return;
  const email = newEmail.value.trim();
  const name = newName.value.trim() || undefined;

  const validationError = validateEmail(email);
  if (validationError) {
    emailError.value = validationError;
    return;
  }

  if (!canAddMore.value) {
    emailError.value = t('web.domains.incoming.validation_max_recipients', {
      max: props.maxRecipients,
    });
    return;
  }

  emit('addRecipient', email, name);

  newEmail.value = '';
  newName.value = '';
  emailError.value = null;
}

function handleRemoveRecipient(index: number): void {
  emit('removeRecipient', index);
}

const maxTtlInput = ref<HTMLInputElement | null>(null);
const invalidMaxTtl = ref<{ value: string; message: string } | null>(null);

function handleSave(): void {
  if (!props.hasUnsavedChanges || props.isSaving || props.isDeleting || memoTooLong.value) return;
  if (!maxTtlInput.value?.reportValidity() || invalidMaxTtl.value) return;
  emit('save');
}

function resetMaxTtlDraft(): void {
  // An incomplete number like "1e" already reads as ''. Vue can skip
  // writing the saved blank, leaving the browser in the badInput state.
  const input = maxTtlInput.value;
  if (input?.validity.badInput) input.value = '';
  invalidMaxTtl.value = null;
}

function handleDiscard(): void {
  resetMaxTtlDraft();
  emit('discard');
}

function handleEmailInput(event: Event): void {
  const target = event.target as HTMLInputElement;
  newEmail.value = target.value;
  if (emailError.value) {
    emailError.value = null;
  }
}

const showDeleteConfirm = ref(false);

// A save or refresh replaces the snapshot that the owner was reviewing.
watch(() => props.savedFormState, () => {
  showDeleteConfirm.value = false;
});

function handleDelete(): void {
  emit('delete');
  showDeleteConfirm.value = false;
}

function handleToggleEnabled(): void {
  emit('update:enabled', !props.formState.enabled);
}

// Keep the draft if deletion failed or an unrelated immediate action succeeded.
watch(() => props.isDeleting, (deleting) => {
  if (!deleting && !canDelete.value) resetMaxTtlDraft();
});

function showMaxTtlError(): void {
  if (invalidMaxTtl.value && maxTtlInput.value) {
    invalidMaxTtl.value.message = maxTtlInput.value.validationMessage;
  }
}

function updateMaxTtl(event: Event): void {
  const input = event.target as HTMLInputElement;
  // Keep an invalid draft across re-renders without treating an incomplete
  // number (whose DOM value is empty) as an intentional clear.
  if (!input.validity.valid) {
    invalidMaxTtl.value = { value: input.value, message: '' };
    return;
  }
  invalidMaxTtl.value = null;
  emit('update:maxTtl', input.value === '' ? null : input.valueAsNumber);
}
</script>

<template>
  <form
    novalidate
    @submit.prevent="handleSave"
    class="space-y-6">
    <!-- Alerts -->
    <BasicFormAlerts
      v-if="error"
      :error="error" />

    <p
      v-if="error && savedFormState && formState.enabled !== savedFormState.enabled"
      role="alert"
      class="text-sm text-red-700 dark:text-red-300">
      {{ t('web.domains.incoming.toggle_unconfirmed') }}
    </p>

    <!-- Disabled State Banner (hidden when error present to avoid contradictory messages) -->
    <div
      v-else-if="!error && !isEnabled"
      class="flex items-start gap-3 rounded-md bg-blue-50 px-4 py-3 dark:bg-blue-900/20">
      <OIcon
        collection="heroicons"
        name="information-circle"
        class="mt-0.5 size-5 flex-shrink-0 text-blue-500 dark:text-blue-400"
        aria-hidden="true" />
      <p class="flex-1 text-sm text-blue-700 dark:text-blue-300">
        {{ t('web.domains.incoming.disabled_notice') }}
      </p>
    </div>

    <div class="flex items-center justify-between rounded-lg border border-gray-200 bg-gray-50 p-4 dark:border-gray-700 dark:bg-gray-700/50">
      <div>
        <label
          for="incoming-enabled"
          class="text-sm font-medium text-gray-900 dark:text-white">
          {{ t('web.domains.enabled') }}
        </label>
        <p
          id="incoming-enabled-hint"
          class="mt-1 text-sm text-gray-500 dark:text-gray-400">
          {{ t('web.domains.incoming.enabled_hint') }}
        </p>
      </div>
      <button
        id="incoming-enabled"
        type="button"
        role="switch"
        :disabled="isSaving || isDeleting"
        :aria-checked="isEnabled"
        :aria-describedby="showRecipientWarning ? 'incoming-enabled-hint incoming-recipient-warning' : 'incoming-enabled-hint'"
        @click="handleToggleEnabled"
        :class="[
          'relative inline-flex h-6 w-11 flex-shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors duration-200 ease-in-out focus:outline-none focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 dark:focus:ring-offset-gray-800',
          isEnabled ? 'bg-brand-600' : 'bg-gray-200 dark:bg-gray-600',
        ]">
        <span class="sr-only">{{ t('web.domains.enabled') }}</span>
        <span
          :class="[
            'pointer-events-none relative inline-block size-5 transform rounded-full bg-white shadow ring-0 transition duration-200 ease-in-out',
            isEnabled ? 'translate-x-5' : 'translate-x-0',
          ]">
          <span
            :class="[
              'absolute inset-0 flex h-full w-full items-center justify-center transition-opacity',
              isEnabled ? 'opacity-0 duration-100 ease-out' : 'opacity-100 duration-200 ease-in',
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
              isEnabled ? 'opacity-100 duration-200 ease-in' : 'opacity-0 duration-100 ease-out',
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

    <!-- Form Container -->
    <div class="space-y-4">
      <!-- Recipients Section Header -->
      <div>
        <h3 class="text-base font-semibold text-gray-900 dark:text-white">
          {{ t('web.domains.incoming.recipients_title') }}
        </h3>
        <p
          class="mt-1 text-sm text-gray-500 dark:text-gray-400"
          data-testid="incoming-recipients-description">
          {{ t('web.domains.incoming.recipients_description') }}
        </p>
      </div>

      <div
        v-if="showRecipientWarning && savedFormState"
        data-testid="incoming-confirmed-recipients"
        class="space-y-2 rounded-md bg-amber-50 px-4 py-3 text-sm text-amber-900
               dark:bg-amber-900/20 dark:text-amber-200">
        <p id="incoming-recipient-warning" role="alert">
          {{ t('web.domains.incoming.recipients_unconfirmed', {
            save: t('web.domains.incoming.save_changes'),
            discard: t('web.domains.incoming.discard_changes'),
          }) }}
        </p>
        <h4 class="font-medium">
          {{ t('web.domains.incoming.last_confirmed_recipients') }}
          <span>({{ savedFormState.recipients.length }})</span>
        </h4>
        <ul v-if="savedFormState.recipients.length" class="space-y-1">
          <li
            v-for="recipient in savedFormState.recipients"
            :key="recipient.email"
            class="wrap-break-word">
            <span class="font-medium">{{ recipient.name }}</span>
            {{ recipient.email }}
          </li>
        </ul>
      </div>

      <!-- Only the proposed list is editable. Keep its indices for Remove. -->
      <div
        v-if="hasAnyRecipients || recipientsDiffer"
        class="space-y-2">
        <h4
          class="text-sm font-medium text-gray-700 dark:text-gray-300"
          data-testid="incoming-recipients-list-heading">
          {{ recipientsDiffer
            ? t('web.domains.incoming.proposed_recipients')
            : t('web.domains.incoming.recipients_list_heading') }}
          <span class="ml-1 text-gray-500 dark:text-gray-400">
            ({{ recipientCount }})
          </span>
        </h4>
        <ul
          v-if="hasAnyRecipients"
          class="divide-y divide-gray-200 rounded-md border border-gray-200
                 dark:divide-gray-700 dark:border-gray-700">
          <li
            v-for="(recipient, index) in formState.recipients"
            :key="`recipient-${index}-${recipient.email}`"
            class="flex items-center justify-between gap-2 px-4 py-3">
            <div class="flex min-w-0 items-center gap-3">
              <div
                class="flex size-8 shrink-0 items-center justify-center rounded-full
                       bg-brand-100 dark:bg-brand-900/30">
                <OIcon
                  collection="heroicons"
                  name="user"
                  class="size-4 text-brand-600 dark:text-brand-400"
                  aria-hidden="true" />
              </div>
              <div class="min-w-0 wrap-anywhere">
                <p class="text-sm font-medium text-gray-900 dark:text-white">
                  {{ recipient.name || t('web.domains.incoming.name_placeholder') }}
                </p>
                <p
                  :id="`incoming-recipient-email-${index}`"
                  class="text-xs text-gray-500 dark:text-gray-400">
                  {{ recipient.email }}
                </p>
              </div>
            </div>
            <button
              type="button"
              @click="handleRemoveRecipient(index)"
              :disabled="isSaving || isDeleting"
              class="inline-flex shrink-0 items-center gap-1 rounded px-2 py-1 text-sm
                     text-red-600 hover:bg-red-50 focus-visible:outline-2
                     focus-visible:outline-offset-2 focus-visible:outline-red-600
                     disabled:cursor-not-allowed disabled:opacity-50 dark:text-red-400
                     dark:hover:bg-red-900/20"
              :aria-labelledby="`incoming-remove-${index} incoming-recipient-email-${index}`">
              <OIcon
                collection="heroicons"
                name="x-mark"
                class="size-4"
                aria-hidden="true" />
              <span
                :id="`incoming-remove-${index}`"
                class="sr-only sm:not-sr-only">
                {{ t('web.domains.incoming.remove_recipient') }}
              </span>
            </button>
          </li>
        </ul>
      </div>

      <!-- Empty State -->
      <div
        v-if="!hasAnyRecipients && !recipientsDiffer && !isLoading"
        class="rounded-lg border border-gray-200 bg-gray-50 py-10 text-center dark:border-gray-700 dark:bg-gray-800/40">
        <OIcon
          collection="heroicons"
          name="inbox-arrow-down"
          class="mx-auto size-8 text-gray-300 dark:text-gray-600"
          aria-hidden="true" />
        <p class="mt-2 text-sm text-gray-400 dark:text-gray-500">
          {{ t('web.domains.incoming.empty_state') }}
        </p>
      </div>

      <!-- Add Recipient Form -->
      <div
        v-if="canAddMore"
        class="rounded-lg border border-gray-200 bg-gray-50 p-4 dark:border-gray-700 dark:bg-gray-700/50">
        <div class="grid gap-4 sm:grid-cols-2">
          <!-- Email Input -->
          <div>
            <label
              for="recipient-email"
              class="block field-label">
              {{ t('web.domains.incoming.email_label') }}
              <span class="text-red-500" aria-hidden="true">*</span>
            </label>
            <input
              id="recipient-email"
              :value="newEmail"
              type="email"
              required
              autocomplete="off"
              :placeholder="t('web.domains.incoming.email_placeholder')"
              :aria-invalid="!!emailError"
              :aria-describedby="emailError ? 'email-error' : undefined"
              class="mt-1 field-input"
              :class="{ 'border-red-300 dark:border-red-600': emailError }"
              @input="handleEmailInput"
              @keydown.enter.prevent="handleAddRecipient" />
            <p
              v-if="emailError"
              id="email-error"
              class="mt-1 text-sm text-red-600 dark:text-red-400">
              {{ emailError }}
            </p>
          </div>

          <!-- Name Input -->
          <div>
            <label
              for="recipient-name"
              class="block field-label">
              {{ t('web.domains.incoming.name_label') }}
            </label>
            <input
              id="recipient-name"
              v-model="newName"
              type="text"
              maxlength="100"
              autocomplete="off"
              :placeholder="t('web.domains.incoming.name_placeholder')"
              class="mt-1 field-input"
              @keydown.enter.prevent="handleAddRecipient" />
          </div>
        </div>

        <!-- Add Button -->
        <div class="mt-4 flex justify-end">
          <button
            type="button"
            @click="handleAddRecipient"
            :disabled="!isAddFormValid || isSaving || isDeleting"
            class="btn-secondary">
            <OIcon
              collection="heroicons"
              name="plus"
              class="size-4"
              aria-hidden="true" />
            {{ t('web.domains.incoming.add_recipient') }}
          </button>
        </div>
      </div>

      <!-- Max Recipients Warning -->
      <p
        v-if="!canAddMore"
        class="mt-4 text-sm text-amber-600 dark:text-amber-400">
        {{ t('web.domains.incoming.validation_max_recipients', { max: maxRecipients }) }}
      </p>

      <!-- Recipient Count -->
      <p
        v-if="hasAnyRecipients && !recipientsDiffer"
        class="mt-4 text-sm text-gray-500 dark:text-gray-400"
        data-testid="incoming-recipients-usage">
        {{ t('web.domains.incoming.recipients_usage', { count: recipientCount, max: maxRecipients }) }}
      </p>
    </div>

    <!-- Sharing settings -->
    <fieldset :disabled="isSaving || isDeleting" class="space-y-4">
      <div>
        <div class="flex items-center gap-3">
          <input
            id="incoming-passphrase-required"
            type="checkbox"
            :checked="formState.passphrase_required || inheritedPassphrase !== null"
            :disabled="inheritedPassphrase !== null"
            :aria-describedby="inheritedPassphrase ? 'incoming-passphrase-required-hint' : undefined"
            class="field-check rounded"
            @change="emit('update:passphraseRequired', ($event.target as HTMLInputElement).checked)" />
          <label
            for="incoming-passphrase-required"
            class="field-label">
            {{ t('web.domains.passphrase_required_label') }}
          </label>
        </div>
        <p
          v-if="inheritedPassphrase"
          id="incoming-passphrase-required-hint"
          class="mt-1 field-hint"
          data-testid="incoming-passphrase-inherited">
          {{ inheritedPassphraseHint }}
        </p>
      </div>
      <div class="sm:max-w-md">
        <label
          for="incoming-max-ttl"
          class="block field-label">
          {{ t('web.domains.incoming.max_ttl') }}
        </label>
        <input
          id="incoming-max-ttl"
          ref="maxTtlInput"
          type="number"
          min="60"
          :max="Number.MAX_SAFE_INTEGER"
          step="1"
          inputmode="numeric"
          :value="invalidMaxTtl?.value ?? formState.max_ttl"
          :aria-invalid="!!invalidMaxTtl"
          :aria-describedby="invalidMaxTtl
            ? 'incoming-max-ttl-hint incoming-max-ttl-error'
            : 'incoming-max-ttl-hint'"
          class="mt-1 field-input tabular-nums"
          @input="updateMaxTtl"
          @blur="showMaxTtlError"
          @keydown.enter="showMaxTtlError" />
        <p
          id="incoming-max-ttl-error"
          role="alert"
          class="text-sm text-red-600 dark:text-red-400">
          {{ invalidMaxTtl?.message }}
        </p>
        <p
          id="incoming-max-ttl-hint"
          class="mt-1 field-hint">
          {{ t('web.domains.incoming.max_ttl_hint') }}
        </p>
      </div>
    </fieldset>

    <fieldset
      :disabled="isSaving || isDeleting"
      class="min-w-0 space-y-4 border-t border-gray-200 pt-5 dark:border-gray-700"
      aria-labelledby="incoming-memo-title">
      <div>
        <h3 id="incoming-memo-title" class="text-base font-semibold text-gray-900 dark:text-white">
          {{ t('web.domains.incoming.memo_title') }}
        </h3>
        <p id="incoming-memo-guidance" class="mt-1 field-hint">
          {{ t('web.domains.incoming.memo_guidance') }}
        </p>
      </div>
      <div class="grid gap-4 sm:grid-cols-2">
        <div v-for="field in memoFields"
:key="field.id"
class="min-w-0">
          <div class="flex items-baseline justify-between gap-2">
            <label :for="field.id" class="field-label">{{ field.label }}</label>
            <span
              :id="field.id + '-count'"
              class="text-xs tabular-nums"
              :class="field.count > field.limit
                ? 'font-semibold text-red-600 dark:text-red-400'
                : 'text-gray-500 dark:text-gray-400'">
              {{ field.count }}/{{ field.limit }}
            </span>
          </div>
          <input
            :id="field.id"
            type="text"
            :value="field.value"
            :aria-invalid="field.count > field.limit"
            :aria-describedby="`incoming-memo-guidance ${field.id}-count ${field.id}-error`"
            :placeholder="t('web.domains.incoming.memo_default')"
            class="mt-1 field-input"
            @input="field.update(($event.target as HTMLInputElement).value)" />
          <p
            :id="field.id + '-error'"
            role="alert"
            class="text-sm text-red-600 dark:text-red-400">
            <template v-if="field.count > field.limit">
              {{ t('web.domains.incoming.memo_length_error', { max: field.limit }) }}
            </template>
          </p>
        </div>
      </div>
      <div>
        <div class="flex items-center gap-3">
          <input
            id="incoming-memo-required"
            type="checkbox"
            :checked="formState.memo_required"
            aria-describedby="incoming-memo-order"
            class="field-check rounded"
            @change="emit('update:memoRequired', ($event.target as HTMLInputElement).checked)" />
          <label for="incoming-memo-required" class="field-label">
            {{ t('web.domains.incoming.memo_required') }}
          </label>
        </div>
        <p id="incoming-memo-order"
class="mt-1 field-hint"
aria-live="polite">
          {{ formState.memo_required
            ? t('web.domains.incoming.memo_before')
            : t('web.domains.incoming.memo_after') }}
        </p>
      </div>
      <div class="flex items-start gap-2 rounded-md bg-amber-50 p-3 text-sm text-amber-900 dark:bg-amber-900/20 dark:text-amber-200">
        <OIcon collection="heroicons"
name="information-circle"
class="mt-0.5 size-5 shrink-0"
aria-hidden="true" />
        <p>{{ t('web.domains.incoming.memo_warning') }}</p>
      </div>
    </fieldset>

    <!-- Explicit save also retries any failed immediate action. -->
    <div
      v-if="canDelete || showDeleteConfirm || hasUnsavedChanges"
      class="flex flex-wrap items-center justify-between gap-3 border-t border-gray-200 pt-6 dark:border-gray-700">
      <!-- Left: Delete + Discard -->
      <div class="flex flex-wrap items-center gap-3">
        <!-- Delete button (only when there's a persisted config to remove) -->
        <template v-if="canDelete && !showDeleteConfirm">
          <button
            type="button"
            @click="showDeleteConfirm = true"
            :disabled="isDeleting || isSaving"
            class="inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-red-600 shadow-sm ring-1 ring-red-300 ring-inset hover:bg-red-50 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-red-600 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-red-400 dark:ring-red-700 dark:hover:bg-red-900/20">
            <OIcon
              collection="heroicons"
              name="trash"
              class="size-4"
              aria-hidden="true" />
            {{ t('web.domains.incoming.delete_all_recipients') }}
          </button>
        </template>

        <!-- Delete confirmation -->
        <div v-if="showDeleteConfirm" class="flex flex-wrap items-center gap-2">
          <span class="text-sm text-gray-600 dark:text-gray-400">
            {{ t('web.domains.incoming.remove_all_confirmation') }}
          </span>
          <button
            type="button"
            @click="handleDelete"
            :disabled="isDeleting || isSaving"
            class="inline-flex items-center rounded-md bg-red-600 px-3 py-1.5 text-sm font-semibold text-white shadow-sm hover:bg-red-500 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-red-600 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-red-500 dark:hover:bg-red-400">
            {{ isDeleting ? t('web.COMMON.processing') : t('web.COMMON.yes_delete') }}
          </button>
          <button
            type="button"
            @click="showDeleteConfirm = false"
            :disabled="isDeleting"
            class="btn-secondary py-1.5">
            {{ t('web.COMMON.word_cancel') }}
          </button>
        </div>

        <!-- Discard button -->
        <button
          v-if="hasUnsavedChanges && !showDeleteConfirm"
          type="button"
          @click="handleDiscard"
          :disabled="isSaving || isDeleting"
          class="btn-secondary">
          {{ t('web.domains.incoming.discard_changes') }}
        </button>
      </div>

      <!-- Right: Save -->
      <button
        v-if="hasUnsavedChanges"
        type="submit"
        :disabled="!hasUnsavedChanges || isSaving || isDeleting || memoTooLong || !!invalidMaxTtl"
        class="btn-primary">
        <OIcon
          v-if="isSaving"
          collection="heroicons"
          name="arrow-path"
          class="size-4 animate-spin motion-reduce:animate-none"
          aria-hidden="true" />
        <span v-if="isSaving">{{ t('web.COMMON.saving') }}</span>
        <span v-else>{{ t('web.domains.incoming.save_changes') }}</span>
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

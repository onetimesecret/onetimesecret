<!-- src/apps/secret/components/incoming/IncomingRecipientDropdown.vue -->

<script setup lang="ts">
  import type { IncomingRecipient } from '@/schemas/api/incoming';
  import { useClickOutside } from '@/shared/composables/useClickOutside';
  import { computed, nextTick, ref } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();
  const props = withDefaults(
    defineProps<{
      modelValue: string;
      recipients: IncomingRecipient[];
      error?: string;
      disabled?: boolean;
      placeholder?: string;
    }>(),
    {
      error: undefined,
      disabled: false,
      placeholder: undefined,
    }
  );

  const emit = defineEmits<{
    'update:modelValue': [value: string];
    blur: [];
  }>();

  const isOpen = ref(false);
  const dropdownRef = ref<HTMLElement | null>(null);

  useClickOutside(dropdownRef, () => {
    isOpen.value = false;
  });

  const selectedIndex = computed(() =>
    props.recipients.findIndex((r) => r.digest === props.modelValue)
  );
  const displayText = computed(
    () =>
      props.recipients[selectedIndex.value]?.display_name ||
      props.placeholder ||
      t('incoming.recipient_placeholder')
  );

  const statusColor = computed(() => {
    if (props.error) return 'border-red-500 focus:border-red-500 focus:ring-red-500';
    return 'border-gray-200 focus:border-blue-500 focus:ring-blue-500';
  });

  const trigger = ref<HTMLButtonElement | null>(null);
  const listbox = ref<HTMLUListElement | null>(null);

  // Focus moves between the trigger and options before keyup. A repeated
  // activation must neither commit the first recipient nor reopen the list.
  const preventRepeatedActivation = (event: KeyboardEvent) => {
    if (event.repeat && (event.key === 'Enter' || event.key === ' ')) {
      event.preventDefault();
      event.stopPropagation();
    }
  };

  const focusOption = (index: number) => {
    listbox.value?.querySelectorAll<HTMLElement>('[role="option"]')[index]?.focus();
  };

  const openDropdown = async (fromEnd = false) => {
    if (props.disabled) return;
    isOpen.value = true;
    await nextTick();
    const initial = fromEnd ? props.recipients.length - 1 : 0;
    focusOption(selectedIndex.value >= 0 ? selectedIndex.value : initial);
  };

  const closeDropdown = () => {
    isOpen.value = false;
    // Tab continues from the button in either direction without committing a choice.
    trigger.value?.focus();
  };

  const selectRecipient = async (recipientId: string) => {
    emit('update:modelValue', recipientId);
    emit('blur');
    // Return focus after the button's accessible name includes the new recipient.
    await nextTick();
    closeDropdown();
  };
</script>

<template>
  <div
    ref="dropdownRef"
    class="w-full"
    @keydown.capture="preventRepeatedActivation">
    <label
      id="incoming-recipient-label"
      for="incoming-recipient"
      class="mb-2 block text-sm font-medium text-gray-700 dark:text-gray-300">
      {{ t('incoming.recipient_label') }}
      <span
        v-if="error"
        aria-hidden="true"
        class="text-red-500">
        *
      </span>
    </label>

    <div class="relative">
      <button
        id="incoming-recipient"
        ref="trigger"
        type="button"
        :disabled="disabled"
        :class="[
          statusColor,
          'flex w-full items-center justify-between gap-2 rounded-lg border px-4 py-3',
          'text-left text-base transition-all duration-200',
          'disabled:bg-gray-50 disabled:text-gray-500',
          'dark:bg-slate-800 dark:text-white',
          selectedIndex >= 0 ? 'text-gray-900 dark:text-white' : 'text-gray-400 dark:text-gray-500',
        ]"
        aria-haspopup="listbox"
        aria-labelledby="incoming-recipient-label incoming-recipient-value"
        :aria-controls="isOpen && recipients.length ? 'incoming-recipient-list' : undefined"
        :aria-expanded="isOpen"
        :aria-invalid="!!error"
        :aria-describedby="error ? 'recipient-error' : undefined"
        @click="isOpen ? closeDropdown() : openDropdown()"
        @keydown.down.prevent="openDropdown()"
        @keydown.up.prevent="openDropdown(true)"
        @keydown.tab="isOpen = false"
        data-testid="incoming-recipient-trigger">
        <span
          id="incoming-recipient-value"
          class="min-w-0 wrap-anywhere">
          {{ displayText }}
        </span>
        <svg
          :class="[
            'size-5 shrink-0 transition-transform duration-200',
            isOpen ? 'rotate-180' : '',
            'text-gray-400 dark:text-gray-500',
          ]"
          fill="none"
          stroke="currentColor"
          viewBox="0 0 24 24">
          <path
            stroke-linecap="round"
            stroke-linejoin="round"
            stroke-width="2"
            d="M19 9l-7 7-7-7" />
        </svg>
      </button>

      <!-- Dropdown Menu -->
      <div
        v-if="isOpen && recipients.length > 0"
        class="absolute z-10 mt-1 w-full rounded-lg border border-gray-200 bg-white shadow-lg dark:border-gray-700 dark:bg-slate-800">
        <ul
          id="incoming-recipient-list"
          ref="listbox"
          class="max-h-60 overflow-auto py-1"
          role="listbox"
          aria-labelledby="incoming-recipient-label"
          @keydown.home.prevent="focusOption(0)"
          @keydown.end.prevent="focusOption(recipients.length - 1)"
          @keydown.esc.stop.prevent="closeDropdown"
          @keydown.tab="closeDropdown"
          data-testid="recipient-listbox">
          <li
            v-for="(recipient, index) in recipients"
            :key="recipient.digest"
            role="option"
            tabindex="-1"
            :aria-selected="modelValue === recipient.digest"
            :class="[
              'cursor-pointer px-4 py-2 transition-colors duration-150',
              'focus-visible:outline-2 focus-visible:-outline-offset-2',
              'focus-visible:outline-blue-600 dark:focus-visible:outline-blue-300',
              modelValue === recipient.digest
                ? 'bg-blue-50 text-blue-700 dark:bg-blue-900/30 dark:text-blue-300'
                : 'text-gray-900 hover:bg-gray-50 dark:text-white dark:hover:bg-slate-700',
            ]"
            @keydown.down.prevent="focusOption(index + 1)"
            @keydown.up.prevent="focusOption(index - 1)"
            @keydown.enter.prevent="selectRecipient(recipient.digest)"
            @keydown.space.prevent="selectRecipient(recipient.digest)"
            @click="selectRecipient(recipient.digest)"
            :data-testid="`recipient-option-${recipient.digest}`">
            <div class="flex items-center justify-between gap-2">
              <span class="min-w-0 font-medium wrap-anywhere">{{ recipient.display_name }}</span>
              <svg
                v-if="modelValue === recipient.digest"
                class="size-5 shrink-0 text-blue-600 dark:text-blue-400"
                fill="currentColor"
                viewBox="0 0 20 20">
                <path
                  fill-rule="evenodd"
                  d="M16.707 5.293a1 1 0 010 1.414l-8 8a1 1 0 01-1.414 0l-4-4a1 1 0 011.414-1.414L8 12.586l7.293-7.293a1 1 0 011.414 0z"
                  clip-rule="evenodd" />
              </svg>
            </div>
          </li>
        </ul>
      </div>

      <!-- Empty State -->
      <div
        v-else-if="isOpen && recipients.length === 0"
        role="status"
        class="absolute z-10 mt-1 w-full rounded-lg border border-gray-200 bg-white p-4 text-center shadow-lg dark:border-gray-700 dark:bg-slate-800">
        <p class="text-sm text-gray-500 dark:text-gray-400">
          {{ t('incoming.no_recipients_available') }}
        </p>
      </div>

      <!-- Error Message -->
      <span
        v-if="error"
        id="recipient-error"
        class="mt-1 block text-sm text-red-600 dark:text-red-400">
        {{ error }}
      </span>
    </div>

    <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
      <!-- {{ t('incoming.recipient_hint') }} -->
    </p>
  </div>
</template>

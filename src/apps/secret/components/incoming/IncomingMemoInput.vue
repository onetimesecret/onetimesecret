<!-- src/apps/secret/components/incoming/IncomingMemoInput.vue -->

<script setup lang="ts">
  import { computed } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();
  const props = withDefaults(
    defineProps<{
      modelValue: string;
      customDomain?: boolean;
      label?: string | null;
      required?: boolean;
      charCount: number;
      maxLength?: number;
      error?: string;
      disabled?: boolean;
      placeholder?: string | null;
    }>(),
    {
      label: null,
      placeholder: null,
      error: undefined,
      maxLength: 50,
      disabled: false,
    }
  );

  const emit = defineEmits<{
    'update:modelValue': [value: string];
    blur: [];
  }>();

  const placeholderText = computed(() => props.placeholder || t('incoming.memo_placeholder'));
  const isNearLimit = computed(() => props.charCount > props.maxLength * 0.8);
  const isAtLimit = computed(() => props.charCount >= props.maxLength);
  const showCounter = computed(() => props.customDomain || isNearLimit.value);
  const description = computed(() =>
    [
      props.customDomain && 'memo-notice',
      props.error && 'memo-error',
      showCounter.value && 'memo-counter',
    ].filter(Boolean).join(' ') || undefined
  );

  const statusColor = computed(() => {
    if (props.error) return 'border-red-500 focus:border-red-500 focus:ring-red-500';
    if (isAtLimit.value) return 'border-amber-500 focus:border-amber-500 focus:ring-amber-500';
    return 'border-gray-200 focus:border-blue-500 focus:ring-blue-500';
  });

  const counterColor = computed(() => {
    if (isAtLimit.value) return 'text-amber-600 dark:text-amber-400';
    if (isNearLimit.value) return 'text-gray-600 dark:text-gray-400';
    return 'text-gray-500 dark:text-gray-400';
  });

  const handleInput = (event: Event) => {
    const target = event.target as HTMLInputElement;
    emit('update:modelValue', target.value);
  };

  const handleBlur = () => {
    emit('blur');
  };
</script>

<template>
  <div class="w-full">
    <div class="mb-2 flex items-baseline justify-between gap-2">
      <label
        for="incoming-memo"
        class="text-sm font-medium wrap-anywhere text-gray-700 dark:text-gray-300">
        {{ label || t('incoming.memo_label') }}
        <span
          v-if="required || (!customDomain && error)"
          aria-hidden="true"
          class="text-red-500">*</span>
      </label>
      <span
        v-if="customDomain"
        id="memo-counter"
        :class="[counterColor, 'shrink-0 text-xs tabular-nums']">
        {{ charCount }} / {{ maxLength }}
      </span>
    </div>

    <div :class="customDomain && 'grid'">
      <input
        id="incoming-memo"
        type="text"
        :value="modelValue"
        :maxlength="customDomain ? undefined : maxLength"
        :required="required"
        :disabled="disabled"
        :placeholder="placeholderText"
        :class="[
          statusColor,
          customDomain
            ? 'col-start-1 row-start-1 min-w-0 placeholder:text-transparent'
            : 'placeholder:text-gray-400 dark:placeholder:text-gray-500',
          'block w-full rounded-lg border px-4 py-3 text-base text-gray-900',
          'transition-all duration-200',
          'disabled:bg-gray-50 disabled:text-gray-500',
          'dark:bg-slate-800 dark:text-white',
          'dark:focus:ring-blue-400',
        ]"
        :aria-label="customDomain ? undefined : t('incoming.memo_placeholder')"
        :aria-invalid="!!error"
        :aria-describedby="description"
        @input="handleInput"
        @blur="handleBlur" />

      <!-- A native single-line placeholder clips long prompts on narrow screens.
           Share the grid cell to reserve enough height without shifting on input. -->
      <span
        v-if="customDomain"
        aria-hidden="true"
        :class="[
          'pointer-events-none z-10 col-start-1 row-start-1 self-center px-4 py-3',
          'text-base wrap-anywhere text-gray-500 select-none dark:text-gray-400',
          { invisible: modelValue },
        ]">
        {{ placeholderText }}
      </span>
    </div>

    <p
      v-if="customDomain"
      id="memo-notice"
      class="mt-2 text-sm text-gray-600 dark:text-gray-300">
      {{ t('incoming.memo_notice') }}
    </p>
    <div
      v-if="error || (!customDomain && isNearLimit)"
      class="mt-1 flex items-center justify-between">
      <span
        v-if="error"
        id="memo-error"
        role="alert"
        class="text-sm text-red-600 dark:text-red-400">
        {{ error }}
      </span>
      <span
        v-if="!customDomain && isNearLimit"
        id="memo-counter"
        :class="[counterColor, 'ml-auto text-sm']">
        {{ charCount }} / {{ maxLength }}
      </span>
    </div>
  </div>
</template>

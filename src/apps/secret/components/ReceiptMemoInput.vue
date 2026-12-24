<!-- src/apps/secret/components/ReceiptMemoInput.vue -->

<script setup lang="ts">
  import { ref, useId } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();
  const memo = defineModel<string>({ required: true });
  defineProps<{ invalid: boolean; compact?: boolean }>();
  const emit = defineEmits<{
    keydown: [event: KeyboardEvent];
    blur: [];
  }>();

  const errorId = useId();
  const input = ref<HTMLInputElement | null>(null);
  defineExpose({ input });
</script>

<template>
  <div class="w-full min-w-0">
    <input
      ref="input"
      v-model="memo"
      type="text"
      maxlength="100"
      :placeholder="t('web.LABELS.add_memo')"
      :aria-label="t('web.LABELS.edit_memo')"
      :aria-invalid="invalid || undefined"
      :aria-describedby="invalid ? errorId : undefined"
      :class="[
        'w-full rounded border border-gray-300 bg-white px-2 text-sm text-gray-900 placeholder-gray-400 focus:border-brand-500 focus:ring-1 focus:ring-brand-500 focus:outline-none dark:border-gray-600 dark:bg-gray-800 dark:text-gray-100 dark:placeholder-gray-500',
        compact ? 'py-0.5 font-mono' : 'py-1',
      ]"
      @keydown="emit('keydown', $event)"
      @blur="emit('blur')" />
    <p
      v-if="invalid"
      :id="errorId"
      role="alert"
      class="mt-1 text-sm wrap-anywhere text-red-700 dark:text-red-300">
      {{ t('incoming.validation_reference_plain_text') }}
    </p>
  </div>
</template>

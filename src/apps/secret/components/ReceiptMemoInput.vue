<!-- src/apps/secret/components/ReceiptMemoInput.vue -->

<script setup lang="ts">
  import type { MemoConflict, MemoError } from '@/apps/secret/composables/useMemoEditor';
  import { trackUnsavedMemo } from '@/apps/secret/composables/useMemoNavigation';
  import { computed, ref, useId, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();
  const memo = defineModel<string>({ required: true });
  const props = defineProps<{ error?: MemoError; compact?: boolean; conflict?: MemoConflict }>();
  const emit = defineEmits<{
    keydown: [event: KeyboardEvent];
    blur: [];
    resolve: [choice: 'save' | 'cancel'];
  }>();

  const errorId = useId();
  const conflictId = useId();
  const describedBy = computed(
    () =>
      [props.error && errorId, props.conflict !== undefined && conflictId]
        .filter(Boolean)
        .join(' ') || undefined
  );
  const input = ref<HTMLInputElement | null>(null);
  const actions = ref<HTMLElement | null>(null);
  // Typing can return to the same text. Composition can precede a model change.
  const editVersion = ref(0);
  defineExpose({ input, editVersion });

  trackUnsavedMemo(() => props.conflict !== undefined || props.error?.kind === 'too-long');

  // A refresh hides the decision buttons. Move focus before removing one.
  watch(
    () => props.conflict?.kind,
    (kind) => {
      if (kind === 'pending' && actions.value?.contains(document.activeElement)) {
        input.value?.focus();
      }
    }
  );
</script>

<template>
  <div class="w-full min-w-0">
    <input
      ref="input"
      v-model="memo"
      type="text"
      :placeholder="t('web.LABELS.add_memo')"
      :aria-label="t('web.LABELS.edit_memo')"
      :aria-invalid="error ? true : undefined"
      :aria-describedby="describedBy"
      :class="[
        'w-full rounded border border-gray-300 bg-white px-2 text-sm text-gray-900 placeholder-gray-400 focus:border-brand-500 focus:ring-1 focus:ring-brand-500 focus:outline-none dark:border-gray-600 dark:bg-gray-800 dark:text-gray-100 dark:placeholder-gray-500',
        compact ? 'py-0.5 font-mono' : 'py-1',
      ]"
      @input="editVersion++"
      @compositionstart="editVersion++"
      @keydown="emit('keydown', $event)"
      @blur="emit('blur')" />
    <p
      v-if="error"
      :id="errorId"
      role="alert"
      class="mt-1 text-sm wrap-anywhere text-red-700 dark:text-red-300">
      {{
        error.kind === 'too-long'
          ? t('incoming.validation_reference_too_long', { max: error.max })
          : t('incoming.validation_reference_plain_text')
      }}
    </p>
    <template v-if="conflict !== undefined">
      <p
        :id="conflictId"
        role="status"
        class="mt-1 text-sm wrap-anywhere text-gray-800 dark:text-gray-200">
        <template v-if="conflict.kind === 'pending'">
          {{ t('web.receipt.memo_checking') }}
        </template>
        <template v-else-if="conflict.kind === 'failed'">
          {{ t('web.receipt.memo_check_failed') }}
        </template>
        <template v-else>
          {{ conflict.memo ? t('web.receipt.memo_changed') : t('web.receipt.memo_cleared') }}
          <bdi
            v-if="conflict.memo"
            class="block font-medium">
            {{ conflict.memo }}
          </bdi>
        </template>
      </p>
      <div
        v-if="conflict.kind !== 'pending'"
        ref="actions"
        class="mt-1 flex flex-wrap gap-2">
        <button
          type="button"
          class="rounded bg-brand-700 px-3 py-1 text-sm text-white disabled:opacity-50"
          :disabled="!!error"
          @click.stop="emit('resolve', 'save')">
          {{ t('web.LABELS.save') }}
        </button>
        <button
          type="button"
          class="rounded border px-3 py-1 text-sm"
          @click.stop="emit('resolve', 'cancel')">
          {{ t('web.LABELS.cancel') }}
        </button>
      </div>
    </template>
  </div>
</template>

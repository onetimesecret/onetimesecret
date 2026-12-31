<!-- src/apps/secret/components/ReceiptMemoInput.vue -->

<script setup lang="ts">
  import type { MemoConflict, MemoError } from '@/apps/secret/composables/useMemoEditor';
  import { trackUnsavedMemo } from '@/apps/secret/composables/useMemoNavigation';
  import { computed, ref, useId, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();
  const memo = defineModel<string>({ required: true });
  const props = defineProps<{ error?: MemoError; conflict?: MemoConflict }>();
  const emit = defineEmits<{
    keydown: [event: KeyboardEvent];
    blur: [];
    resolve: [choice: 'save' | 'cancel'];
  }>();

  const inputId = useId();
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

  trackUnsavedMemo(() => props.conflict !== undefined || props.error !== undefined);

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
  <div class="w-full min-w-0 font-sans">
    <label
      :for="inputId"
      class="mb-1.5 block text-sm font-semibold text-gray-900 dark:text-gray-100">
      {{ t('web.LABELS.edit_memo') }}
    </label>
    <input
      :id="inputId"
      ref="input"
      v-model="memo"
      type="text"
      :placeholder="t('web.LABELS.add_memo')"
      :aria-invalid="error ? true : undefined"
      :aria-describedby="describedBy"
      class="field-input min-h-11 bg-white text-base text-gray-900 sm:min-h-10"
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
        class="mt-3 text-sm text-pretty wrap-anywhere"
        :class="
          conflict.kind === 'pending'
            ? 'text-gray-700 dark:text-gray-200'
            : 'rounded-sm border-s-4 border-amber-500 bg-amber-50 px-3 py-2 text-amber-950 dark:border-amber-400 dark:bg-amber-950/60 dark:text-amber-100'
        ">
        <template v-if="conflict.kind === 'pending'">
          {{ t('web.receipt.memo_checking') }}
        </template>
        <template v-else-if="conflict.kind === 'unconfirmed'">
          <strong class="block font-semibold text-balance">{{ t('web.receipt.memo_save_unconfirmed') }}</strong>
          {{ t('web.receipt.memo_save_again') }}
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
        class="mt-3 flex flex-wrap gap-2">
        <button
          type="button"
          class="btn-primary min-h-11 px-4 font-sans hover:bg-brand-700 sm:min-h-10 dark:bg-brand-600 dark:hover:bg-brand-700"
          :disabled="!!error"
          @click.stop="emit('resolve', 'save')">
          {{ t('web.LABELS.save') }}
        </button>
        <button
          type="button"
          class="btn-secondary min-h-11 px-4 font-sans sm:min-h-10"
          @click.stop="emit('resolve', 'cancel')">
          {{ t('web.LABELS.cancel') }}
        </button>
      </div>
    </template>
  </div>
</template>

// src/apps/secret/composables/useMemoEditor.ts

import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { nextTick, ref } from 'vue';

/**
 * Inline memo editor for a recent-secret row.
 *
 * Every row variant (console, ledger, slotmachine, timeline) renders its own
 * markup and binds this state: `ref="memoInputRef"` on the input,
 * `ref="memoButtonRef"` on the button that opens it, `v-model="memoInputValue"`,
 * `@keydown="handleMemoKeydown"` and `@blur="saveMemo"`.
 *
 * @param record - getter for the row's record (the prop, so it stays reactive)
 * @param save - called with the record id and the trimmed memo to store
 */
export function useMemoEditor(
  record: () => RecentSecretRecord,
  save: (id: string, memo: string) => void
) {
  const isEditingMemo = ref(false);
  const memoInputValue = ref('');
  const memoInputRef = ref<HTMLInputElement | null>(null);
  const memoButtonRef = ref<HTMLButtonElement | null>(null);
  let memoAtOpen = '';
  const currentMemo = () => record().pendingMemo ?? record().memo ?? '';

  const startEditingMemo = async () => {
    memoInputValue.value = currentMemo();
    memoAtOpen = memoInputValue.value.trim();
    isEditingMemo.value = true;
    await nextTick();
    memoInputRef.value?.focus();
  };

  const saveMemo = () => {
    if (!isEditingMemo.value) return;
    isEditingMemo.value = false;

    const trimmed = memoInputValue.value.trim();
    if (trimmed !== memoAtOpen && trimmed !== currentMemo().trim()) {
      save(record().id, trimmed);
    }
  };

  const cancelEditingMemo = () => {
    isEditingMemo.value = false;
    memoInputValue.value = record().memo || '';
  };

  const handleMemoKeydown = async (event: KeyboardEvent) => {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key !== 'Enter' && event.key !== 'Escape') return;

    const input = memoInputRef.value;
    const wasFocused = input && input.ownerDocument.activeElement === input;

    if (event.key === 'Enter') {
      // Enter would otherwise activate the button when focus returns to it.
      event.preventDefault();
      saveMemo();
    } else {
      cancelEditingMemo();
    }

    if (!wasFocused) return;
    await nextTick();

    const button = memoButtonRef.value;
    if (button?.isConnected && button.ownerDocument.activeElement === button.ownerDocument.body) {
      button.focus();
    }
  };

  return {
    isEditingMemo,
    memoInputValue,
    memoInputRef,
    memoButtonRef,
    startEditingMemo,
    saveMemo,
    cancelEditingMemo,
    handleMemoKeydown,
  };
}

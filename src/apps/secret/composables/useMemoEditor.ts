// src/apps/secret/composables/useMemoEditor.ts

import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { computed, nextTick, ref, watch } from 'vue';

/** Whether `el` is the element that has focus in its document. */
function hasFocus(el: HTMLElement | null): boolean {
  return !!el && el.ownerDocument.activeElement === el;
}

/** Focuses `button` if closing the editor left the page with no focused element. */
function returnFocusTo(button: HTMLButtonElement | null) {
  if (button?.isConnected && button.ownerDocument.activeElement === button.ownerDocument.body) {
    button.focus();
  }
}

/** Calls `handle` with the typed text each time the record reports a failed save. */
function onFailedSave(record: () => RecentSecretRecord, handle: (typed: string) => void) {
  watch(
    () => record().failedMemo,
    (failed) => {
      if (failed !== undefined) handle(failed);
    }
  );
}

/**
 * Inline memo editor for a recent-secret row.
 *
 * Every row variant (console, ledger, slotmachine, timeline) renders its own
 * markup and binds this state: `ref="memoInputRef"` on the input,
 * `ref="memoButtonRef"` on the button that opens it, `v-model="memoInputValue"`,
 * `@keydown="handleMemoKeydown"` and `@blur="saveMemo"`. The row shows
 * `displayedMemo` and, while `isSavingMemo`, a saving note. When a save fails
 * the editor opens again with the text that was typed. The button is disabled
 * unless `canEditMemo`.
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

  /**
   * The memo the row shows. While a save is waiting for the server this is
   * the submitted text, so the row does not go back to the old memo between
   * closing the editor and the server's answer.
   */
  const displayedMemo = computed(() => currentMemo());
  /** A save of this record's memo is waiting for the server. */
  const isSavingMemo = computed(() => record().pendingMemo !== undefined);
  /** Saving needs the receipt identifier, which the server can withhold. */
  const canEditMemo = computed(() => !!record().extid);

  // A failed save hands the typed text back: the editor opens again with it,
  // so it can be sent again (Enter or blur) or dropped (Escape). An editor
  // that is already open keeps its own text. In both cases the stored memo is
  // what the text is compared with from here on, so text equal to the failed
  // save is still sent again.
  onFailedSave(record, (typed) => {
    memoAtOpen = currentMemo().trim();
    if (isEditingMemo.value) return;

    // The input takes the place of the memo button. Focus on the button (it
    // is there after Enter) follows into the input, or it would drop to the
    // page body. Focus anywhere else stays where it is.
    const buttonHadFocus = hasFocus(memoButtonRef.value);
    memoInputValue.value = typed;
    isEditingMemo.value = true;
    if (buttonHadFocus) void nextTick(() => memoInputRef.value?.focus());
  });

  const startEditingMemo = async () => {
    if (!canEditMemo.value) return;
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

    const wasFocused = hasFocus(memoInputRef.value);

    if (event.key === 'Enter') {
      // Enter would otherwise activate the button when focus returns to it.
      event.preventDefault();
      saveMemo();
    } else {
      cancelEditingMemo();
    }

    if (!wasFocused) return;
    await nextTick();

    returnFocusTo(memoButtonRef.value);
  };

  return {
    isEditingMemo,
    displayedMemo,
    isSavingMemo,
    canEditMemo,
    memoInputValue,
    memoInputRef,
    memoButtonRef,
    startEditingMemo,
    saveMemo,
    cancelEditingMemo,
    handleMemoKeydown,
  };
}

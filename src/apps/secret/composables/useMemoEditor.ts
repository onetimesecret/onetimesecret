// src/apps/secret/composables/useMemoEditor.ts

import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { incomingMemoHasMarkup } from '@/shared/utils/incomingMemo';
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

/** Compare the draft with the text it started from and the latest receipt. */
function useMemoDraft(record: () => RecentSecretRecord, save: (id: string, memo: string) => void) {
  const memoInputValue = ref('');
  const memoAtOpen = ref('');
  let submittedAgainst: string | undefined;

  /**
   * The memo the row shows. While a save is waiting for the server this is
   * the submitted text, so the row does not go back to the old memo between
   * closing the editor and the server's answer.
   */
  const displayedMemo = computed(() => record().pendingMemo ?? record().memo ?? '');

  // Only server-backed memos go through the plain-text conversion that
  // strips tag-shaped references and decodes character references.
  const memoInvalid = computed(
    () => record().source === 'api' && incomingMemoHasMarkup(memoInputValue.value)
  );

  const hasEdit = computed(() => {
    const draft = memoInputValue.value.trim();
    return draft !== memoAtOpen.value && draft !== displayedMemo.value.trim();
  });

  // An empty string means someone cleared the memo. Only undefined means
  // there is no conflict. A pending save is still our own edit.
  const memoConflict = computed(() => {
    if (!hasEdit.value || record().pendingMemo !== undefined) return undefined;
    const current = displayedMemo.value.trim();
    return current !== memoAtOpen.value ? current : undefined;
  });

  const startDraft = () => {
    memoInputValue.value = displayedMemo.value;
    memoAtOpen.value = memoInputValue.value.trim();
  };

  const submitDraft = () => {
    if (!hasEdit.value) return;
    submittedAgainst = record().memo?.trim() ?? '';
    save(record().id, memoInputValue.value.trim());
  };

  // A refresh can bring in another edit before the failure arrives.
  const retryDraft = () => {
    memoAtOpen.value = submittedAgainst ?? displayedMemo.value.trim();
    submittedAgainst = undefined;
  };

  return {
    memoInputValue,
    displayedMemo,
    memoInvalid,
    memoConflict,
    startDraft,
    submitDraft,
    retryDraft,
  };
}

/**
 * Inline memo editor for a recent-secret row.
 *
 * Every row variant (console, ledger, slotmachine, timeline) renders its own
 * markup and binds this state: `ref="memoInputRef"` on ReceiptMemoInput,
 * `ref="memoButtonRef"` on the button that opens it, `v-model="memoInputValue"`,
 * `@keydown="handleMemoKeydown"`, `@blur="saveMemo"` and `@resolve="resolveMemo"`.
 * A conflict leaves the draft open on blur for an explicit decision. The row shows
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
  const draft = useMemoDraft(record, save);
  const { memoInputValue, displayedMemo, memoInvalid, memoConflict } = draft;
  const isEditingMemo = ref(false);
  const memoInputRef = ref<{ input: HTMLInputElement | null } | null>(null);
  const memoButtonRef = ref<HTMLButtonElement | null>(null);

  // The server may omit the receipt identifier needed for edits.
  const canEditMemo = computed(() => !!record().extid);

  onFailedSave(record, (typed) => {
    draft.retryDraft();
    if (isEditingMemo.value) return;

    // The input takes the place of the memo button. Focus on the button (it
    // is there after Enter) follows into the input, or it would drop to the
    // page body. Focus anywhere else stays where it is.
    const buttonHadFocus = hasFocus(memoButtonRef.value);
    memoInputValue.value = typed;
    isEditingMemo.value = true;
    if (buttonHadFocus) void nextTick(() => memoInputRef.value?.input?.focus());
  });

  const startEditingMemo = async () => {
    if (!canEditMemo.value) return;
    draft.startDraft();
    isEditingMemo.value = true;
    await nextTick();
    memoInputRef.value?.input?.focus();
  };

  const commitMemo = () => {
    if (!isEditingMemo.value || memoInvalid.value) return;
    isEditingMemo.value = false;
    draft.submitDraft();
  };

  const saveMemo = () => {
    if (memoConflict.value === undefined) commitMemo();
  };

  const cancelEditingMemo = () => {
    isEditingMemo.value = false;
    memoInputValue.value = record().memo || '';
  };

  const resolveMemo = async (choice: 'save' | 'cancel') => {
    if (choice === 'save') commitMemo();
    else cancelEditingMemo();
    if (!isEditingMemo.value) await nextTick(() => returnFocusTo(memoButtonRef.value));
  };

  const handleMemoKeydown = async (event: KeyboardEvent) => {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key !== 'Enter' && event.key !== 'Escape') return;

    // Enter would otherwise activate the button when focus returns to it.
    if (event.key === 'Enter') event.preventDefault();
    await resolveMemo(event.key === 'Enter' ? 'save' : 'cancel');
  };

  return {
    isEditingMemo,
    displayedMemo,
    isSavingMemo: computed(() => record().pendingMemo !== undefined),
    canEditMemo,
    memoInputValue,
    memoInvalid,
    memoConflict,
    resolveMemo,
    memoInputRef,
    memoButtonRef,
    startEditingMemo,
    saveMemo,
    cancelEditingMemo,
    handleMemoKeydown,
  };
}

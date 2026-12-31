// src/apps/secret/composables/useMemoEditor.ts

import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { incomingMemoHasMarkup } from '@/shared/utils/incomingMemo';
import { computed, nextTick, ref, shallowRef, watch } from 'vue';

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
    },
    // The earlier request may have finished while this row was unmounted.
    { immediate: !!record().memoSave?.dismissReview }
  );
}

export type MemoError = { kind: 'too-long'; max: number } | { kind: 'markup' };

// Native maxlength cuts a paste before we can warn. Count Unicode code points
// in the text we submit, keeping the guest limit and UpdateReceipt::MEMO_MAX_LENGTH.
function validateMemo(value: string, source: RecentSecretRecord['source']): MemoError | undefined {
  const max = source === 'api' ? 500 : 100;
  const text = value.trim();
  // Each code point takes at most two UTF-16 units. Avoid copying a large paste.
  if (text.length > 2 * max || Array.from(text).length > max) return { kind: 'too-long', max };
  if (source === 'api' && incomingMemoHasMarkup(text)) return { kind: 'markup' };
  return undefined;
}

export type MemoConflict =
  | { kind: 'pending' }
  | { kind: 'failed' }
  | { kind: 'unconfirmed' }
  | { kind: 'changed'; memo: string };

/** Compare the draft with the text it started from and the latest receipt. */
function useMemoDraft(record: () => RecentSecretRecord, save: (id: string, memo: string) => void) {
  const memoInputValue = ref('');
  const memoAtOpen = ref<string>();
  const savedMemo = computed(() => record().memo?.trim() ?? '');
  const savedAtStart = ref(savedMemo.value);
  const saveAtOpen = shallowRef<RecentSecretRecord['memoSave']>();

  /**
   * The memo the row shows. While a save is waiting for the server this is
   * the submitted text, so the row does not go back to the old memo between
   * closing the editor and the server's answer.
   */
  const displayedMemo = computed(() => record().pendingMemo ?? record().memo ?? '');

  const memoError = computed(() => validateMemo(memoInputValue.value, record().source));

  // A refresh can show the queued text before an earlier write reaches
  // the server. If the queued write fails, that snapshot cannot confirm it.
  const retryMatchesList = computed(() => {
    const failed = record().failedMemo;
    return memoAtOpen.value === undefined && !record().memoSave?.dismissReview &&
      failed === savedMemo.value && failed === memoInputValue.value.trim();
  });

  const hasEdit = computed(() => {
    if (retryMatchesList.value) return true;
    const draft = memoInputValue.value.trim();
    return draft !== memoAtOpen.value && draft !== displayedMemo.value.trim();
  });

  // A pending edit can hide a newer memo in the row. Compare with the
  // receipt itself, allowing the pending text we opened to be confirmed.
  // An empty string means the memo was cleared, undefined means no conflict.
  const conflictingMemo = computed(() => {
    const current = savedMemo.value;
    if (record().memoSave?.dismissReview) return current;
    if (current === memoAtOpen.value) return undefined;

    // Use the server's text even if it normalized the submission. Earlier
    // saves also advance this value while a later draft is still queued.
    const confirmed = saveAtOpen.value?.confirmed?.trim();
    if (confirmed !== undefined) return current === confirmed ? undefined : current;
    const pendingOrFailed = record().pendingMemo !== undefined || memoAtOpen.value === undefined;
    return pendingOrFailed && current === savedAtStart.value ? undefined : current;
  });

  const memoConflict = computed<MemoConflict | undefined>(() => {
    if (!hasEdit.value) return undefined;
    const refresh = record().memoRefresh;
    if (refresh === 'pending') return { kind: refresh };
    if (retryMatchesList.value) return { kind: 'unconfirmed' };
    const memo = conflictingMemo.value;
    if (memo !== undefined) return { kind: 'changed', memo };

    // A failed save reopens the draft before the list necessarily sees
    // another tab's edit. Leaving the field must not retry that write.
    const retrying = memoAtOpen.value === undefined && record().failedMemo !== undefined;
    if (retrying) return { kind: 'unconfirmed' };
    return refresh === 'failed' ? { kind: refresh } : undefined;
  });

  const startDraft = () => {
    memoInputValue.value = displayedMemo.value;
    memoAtOpen.value = memoInputValue.value.trim();
    saveAtOpen.value = record().pendingMemo === undefined ? undefined : record().memoSave;
    if (record().pendingMemo === undefined) savedAtStart.value = savedMemo.value;
  };

  const submitDraft = () => {
    if (!hasEdit.value) {
      record().memoSave?.dismissReview?.();
      return;
    }
    savedAtStart.value = savedMemo.value;
    save(record().id, memoInputValue.value.trim());
  };

  // Even a draft undoing the preceding save must be eligible for retry.
  const retryDraft = () => {
    saveAtOpen.value = record().memoSave;
    memoAtOpen.value = undefined;
  };

  return {
    memoInputValue,
    displayedMemo,
    memoError,
    memoConflict,
    startDraft,
    submitDraft,
    retryDraft,
  };
}

/** Keep keyboard focus with the editor when opening or retrying a draft. */
function useMemoInput(record: () => RecentSecretRecord, draft: ReturnType<typeof useMemoDraft>) {
  const { memoInputValue } = draft;
  const isEditingMemo = ref(false);
  const memoInputRef = ref<{ input: HTMLInputElement | null; editVersion?: number } | null>(null);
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

  return { isEditingMemo, memoInputRef, memoButtonRef, canEditMemo, startEditingMemo };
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
  const { memoInputValue, displayedMemo, memoError, memoConflict } = draft;
  const input = useMemoInput(record, draft);
  const { isEditingMemo, memoInputRef, memoButtonRef } = input;
  const deferred = shallowRef<{ text: string; explicit: boolean; version?: number }>();

  const commitMemo = (explicit: boolean) => {
    if (!isEditingMemo.value || memoError.value) return;
    if (memoConflict.value?.kind === 'pending') {
      deferred.value = {
        text: memoInputValue.value,
        explicit,
        version: memoInputRef.value?.editVersion,
      };
      return;
    }
    if (memoConflict.value && !explicit) return;
    isEditingMemo.value = false;
    draft.submitDraft();
  };

  const saveMemo = () => commitMemo(false);

  const cancelEditingMemo = () => {
    deferred.value = undefined;
    record().memoSave?.dismissReview?.();
    isEditingMemo.value = false;
    memoInputValue.value = record().memo || '';
  };

  const resolveMemo = async (choice: 'save' | 'cancel') => {
    if (choice === 'save') commitMemo(true);
    else cancelEditingMemo();
    if (!isEditingMemo.value) await nextTick(() => returnFocusTo(memoButtonRef.value));
  };

  // A blur or Enter before the reply cannot confirm an unseen change.
  // Resume only the same draft, and leave a refocused input alone.
  watch([deferred, () => record().memoRefresh], ([request, refresh]) => {
    if (!request || refresh === 'pending') return;
    deferred.value = undefined;
    if (request.version !== memoInputRef.value?.editVersion) return;
    if (request.text !== memoInputValue.value || memoConflict.value) return;
    if (request.explicit) void resolveMemo('save');
    else if (!hasFocus(memoInputRef.value?.input ?? null)) saveMemo();
  });

  const handleMemoKeydown = async (event: KeyboardEvent) => {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key !== 'Enter' && event.key !== 'Escape') return;

    // Enter would otherwise activate the button when focus returns to it.
    if (event.key === 'Enter') {
      event.preventDefault();
      // A held key cannot confirm a warning that appeared after the press.
      if (event.repeat) return;
    }
    await resolveMemo(event.key === 'Enter' ? 'save' : 'cancel');
  };

  return {
    ...input,
    displayedMemo,
    isSavingMemo: computed(() => record().pendingMemo !== undefined),
    memoInputValue,
    memoError,
    memoConflict,
    resolveMemo,
    saveMemo,
    cancelEditingMemo,
    handleMemoKeydown,
  };
}

// src/tests/apps/secret/composables/useMemoEditor.spec.ts
//
// The memo editor of the recent-secret rows lives in one composable. The row
// variants only bind its state and handlers in their templates; the component
// specs (SecretLinksTableRowConsole, SecretLinksTableRowMemoFocus) cover that
// wiring.

import { useMemoEditor } from '@/apps/secret/composables/useMemoEditor';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import type { MemoSave } from '@/shared/stores/receiptListStore';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { nextTick, reactive } from 'vue';

function createRecord(overrides: Partial<RecentSecretRecord> = {}): RecentSecretRecord {
  return {
    id: 'rec-1',
    extid: 'receipt-extid-1',
    shortid: 'sec12345',
    secretExtid: 'secret-extid-1',
    hasPassphrase: false,
    ttl: 3600,
    createdAt: new Date(),
    isPreviewed: false,
    isRevealed: false,
    isBurned: false,
    isExpired: false,
    isDestroyed: false,
    source: 'api',
    originalRecord: {} as RecentSecretRecord['originalRecord'],
    ...overrides,
  };
}

function setup(overrides: Partial<RecentSecretRecord> = {}) {
  const record = reactive(createRecord(overrides)) as RecentSecretRecord;
  const save = vi.fn<(id: string, memo: string) => void>();
  const editor = useMemoEditor(() => record, save);
  return { record, save, editor };
}

function key(name: string, init: KeyboardEventInit = {}) {
  return new KeyboardEvent('keydown', { key: name, cancelable: true, ...init });
}

describe('useMemoEditor', () => {
  const attached: HTMLElement[] = [];

  afterEach(() => {
    attached.splice(0).forEach((el) => el.remove());
  });

  it.each([false, true])('restores review on remount (reply already arrived: %s)', async (settled) => {
    const dismissReview = vi.fn();
    const edit = { text: '', failed: true, dismissReview };
    const { record, save, editor } = setup({
      memo: 'other tab',
      pendingMemo: settled ? undefined : '',
      failedMemo: settled ? '' : undefined,
      memoSave: settled ? edit : { text: '', failed: false },
    });
    if (!settled) {
      record.pendingMemo = undefined;
      record.memoSave = edit;
      record.failedMemo = '';
    }
    await nextTick();
    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('');
    expect(editor.memoConflict.value).toEqual({ kind: 'changed', memo: 'other tab' });
    editor.saveMemo();
    expect(save).not.toHaveBeenCalled();
    await editor.resolveMemo('cancel');
    expect(dismissReview).toHaveBeenCalledOnce();
    expect(editor.displayedMemo.value).toBe('other tab');
  });

  it('opens with the accepted memo and saves the trimmed text once', async () => {
    const { save, editor } = setup({ memo: 'accepted memo' });

    await editor.startEditingMemo();
    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('accepted memo');

    editor.memoInputValue.value = '  changed memo  ';
    editor.saveMemo();
    // The blur that follows the close must not save a second time.
    editor.saveMemo();

    expect(editor.isEditingMemo.value).toBe(false);
    expect(save.mock.calls).toEqual([['rec-1', 'changed memo']]);
  });

  it('opens with the submitted memo while a save is pending', async () => {
    const { editor } = setup({ memo: 'accepted memo', pendingMemo: 'submitted memo' });

    await editor.startEditingMemo();

    expect(editor.memoInputValue.value).toBe('submitted memo');
  });

  it('displays the submitted memo and reports the save while it is pending', () => {
    const { record, editor } = setup({ memo: 'accepted memo' });
    expect(editor.displayedMemo.value).toBe('accepted memo');
    expect(editor.isSavingMemo.value).toBe(false);

    record.pendingMemo = 'submitted memo';
    expect(editor.displayedMemo.value).toBe('submitted memo');
    expect(editor.isSavingMemo.value).toBe(true);

    // A pending clear is a save too: nothing to display, still saving.
    record.pendingMemo = '';
    expect(editor.displayedMemo.value).toBe('');
    expect(editor.isSavingMemo.value).toBe(true);

    record.pendingMemo = undefined;
    record.memo = undefined;
    expect(editor.displayedMemo.value).toBe('');
    expect(editor.isSavingMemo.value).toBe(false);
  });

  it('reopens with the typed text when its save fails, and saves it again on request', async () => {
    const { record, save, editor } = setup({ memo: 'accepted memo' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'typed memo';
    editor.saveMemo();
    expect(editor.isEditingMemo.value).toBe(false);

    // The store reports the save as pending, then as failed.
    record.pendingMemo = 'typed memo';
    await nextTick();
    expect(editor.isEditingMemo.value).toBe(false);
    record.pendingMemo = undefined;
    record.failedMemo = 'typed memo';
    await nextTick();

    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('typed memo');
    expect(editor.displayedMemo.value).toBe('accepted memo');

    editor.saveMemo();
    expect(save).toHaveBeenCalledOnce();
    expect(editor.isEditingMemo.value).toBe(true);
    await editor.resolveMemo('save');
    expect(save.mock.calls).toEqual([
      ['rec-1', 'typed memo'],
      ['rec-1', 'typed memo'],
    ]);
  });

  it('leaves text that is being typed alone when an earlier save fails', async () => {
    const { record, editor } = setup({ memo: 'accepted memo', pendingMemo: 'first try' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second try';

    record.pendingMemo = undefined;
    record.failedMemo = 'first try';
    await nextTick();

    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('second try');
  });

  // The editor was opened again while the save was pending, so it opened with
  // the submitted text. Once that save has failed, the same text is a change
  // against the stored memo and has to go out again.
  it('sends unchanged text again when its save fails while the editor is open', async () => {
    const { record, save, editor } = setup({ memo: 'accepted memo', pendingMemo: 'typed memo' });
    await editor.startEditingMemo();
    expect(editor.memoInputValue.value).toBe('typed memo');

    record.pendingMemo = undefined;
    record.failedMemo = 'typed memo';
    await nextTick();
    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('typed memo');

    editor.saveMemo();
    expect(save).not.toHaveBeenCalled();
    await editor.handleMemoKeydown(key('Enter'));

    expect(editor.isEditingMemo.value).toBe(false);
    expect(save.mock.calls).toEqual([['rec-1', 'typed memo']]);
  });

  it.each(['replacement', ''])('retries failed %s even when a refresh showed that text', async (memo) => {
    const { record, save, editor } = setup({ memo: 'original' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = memo;
    await editor.resolveMemo('save');
    record.pendingMemo = memo;
    record.memo = memo;
    await nextTick();

    record.pendingMemo = undefined;
    record.failedMemo = memo;
    record.memoSave = { text: memo, failed: true };
    await nextTick();
    editor.saveMemo();
    expect(editor.isEditingMemo.value).toBe(true);
    expect(save).toHaveBeenCalledTimes(1);
    await editor.handleMemoKeydown(key('Enter'));
    expect(save.mock.calls).toEqual([[record.id, memo], [record.id, memo]]);
  });

  it('sends nothing when the open editor has the stored memo after a failed save', async () => {
    const { record, save, editor } = setup({ memo: 'accepted memo', pendingMemo: 'typed memo' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'accepted memo';

    record.pendingMemo = undefined;
    record.failedMemo = 'typed memo';
    await nextTick();
    editor.saveMemo();

    expect(save).not.toHaveBeenCalled();
  });

  it('drops the failed text on Escape: the next edit starts from the stored memo', async () => {
    const { record, save, editor } = setup({ memo: 'accepted memo' });
    record.failedMemo = 'typed memo';
    await nextTick();
    expect(editor.memoInputValue.value).toBe('typed memo');

    editor.handleMemoKeydown(key('Escape'));
    await nextTick();
    expect(editor.isEditingMemo.value).toBe(false);

    await editor.startEditingMemo();
    expect(editor.memoInputValue.value).toBe('accepted memo');
    expect(save).not.toHaveBeenCalled();
  });

  it('does not save text that is unchanged or already current', async () => {
    const { record, save, editor } = setup({ memo: 'accepted memo' });

    await editor.startEditingMemo();
    editor.memoInputValue.value = '  accepted memo ';
    editor.saveMemo();

    await editor.startEditingMemo();
    editor.memoInputValue.value = 'saved elsewhere';
    record.memo = 'saved elsewhere';
    editor.saveMemo();

    expect(save).not.toHaveBeenCalled();
  });

  it('saves on Enter and prevents the default action', async () => {
    const { save, editor } = setup({ memo: 'accepted memo' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'changed memo';

    const enter = key('Enter');
    await editor.handleMemoKeydown(enter);

    expect(enter.defaultPrevented).toBe(true);
    expect(save.mock.calls).toEqual([['rec-1', 'changed memo']]);
    expect(editor.isEditingMemo.value).toBe(false);
  });

  it('closes on Escape without saving', async () => {
    const { save, editor } = setup({ memo: 'accepted memo' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'discard this draft';

    const escape = key('Escape');
    await editor.handleMemoKeydown(escape);
    editor.saveMemo();

    expect(escape.defaultPrevented).toBe(false);
    expect(save).not.toHaveBeenCalled();
    expect(editor.isEditingMemo.value).toBe(false);
  });

  it('leaves Enter and Escape to the input method during composition', async () => {
    const { save, editor } = setup({ memo: 'accepted memo' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'memo 日本';

    const composing = key('Enter', { isComposing: true });
    await editor.handleMemoKeydown(composing);
    const legacy = key('Escape');
    Object.defineProperty(legacy, 'keyCode', { value: 229 });
    await editor.handleMemoKeydown(legacy);

    expect(composing.defaultPrevented).toBe(false);
    expect(save).not.toHaveBeenCalled();
    expect(editor.isEditingMemo.value).toBe(true);
  });

  it('returns focus to the memo button after a keyboard close', async () => {
    const { editor } = setup({ memo: 'accepted memo' });
    const input = document.createElement('input');
    const button = document.createElement('button');
    document.body.append(input, button);
    attached.push(input, button);
    editor.memoInputRef.value = { input };
    editor.memoButtonRef.value = button;

    await editor.startEditingMemo();
    expect(document.activeElement).toBe(input);

    const closing = editor.handleMemoKeydown(key('Escape'));
    // The row removes the focused input when the editor closes.
    input.remove();
    await closing;
    await nextTick();

    expect(document.activeElement).toBe(button);
  });
});

describe('useMemoEditor with overlapping edits', () => {
  it('keeps a draft on blur when the saved memo changes before the failure arrives', async () => {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second';
    editor.saveMemo();
    record.pendingMemo = 'second';
    record.memo = 'third';
    await nextTick();
    record.pendingMemo = undefined;
    record.failedMemo = 'second';
    await nextTick();

    editor.saveMemo();
    expect(save).toHaveBeenCalledTimes(1);
    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('second');
  });

  it('keeps an unsaved edit on blur if the memo was cleared elsewhere', async () => {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second';
    record.memo = undefined;
    editor.saveMemo();

    expect(save).not.toHaveBeenCalled();
    expect(editor.isEditingMemo.value).toBe(true);
    await editor.handleMemoKeydown(key('Escape'));
    expect(editor.displayedMemo.value).toBe('');
  });

  it.each(['blur', 'Enter'])('waits for a pending read before saving on %s', async (trigger) => {
    const { record, save, editor } = setup({ memo: 'first', memoRefresh: 'pending' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'local draft';
    if (trigger === 'blur') editor.saveMemo();
    else await editor.handleMemoKeydown(key('Enter'));
    expect(save).not.toHaveBeenCalled();

    record.memo = 'newer';
    record.memoRefresh = undefined;
    await nextTick();
    expect(save).not.toHaveBeenCalled();
    expect(editor.isEditingMemo.value).toBe(true);
    expect(editor.memoInputValue.value).toBe('local draft');
    await editor.resolveMemo('save');
    expect(save).toHaveBeenCalledExactlyOnceWith(record.id, 'local draft');
  });

  it('saves a deferred clear once if the memo is unchanged', async () => {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = '';
    record.memoRefresh = 'pending';
    editor.saveMemo();
    expect(save).not.toHaveBeenCalled();

    record.memoRefresh = undefined;
    await nextTick();
    expect(save).toHaveBeenCalledExactlyOnceWith(record.id, '');
    expect(editor.isEditingMemo.value).toBe(false);
  });

  it('does not queue a second draft over a refresh while the first save is pending', async () => {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second';
    editor.saveMemo();
    record.pendingMemo = 'second';
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'third';

    record.memo = 'another tab';
    editor.saveMemo();
    expect(save.mock.calls).toEqual([['rec-1', 'second']]);
    expect(editor.memoConflict.value).toEqual({ kind: 'changed', memo: 'another tab' });

    record.pendingMemo = undefined;
    record.failedMemo = 'second';
    await nextTick();
    expect(editor.memoInputValue.value).toBe('third');
    expect(editor.memoConflict.value).toEqual({ kind: 'changed', memo: 'another tab' });
    await editor.handleMemoKeydown(key('Enter'));
    expect(save).toHaveBeenLastCalledWith('rec-1', 'third');
  });

  it('protects a later clear after the pending memo was confirmed', async () => {
    const { record, save, editor } = setup();
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'first';
    editor.saveMemo();
    record.pendingMemo = 'first';
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second';

    record.memo = 'first';
    record.pendingMemo = undefined;
    await nextTick();
    expect(editor.memoConflict.value).toBeUndefined();
    record.memo = undefined;
    await nextTick();
    editor.saveMemo();

    expect(save.mock.calls).toEqual([['rec-1', 'first']]);
    expect(editor.memoConflict.value).toEqual({ kind: 'changed', memo: '' });
    expect(editor.memoInputValue.value).toBe('second');
    expect(editor.isEditingMemo.value).toBe(true);
  });

  it.each([false, true])('recognizes a normalized save before blur (refresh: %s)', async (refresh) => {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'two  spaces';
    editor.saveMemo();
    record.pendingMemo = 'two  spaces';
    const pending = reactive<MemoSave>({ text: 'two  spaces', failed: false });
    record.memoSave = pending;
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'next';

    pending.confirmed = 'two spaces';
    record.memo = 'two spaces';
    record.pendingMemo = undefined;
    record.memoSave = undefined;
    await nextTick();
    if (refresh) record.memo = 'first';
    editor.saveMemo();

    expect(editor.isEditingMemo.value).toBe(refresh);
    expect(save).toHaveBeenCalledTimes(refresh ? 1 : 2);
    if (refresh) expect(editor.memoConflict.value).toEqual({ kind: 'changed', memo: 'first' });
    else expect(save).toHaveBeenLastCalledWith('rec-1', 'next');
  });

  async function editWhileThirdMemoIsPending() {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second';
    editor.saveMemo();
    record.pendingMemo = 'second';
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'third';
    editor.saveMemo();
    record.pendingMemo = 'third';

    record.memo = 'second';
    record.memoSave = { text: 'third', failed: false, confirmed: 'second' };
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'fourth';
    return { record, save, editor };
  }

  it('saves on blur after an earlier edit in the queue is confirmed', async () => {
    const { save, editor } = await editWhileThirdMemoIsPending();
    editor.saveMemo();

    expect(editor.isEditingMemo.value).toBe(false);
    expect(save.mock.calls).toEqual([
      ['rec-1', 'second'],
      ['rec-1', 'third'],
      ['rec-1', 'fourth'],
    ]);
  });

  it('protects a refresh back to the original memo after an earlier save succeeds', async () => {
    const { record, save, editor } = await editWhileThirdMemoIsPending();
    record.memo = 'first';
    editor.saveMemo();
    expect(editor.memoConflict.value).toEqual({ kind: 'changed', memo: 'first' });
    expect(editor.isEditingMemo.value).toBe(true);
    expect(save).toHaveBeenCalledTimes(2);
  });

  it.each(['first', 'third'])('can retry a failed queued edit to "%s"', async (draft) => {
    const { record, save, editor } = setup({ memo: 'first' });
    await editor.startEditingMemo();
    editor.memoInputValue.value = 'second';
    editor.saveMemo();
    record.pendingMemo = 'second';
    await editor.startEditingMemo();
    editor.memoInputValue.value = draft;
    editor.saveMemo();
    record.pendingMemo = draft;
    record.memo = 'second';
    const pending = reactive<MemoSave>({ text: draft, failed: false, confirmed: 'second' });
    record.memoSave = pending;
    await nextTick();

    pending.failed = true;
    record.pendingMemo = undefined;
    record.failedMemo = draft;
    await nextTick();
    expect(editor.memoConflict.value).toEqual({ kind: 'unconfirmed' });
    editor.saveMemo();
    expect(save).toHaveBeenCalledTimes(2);
    expect(editor.memoInputValue.value).toBe(draft);
    await editor.handleMemoKeydown(key('Enter'));
    expect(save.mock.calls).toEqual([
      ['rec-1', 'second'],
      ['rec-1', draft],
      ['rec-1', draft],
    ]);
  });
});

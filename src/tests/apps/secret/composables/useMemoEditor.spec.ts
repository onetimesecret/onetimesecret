// src/tests/apps/secret/composables/useMemoEditor.spec.ts
//
// The memo editor of the recent-secret rows lives in one composable. The row
// variants only bind its state and handlers in their templates; the component
// specs (SecretLinksTableRowConsole, SecretLinksTableRowMemoFocus) cover that
// wiring.

import { useMemoEditor } from '@/apps/secret/composables/useMemoEditor';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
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
    editor.memoInputRef.value = input;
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

// src/tests/apps/secret/components/guestReceiptStatus.spec.ts

import RecentSecretsTable from '@/apps/secret/components/RecentSecretsTable.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { SupersededBurnError, useReceiptStore } from '@/shared/stores/receiptStore';
import { captureAppLogs } from '@/tests/utils/appLogs';
import { mockReceiptRecord } from '@tests/fixtures/receipt.fixture';
import { createRealI18n, setupTestPinia } from '@tests/setup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { readFileSync } from 'node:fs';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const endpoint = '/api/v3/guest/receipts';
const retry = '[data-testid="receipt-list-retry"]';
const revealed = {
  records: [{ identifier: 'receipt-a', shortid: 'a', secret_shortid: 'a', is_revealed: true }],
  count: 1,
};

function addReceipt(id: string) {
  useLocalReceiptStore().addReceipt({
    id,
    receiptExtid: `receipt-${id}`,
    receiptShortid: id,
    secretExtid: `secret-${id}`,
    secretShortid: id,
    ttl: 300,
    shareDomain: null,
    hasPassphrase: false,
    createdAt: Date.now(),
  });
}

enableAutoUnmount(afterEach);
let setup: Awaited<ReturnType<typeof setupTestPinia>>;
let mock: AxiosMockAdapter;

beforeEach(async () => {
  captureAppLogs();
  vi.stubGlobal(
    'IntersectionObserver',
    class {
      observe() {}
      disconnect() {}
    }
  );
  sessionStorage.clear();
  setup = await setupTestPinia({ autoInit: false });
  mock = setup.axiosMock as AxiosMockAdapter;
  useBootstrapStore().authStatus = 'anonymous';
  addReceipt('a');
});

afterEach(() => {
  sessionStorage.clear();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

function delayFailedCheck() {
  let fail!: () => void;
  const response = new Promise<[number, object]>((resolve) => {
    fail = () => resolve([503, {}]);
  });
  mock.onPost(endpoint).replyOnce(() => response);
  return fail;
}

async function showTable() {
  const en = JSON.parse(readFileSync('generated/locales/en.json', 'utf8'));
  const wrapper = mount(RecentSecretsTable, {
    attachTo: document.body,
    global: {
      plugins: [setup.pinia, createRealI18n({ en })],
      provide: { api: setup.api },
      stubs: { OIcon: true, RouterLink: true },
    },
  });
  await flushPromises();
  await vi.dynamicImportSettled();
  wrapper.get('h2').element.scrollIntoView = vi.fn();
  return wrapper;
}

describe('guest receipt read recovery', () => {
  async function reopenWithBlockedReads() {
    useLocalReceiptStore().updateMemo('a', 'earlier');
    await flushPromises();
    const storage = Object.getPrototypeOf(sessionStorage) as Storage;
    const read = storage.getItem;
    const blocked = vi.spyOn(storage, 'getItem').mockImplementation(function (this: Storage, key) {
      if (key === 'onetimeReceiptCache') throw new DOMException('unavailable', 'SecurityError');
      return read.call(this, key);
    });
    setup = await setupTestPinia({ autoInit: false });
    useBootstrapStore().authStatus = 'anonymous';
    mock = setup.axiosMock as AxiosMockAdapter;
    return blocked;
  }

  it('offers a read retry instead of an empty list before and after dismissing a new receipt', async () => {
    const blocked = await reopenWithBlockedReads();
    mock.onPost(endpoint).reply(200, revealed);
    const table = await showTable();
    const warning = table.get('[role="alert"]');
    const retrySave = '[data-testid="receipt-save-retry"]';
    expect(table.text()).not.toContain('No recent secrets');
    expect(warning.text()).toContain('earlier receipts');
    expect(table.get(retrySave).text()).toBe('Retry loading receipts');

    addReceipt('b');
    await vi.dynamicImportSettled();
    await flushPromises();
    expect(warning.text()).toContain('earlier receipts');
    expect(warning.text()).toContain('only the receipts shown');
    expect(warning.text()).toContain('reload');
    expect(table.get(retrySave).text()).toBe('Retry saving receipts');
    const dismiss = table.get<HTMLButtonElement>('button[aria-label="Dismiss"]');
    expect(dismiss.attributes('aria-describedby')).toBe(warning.attributes('id'));
    dismiss.element.focus();
    await dismiss.trigger('click');
    await flushPromises();
    expect(table.findAll('li')).toHaveLength(0);
    expect(table.text()).not.toContain('No recent secrets');
    expect(table.get('[data-testid="recent-count-status"]').text()).toBe('');
    const button = table.get(retrySave);
    expect(button.text()).toBe('Retry loading receipts');
    expect(button.attributes('aria-describedby')).toBe(warning.attributes('id'));
    expect(document.activeElement).toBe(button.element);
    await button.trigger('click');
    expect(document.activeElement).toBe(button.element);
    expect(mock.history.post).toHaveLength(0);

    blocked.mockRestore();
    await button.trigger('click');
    await vi.dynamicImportSettled();
    await flushPromises();
    expect(warning.text()).toBe('');
    expect(table.get('li').text()).toContain('earlier');
    expect(table.get('li').text()).toContain('REVEALED');
    expect(document.activeElement).toBe(table.get('h2').element);
    expect(mock.history.post).toHaveLength(1);
  });

  it('keeps the earlier receipt number and checks its status when storage recovers', async () => {
    const blocked = await reopenWithBlockedReads();
    mock.onPost(endpoint).reply(200, {
      records: [...revealed.records, { identifier: 'receipt-b', shortid: 'b', secret_shortid: 'b' }],
      count: 2,
    });

    const table = await showTable();
    addReceipt('b');
    await vi.dynamicImportSettled();
    await flushPromises();
    expect(table.get('li [aria-label*="#"]').attributes('aria-label')).toContain('#b-1');
    blocked.mockRestore();
    await table.get('[data-testid="receipt-save-retry"]').trigger('click');
    await vi.dynamicImportSettled();
    await flushPromises();
    const rows = table.findAll('li');
    expect(rows).toHaveLength(2);
    expect(rows[0].get('[aria-label*="#"]').attributes('aria-label')).toContain('#2');
    expect(rows[1].get('[aria-label*="#"]').attributes('aria-label')).toContain('#1');
    expect(rows[1].text()).toContain('earlier');
    expect(rows[1].text()).toContain('REVEALED');
    expect(mock.history.post).toHaveLength(1);
  });

  it('keeps recovered receipts through the second click of a double-click', async () => {
    const blocked = await reopenWithBlockedReads();
    mock.onPost(endpoint).reply(200, revealed);
    const table = await showTable();
    addReceipt('b');
    await vi.dynamicImportSettled();
    await flushPromises();
    blocked.mockRestore();

    const clickDismiss = (detail: number) =>
      table
        .get('button[aria-label="Dismiss"]')
        .element.dispatchEvent(new MouseEvent('click', { detail }));
    clickDismiss(1);
    await vi.dynamicImportSettled();
    await flushPromises();
    expect(table.get('li').text()).toContain('earlier');
    clickDismiss(2);
    await flushPromises();
    expect(table.findAll('li')).toHaveLength(1);
    expect(sessionStorage.getItem('onetimeReceiptCache')).toContain('earlier');

    // A separate activation can still dismiss the recovered list.
    clickDismiss(1);
    await flushPromises();
    expect(sessionStorage.getItem('onetimeReceiptCache')).toBeNull();
  });

  it('returns focus to the heading when a status reply recovers the list under Dismiss', async () => {
    const blocked = await reopenWithBlockedReads();
    const table = await showTable();
    const preview = {
      identifier: 'receipt-b',
      shortid: 'b',
      secret_shortid: 'b',
      is_previewed: true,
    };
    addReceipt('b');
    await vi.dynamicImportSettled();
    await flushPromises();

    let finish!: () => void;
    const response = new Promise<[number, object]>((resolve) => {
      finish = () => resolve([200, { records: [preview], count: 1 }]);
    });
    mock.onPost(endpoint).replyOnce(() => response);
    mock.onPost(endpoint).reply(200, { records: [preview, ...revealed.records], count: 2 });
    const check = useLocalReceiptStore().refreshReceiptStatuses();
    const dismiss = table.get<HTMLButtonElement>('button[aria-label="Dismiss"]');
    dismiss.element.focus();
    expect(document.activeElement).toBe(dismiss.element);
    blocked.mockRestore();
    finish();
    await check;
    await flushPromises();

    expect(table.findAll('li')).toHaveLength(2);
    expect(table.get('h2').element.matches(':focus')).toBe(true);
  });
});

describe('guest receipt storage', () => {
  function blockDismissal() {
    const storage = Object.getPrototypeOf(sessionStorage) as Storage;
    const remove = storage.removeItem;
    return vi.spyOn(storage, 'removeItem').mockImplementation(function (this: Storage, key) {
      if (key === 'onetimeReceiptCache') throw new DOMException('unavailable', 'SecurityError');
      remove.call(this, key);
    });
  }

  it('warns when dismissed receipts can return and keeps focus on retry until removed', async () => {
    mock.onPost(endpoint).reply(200, revealed);
    const store = useLocalReceiptStore();
    store.updateMemo('a', 'first memo');
    addReceipt('b');
    store.updateMemo('b', 'second memo');
    const table = await showTable();
    const key = 'onetimeReceiptCache';
    const original = sessionStorage.getItem(key);
    expect(original).toContain('second memo');
    const blocked = blockDismissal();
    const warning = table.get('[role="alert"]');
    const scroll = vi.fn();
    warning.element.parentElement!.scrollIntoView = scroll;
    const dismiss = table.get<HTMLButtonElement>('button[aria-label="Dismiss"]');
    dismiss.element.focus();
    await dismiss.trigger('click');
    await flushPromises();

    expect(scroll).toHaveBeenCalledWith({ block: 'nearest' });
    expect(warning.text()).toContain('reload');
    expect(table.text()).not.toContain('No recent secrets');
    expect(table.get('[data-testid="recent-count-status"]').text()).toBe('');
    expect(table.findAll('li')).toHaveLength(0);
    const button = table.get('[data-testid="receipt-save-retry"]');
    expect(button.text()).toBe('Retry dismissal');
    expect(button.attributes('aria-describedby')).toBe(warning.attributes('id'));
    expect(document.activeElement).toBe(button.element);
    const firstWarning = warning.get('span').element;
    await button.trigger('click');
    expect(warning.get('span').element).not.toBe(firstWarning);
    expect(document.activeElement).toBe(button.element);
    expect(sessionStorage.getItem(key)).toBe(original);

    blocked.mockRestore();
    await button.trigger('click');
    await flushPromises();
    expect(sessionStorage.getItem(key)).toBeNull();
    expect(warning.text()).toBe('');
    expect(table.text()).toContain('No recent secrets');
    expect(document.activeElement).toBe(table.get('h2').element);
    expect(mock.history.post).toHaveLength(1);
  });

  it('retries with only the new receipts if a save also fails after dismissal', async () => {
    mock.onPost(endpoint).reply(200, revealed);
    const table = await showTable();
    const blocked = blockDismissal();
    await table.get('button[aria-label="Dismiss"]').trigger('click');
    const storage = Object.getPrototypeOf(sessionStorage) as Storage;
    const writes = vi.spyOn(storage, 'setItem').mockImplementation(() => {
      throw new DOMException('quota', 'QuotaExceededError');
    });
    addReceipt('b');
    await flushPromises();
    const warning = table.get('[role="alert"]');
    expect(warning.text()).toMatch(/dismiss/i);
    expect(warning.text()).toContain('save');
    const button = table.get('[data-testid="receipt-save-retry"]');
    expect(button.text()).toBe('Retry saving receipts');
    writes.mockRestore();
    blocked.mockRestore();
    await button.trigger('click');
    expect(warning.text()).toBe('');
    expect(JSON.parse(sessionStorage.getItem('onetimeReceiptCache') ?? '[]')).toMatchObject([
      { id: 'b' },
    ]);
    expect(table.findAll('li')).toHaveLength(1);
  });

  it('skips the warning when the list watcher successfully retries the removal', async () => {
    mock.onPost(endpoint).reply(200, revealed);
    const table = await showTable();
    const storage = Object.getPrototypeOf(sessionStorage) as Storage;
    vi.spyOn(storage, 'removeItem').mockImplementationOnce(() => {
      throw new DOMException('unavailable', 'SecurityError');
    });
    const dismiss = table.get<HTMLButtonElement>('button[aria-label="Dismiss"]');
    dismiss.element.focus();
    await dismiss.trigger('click');
    await flushPromises();
    expect(sessionStorage.getItem('onetimeReceiptCache')).toBeNull();
    expect(table.get('[role="alert"]').text()).toBe('');
    expect(document.activeElement).toBe(table.get('h2').element);
  });

  it('drops the guest retry on sign-in even if removal is still blocked', async () => {
    mock.onPost(endpoint).reply(200, revealed);
    const table = await showTable();
    blockDismissal();
    await table.get('button[aria-label="Dismiss"]').trigger('click');
    const store = useLocalReceiptStore();
    expect(store.dismissFailed).toBe(true);
    useBootstrapStore().authStatus = 'authenticated';
    await flushPromises();
    expect(store.dismissFailed).toBe(false);
    useBootstrapStore().authStatus = 'anonymous';
    await flushPromises();
    expect(table.find('[data-testid="receipt-save-retry"]').exists()).toBe(false);
  });

  it('retries a guest save independently of a failed status check', async () => {
    mock.onPost(endpoint).reply(503);
    const table = await showTable();
    const save = '[data-testid="receipt-save-retry"]';
    expect(table.find(save).exists()).toBe(false);
    const store = useLocalReceiptStore();
    const key = 'onetimeReceiptCache';
    const original = sessionStorage.getItem(key);
    const storage = Object.getPrototypeOf(sessionStorage) as Storage;
    const write = storage.setItem;
    const full = vi.spyOn(storage, 'setItem').mockImplementation(function (
      this: Storage,
      name: string,
      value: string
    ) {
      if (name === key) throw new DOMException('quota', 'QuotaExceededError');
      write.call(this, name, value);
    });

    store.updateMemo('a', 'updated');
    await flushPromises();
    const button = table.get(save);
    const warning = table.get('[role="alert"]');
    expect(warning.text()).toContain('reload');
    expect(button.attributes('aria-describedby')).toBe(warning.attributes('id'));
    addReceipt('b');
    await flushPromises();
    expect(table.findAll('li')).toHaveLength(2);
    expect(table.text()).toContain('updated');
    expect(sessionStorage.getItem(key)).toBe(original);
    (button.element as HTMLButtonElement).focus();
    await button.trigger('click');
    expect(document.activeElement).toBe(table.get(save).element);
    expect(warning.text()).toContain('still unsaved');
    expect(sessionStorage.getItem(key)).toBe(original);

    full.mockRestore();
    await button.trigger('click');
    await flushPromises();
    expect(table.find(save).exists()).toBe(false);
    expect(document.activeElement).toBe(table.get('h2').element);
    expect(table.find(retry).exists()).toBe(true);
    expect(mock.history.post).toHaveLength(1);
    const saved = JSON.parse(sessionStorage.getItem(key) ?? '[]');
    expect(saved).toMatchObject([{ id: 'b' }, { id: 'a', memo: 'updated' }]);
    expect(saved[0]).not.toHaveProperty('secretExtid');
  });
});

describe('guest receipt status checks', () => {
  async function leaveBeforeBurnReply() {
    useBootstrapStore().site_host = 'localhost';
    const store = useReceiptStore();
    store.setApiMode('public');
    store.record = { ...mockReceiptRecord, identifier: 'receipt-a', key: 'receipt-a' };
    let loseReply!: () => void;
    const response = new Promise<[number, object]>((_, reject) => {
      loseReply = () => reject(new Error('Network Error'));
    });
    mock.onPost('/api/v3/guest/receipt/receipt-a/burn').replyOnce(() => response);
    const request = store.burn('receipt-a');
    store.$reset();
    store.setApiMode('authenticated');
    const table = await showTable();
    expect(table.get('li').text()).toContain('NEW');
    expect(table.get('li').text()).toContain('COPY');
    return { table, loseReply, request };
  }

  const active = { identifier: 'receipt-a', shortid: 'a', secret_shortid: 'a', is_burned: false };

  it('ignores an active status read started before the burn reply was lost', async () => {
    let finish!: () => void;
    const early = new Promise<[number, object]>((resolve) => {
      finish = () => resolve([200, { records: [active], count: 1 }]);
    });
    mock.onPost(endpoint).replyOnce(() => early);
    const { table, loseReply, request } = await leaveBeforeBurnReply();
    mock.onPost(endpoint).replyOnce(503);
    loseReply();
    await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
    await flushPromises();
    finish();
    await flushPromises();
    expect(table.get('li').text()).toContain('UNKNOWN');
    expect(table.get('li').text()).not.toMatch(/COPY|OPEN/);
    expect(table.get(retry).attributes('aria-disabled')).not.toBe('true');
  });

  it('does not check or recreate a dismissed receipt after losing the burn reply', async () => {
    mock.onPost(endpoint).replyOnce(200, { records: [active], count: 1 });
    const { table, loseReply, request } = await leaveBeforeBurnReply();
    useLocalReceiptStore().clearReceipts();
    loseReply();
    await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
    await flushPromises();
    expect(mock.history.post).toHaveLength(2);
    expect(table.find('li').exists()).toBe(false);
  });

  it('checks again after Back loses a burn reply and retires the burned link', async () => {
    mock.onPost(endpoint).replyOnce(200, { records: [active], count: 1 });
    mock.onPost(endpoint).replyOnce(200, { records: [{ ...active, is_burned: true }], count: 1 });
    const { table, loseReply, request } = await leaveBeforeBurnReply();
    loseReply();
    await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
    await flushPromises();
    expect(table.get('li').text()).toContain('BURNED');
    expect(table.get('li').text()).not.toMatch(/COPY|OPEN/);
    expect(mock.history.post.map((r) => r.url)).toEqual([
      '/api/v3/guest/receipt/receipt-a/burn',
      endpoint,
      endpoint,
    ]);
    expect(useReceiptStore().record).toBeNull();
    expect(useLocalReceiptStore().localReceipts[0].isBurned).toBe(true);
  });

  it('withholds only the uncertain link until retry confirms it is still active', async () => {
    mock.onPost(endpoint).replyOnce(200, { records: [active], count: 1 });
    const { table, loseReply, request } = await leaveBeforeBurnReply();
    const fail = delayFailedCheck();
    addReceipt('b');
    loseReply();
    await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
    await flushPromises();
    const uncertain = () => table.findAll('li')[1].text();
    expect(uncertain()).toContain('UNKNOWN');
    expect(uncertain()).not.toMatch(/COPY|OPEN/);
    expect(JSON.parse(mock.history.post[2].data).identifiers).toEqual(['receipt-a']);
    fail();
    await flushPromises();
    expect(uncertain()).not.toMatch(/COPY|OPEN/);
    expect(table.findAll('li')[0].text()).toContain('COPY');
    expect(table.findAll('li')[0].text()).toContain('NEW');
    mock.onPost(endpoint).replyOnce(200, { records: [], count: 0 });
    await table.get(retry).trigger('click');
    await flushPromises();
    expect(uncertain()).not.toMatch(/COPY|OPEN/);
    const other = { ...active, identifier: 'receipt-b' };
    const incomplete = { ...active, is_burned: undefined };
    mock.onPost(endpoint).replyOnce(200, { records: [other, incomplete], count: 2 });
    await table.get(retry).trigger('click');
    await flushPromises();
    expect(uncertain()).not.toMatch(/COPY|OPEN/);
    mock.onPost(endpoint).replyOnce(200, { records: [other, active], count: 2 });
    await table.get(retry).trigger('click');
    await flushPromises();
    expect(uncertain()).toContain('NEW');
    expect(uncertain()).toContain('COPY');
    expect(uncertain()).toContain('OPEN');
    expect(table.find(retry).exists()).toBe(false);
  });

  it('flags an outdated row on return and retries without losing it or changing a new link', async () => {
    mock.onPost(endpoint).replyOnce(200, {
      records: [{ identifier: 'receipt-a', shortid: 'a', secret_shortid: 'a' }],
      count: 1,
    });
    mock.onPost(endpoint).replyOnce(503);
    mock.onPost(endpoint).replyOnce(200, 'unexpected');
    mock.onPost(endpoint).reply(200, {
      records: [...revealed.records, { identifier: 'receipt-b', shortid: 'b', secret_shortid: 'b' }],
      count: 2,
    });
    const table = await showTable();
    expect(table.get('li').text()).toContain('NEW');
    expect(table.find(retry).exists()).toBe(false);
    const message = table.get('[role="status"][id$="-message"]').element;

    document.dispatchEvent(new Event('visibilitychange'));
    await flushPromises();
    expect(table.get('li').text()).toContain('UNKNOWN');
    expect(message.textContent).toContain('already have been used');
    table.get('h2').element.scrollIntoView = vi.fn();
    const button = table.get(retry);
    expect(button.attributes('aria-describedby')).toBe(message.id);
    (button.element as HTMLButtonElement).focus();
    await Promise.all([button.trigger('click'), button.trigger('click')]);
    await flushPromises();
    expect(mock.history.post).toHaveLength(3);
    expect(table.get('li').text()).toContain('UNKNOWN');

    addReceipt('b');
    await flushPromises();
    const rows = () => table.findAll('li').map((row) => row.text());
    expect(rows()).toEqual([expect.stringContaining('NEW'), expect.stringContaining('UNKNOWN')]);
    await button.trigger('click');
    await flushPromises();
    expect(rows()).toEqual([expect.stringContaining('NEW'), expect.stringContaining('REVEALED')]);
    expect(table.find(retry).exists()).toBe(false);
    expect(document.activeElement).toBe(table.get('h2').element);
  });

  it('ignores a late failed retry when a newer tab return checked the link', async () => {
    mock.onPost(endpoint).replyOnce(503);
    const fail = delayFailedCheck();
    mock.onPost(endpoint).reply(200, {
      records: [{ identifier: 'receipt-a', shortid: 'a', secret_shortid: 'a' }],
      count: 1,
    });
    const table = await showTable();
    await table.get(retry).trigger('click');
    await flushPromises();
    expect(table.get(retry).attributes('aria-disabled')).toBe('true');
    document.dispatchEvent(new Event('visibilitychange'));
    await flushPromises();
    expect(table.find(retry).exists()).toBe(false);
    fail();
    await flushPromises();
    expect(table.get('li').text()).toContain('NEW');
    expect(table.find(retry).exists()).toBe(false);
  });

  it('keeps confirmed outcomes and excludes new rows from a pending check', async () => {
    useLocalReceiptStore().markReceiptBurned('receipt-a');
    addReceipt('b');
    const fail = delayFailedCheck();
    const table = await showTable();
    expect(mock.history.post).toHaveLength(1);
    addReceipt('c');
    fail();
    await flushPromises();
    const rows = table.findAll('li').map((row) => row.text());
    expect(rows).toEqual([
      expect.stringContaining('NEW'),
      expect.stringContaining('UNKNOWN'),
      expect.stringContaining('BURNED'),
    ]);
    useLocalReceiptStore().markAsRevealed('secret-b');
    await flushPromises();
    expect(table.find(retry).exists()).toBe(false);
  });

  it('keeps only the omitted row unknown after a partial retry', async () => {
    addReceipt('b');
    mock.onPost(endpoint).replyOnce(503);
    mock.onPost(endpoint).replyOnce(200, revealed);
    mock.onPost(endpoint).reply(200, {
      records: [{ identifier: 'receipt-b', shortid: 'b', secret_shortid: 'b' }],
      count: 1,
    });
    const table = await showTable();
    await table.get(retry).trigger('click');
    await flushPromises();
    const rows = table.findAll('li').map((row) => row.text());
    expect(rows).toEqual([expect.stringContaining('UNKNOWN'), expect.stringContaining('REVEALED')]);
    await table.get(retry).trigger('click');
    await flushPromises();
    expect(table.find(retry).exists()).toBe(false);
    expect(table.get('li').text()).toContain('NEW');
  });

  it('releases a superseded retry without letting it unlock a newer retry', async () => {
    mock.onPost(endpoint).replyOnce(503);
    const failOld = delayFailedCheck();
    mock.onPost(endpoint).replyOnce(200, {
      records: [{ identifier: 'receipt-a', shortid: 'a', secret_shortid: 'a' }],
      count: 1,
    });
    mock.onPost(endpoint).replyOnce(503);
    const failNew = delayFailedCheck();
    const table = await showTable();
    await table.get(retry).trigger('click');
    await flushPromises();
    document.dispatchEvent(new Event('visibilitychange'));
    await flushPromises();
    expect(table.find(retry).exists()).toBe(false);

    vi.spyOn(Date, 'now').mockReturnValue(Date.now() + 6000);
    document.dispatchEvent(new Event('visibilitychange'));
    await flushPromises();
    const button = table.get(retry);
    expect(button.attributes('aria-disabled')).toBe('false');
    await button.trigger('click');
    await flushPromises();
    failOld();
    await flushPromises();
    expect(button.attributes('aria-disabled')).toBe('true');
    failNew();
    await flushPromises();
    expect(button.attributes('aria-disabled')).toBe('false');
  });

  it('recovers a failed initial check in the background', async () => {
    mock.onPost(endpoint).replyOnce(503);
    mock.onPost(endpoint).reply(200, revealed);
    const table = await showTable();
    expect(table.get('li').text()).toContain('UNKNOWN');
    expect(table.find(retry).exists()).toBe(true);

    document.dispatchEvent(new Event('visibilitychange'));
    await flushPromises();
    expect(table.get('li').text()).toContain('REVEALED');
    expect(table.find(retry).exists()).toBe(false);
  });
});

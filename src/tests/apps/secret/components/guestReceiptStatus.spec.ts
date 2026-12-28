// src/tests/apps/secret/components/guestReceiptStatus.spec.ts

import RecentSecretsTable from '@/apps/secret/components/RecentSecretsTable.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { captureAppLogs } from '@/tests/utils/appLogs';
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
describe('guest receipt status checks', () => {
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
    return wrapper;
  }

  it('keeps the earlier receipt number and checks its status when storage recovers', async () => {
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
    table.get('h2').element.scrollIntoView = vi.fn();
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

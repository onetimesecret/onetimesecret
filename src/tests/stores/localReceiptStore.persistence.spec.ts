// src/tests/stores/localReceiptStore.persistence.spec.ts
//
// RISK-2026-08-14-M10 (QA): sessionStorage round trips for the guest receipt
// cache, run against the real sessionStorage global (jsdom's on Node 22,
// Node's own on Node 25+; see sessionStoragePrototype) and the real
// auth/bootstrap stores (localReceiptStore.spec.ts mocks both).
//
// Covers what that spec does not:
// - a cache written by the previous release (secretExtid, an unknown field,
//   status flags, a memo, an expired entry) is scrubbed on load, before any
//   later write;
// - an already-normalized cache is not rewritten on load;
// - a failed rewrite keeps the loaded list and the next write scrubs storage;
// - a reload drops the in-memory secret identifier but keeps everything the
//   status refresh and the receipt link need;
// - addReceipt follows the real auth status, matching the source
//   useRecentSecrets lists from (local unless fully authenticated).

import { loggingService } from '@/services/logging.service';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import type { LocalReceipt } from '@/types/ui/local-receipt';
import { setupTestPinia } from '@tests/setup';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { nextTick } from 'vue';

const STORAGE_KEY = 'onetimeReceiptCache';
const HOUR = 3600;

type AuthStatus = 'anonymous' | 'authenticated' | 'mfa_pending';

/** A fresh page: new pinia and stores, same sessionStorage. */
async function loadPage(authStatus: AuthStatus = 'anonymous') {
  const { axiosMock } = await setupTestPinia({ autoInit: false });
  useBootstrapStore().authStatus = authStatus;
  return { store: useLocalReceiptStore(), axiosMock: axiosMock as AxiosMockAdapter };
}

function receipt(id: string, overrides: Partial<LocalReceipt> = {}): LocalReceipt {
  return {
    id,
    receiptExtid: `receipt-${id}`,
    receiptShortid: `r-${id}`.slice(0, 8),
    secretExtid: `bearer-${id}`,
    secretShortid: `s-${id}`.slice(0, 8),
    shareDomain: null,
    hasPassphrase: false,
    ttl: HOUR,
    createdAt: Date.now(),
    ...overrides,
  };
}

function storedRaw(): string | null {
  return sessionStorage.getItem(STORAGE_KEY);
}

function storedEntries(): Record<string, unknown>[] {
  return JSON.parse(storedRaw() ?? '[]');
}

/**
 * The prototype that really serves `sessionStorage.setItem`.
 *
 * Not `Storage.prototype`: on Node 25+ (CI runs .node-version, 26) Node
 * defines its own `sessionStorage` global, and vitest's jsdom environment only
 * replaces globals Node already has when they are on its KEYS list, which has
 * `Storage` but not `sessionStorage`. `Storage` is then jsdom's class while
 * `sessionStorage` is Node's object, so a spy on `Storage.prototype` sees no
 * call at all (on Node 22 the two agree, which is why it passed locally).
 */
function sessionStoragePrototype(): Storage {
  return Object.getPrototypeOf(sessionStorage) as Storage;
}

/** Spy on sessionStorage writes, wherever its setItem lives. */
function spyOnSessionSetItem() {
  return vi.spyOn(sessionStoragePrototype(), 'setItem');
}

/**
 * Prove a setItem spy intercepts sessionStorage writes, so a "not called"
 * assertion cannot pass only because the spy is on the wrong object.
 */
function expectInterceptsSessionWrites(setItem: ReturnType<typeof spyOnSessionSetItem>) {
  sessionStorage.setItem('qa-spy-probe', '1');
  expect(setItem).toHaveBeenCalledWith('qa-spy-probe', '1');
  sessionStorage.removeItem('qa-spy-probe');
}

describe('localReceiptStore sessionStorage persistence (M10)', () => {
  beforeEach(() => {
    sessionStorage.clear();
  });

  afterEach(() => {
    sessionStorage.clear();
    vi.restoreAllMocks();
  });

  describe('a cache written by the previous release', () => {
    const now = Date.now();
    const legacyCache = [
      {
        ...receipt('live-a', { createdAt: now - 60_000, memo: 'for Sam' }),
        isPreviewed: true,
        // A field the stored schema does not know about.
        legacyNote: 'unknown-field-value',
      },
      { ...receipt('live-b', { shareDomain: 'secrets.example.com', hasPassphrase: true }) },
      // Expired an hour ago.
      { ...receipt('expired', { createdAt: now - 2 * HOUR * 1000, ttl: HOUR }) },
    ];

    beforeEach(() => {
      sessionStorage.setItem(STORAGE_KEY, JSON.stringify(legacyCache));
    });

    it('lists the live entries without their secret identifiers', async () => {
      const { store } = await loadPage();

      expect(store.localReceipts.map((r) => r.id)).toEqual(['live-a', 'live-b']);
      for (const r of store.localReceipts) {
        expect(r).not.toHaveProperty('secretExtid');
        expect(r).not.toHaveProperty('legacyNote');
      }
      // What the list, the status refresh and the receipt link rely on survives.
      expect(store.localReceipts[0]).toMatchObject({
        receiptExtid: 'receipt-live-a',
        memo: 'for Sam',
        isPreviewed: true,
      });
      expect(store.localReceipts[1]).toMatchObject({
        shareDomain: 'secrets.example.com',
        hasPassphrase: true,
      });
    });

    it('rewrites storage on load, before any later write', async () => {
      await loadPage();

      const raw = storedRaw()!;
      expect(raw).not.toContain('secretExtid');
      expect(raw).not.toContain('bearer-');
      expect(raw).not.toContain('legacyNote');
      expect(storedEntries().map((r) => r.id)).toEqual(['live-a', 'live-b']);
    });
  });

  it('does not rewrite a cache that is already in the stored form', async () => {
    const { store: first } = await loadPage();
    first.addReceipt(receipt('one'));
    await nextTick();
    const normalized = storedRaw();
    expect(normalized).not.toBeNull();

    const setItem = spyOnSessionSetItem();
    const { store } = await loadPage();

    expect(store.localReceipts.map((r) => r.id)).toEqual(['one']);
    expect(setItem.mock.calls.filter(([key]) => key === STORAGE_KEY)).toEqual([]);
    expect(storedRaw()).toBe(normalized);
    expectInterceptsSessionWrites(setItem);
  });

  it('keeps the loaded list when the rewrite fails, and scrubs on the next write', async () => {
    sessionStorage.setItem(STORAGE_KEY, JSON.stringify([receipt('legacy')]));
    const logError = vi.spyOn(loggingService, 'error').mockImplementation(() => {});
    // Fail only the receipt cache's first write: setupTestPinia mounts an app
    // and waits a tick, and any other storage write in that window would
    // otherwise take a one-shot throw meant for the rewrite.
    const realSetItem = sessionStoragePrototype().setItem;
    let failed = false;
    const setItem = spyOnSessionSetItem().mockImplementation(function (
      this: Storage,
      key: string,
      value: string
    ) {
      if (key === STORAGE_KEY && !failed) {
        failed = true;
        throw new DOMException('quota', 'QuotaExceededError');
      }
      realSetItem.call(this, key, value);
    });

    const { store } = await loadPage();

    expect(store.localReceipts.map((r) => r.id)).toEqual(['legacy']);
    expect(store.localReceipts[0]).not.toHaveProperty('secretExtid');
    expect(logError).toHaveBeenCalledWith(
      expect.objectContaining({
        message: expect.stringContaining('Failed to rewrite local receipts'),
      })
    );
    // The failed rewrite left the old value in place.
    expect(storedRaw()).toContain('bearer-legacy');

    setItem.mockRestore();
    store.updateMemo('legacy', 'note');
    await nextTick();

    expect(storedRaw()).not.toContain('bearer-legacy');
    expect(storedEntries()[0]).toMatchObject({ id: 'legacy', memo: 'note' });
  });

  it('rechecks expiry on retry and clears a failed save on the next successful change', async () => {
    const { store } = await loadPage();
    vi.spyOn(loggingService, 'error').mockImplementation(() => {});
    const full = () => {
      throw new DOMException('quota', 'QuotaExceededError');
    };
    const writes = spyOnSessionSetItem().mockImplementationOnce(full);
    store.addReceipt(receipt('short', { ttl: 1 }));
    store.addReceipt(receipt('long'));
    await nextTick();
    expect(store.saveFailed).toBe(true);
    expect(storedRaw()).toBeNull();

    vi.spyOn(Date, 'now').mockReturnValue(Date.now() + 2000);
    store.retrySave();
    expect(store.saveFailed).toBe(false);
    expect(storedEntries()).toMatchObject([{ id: 'long' }]);
    expect(storedRaw()).not.toContain('bearer-');

    writes.mockImplementationOnce(full);
    store.updateMemo('long', 'draft');
    await nextTick();
    expect(store.saveFailed).toBe(true);
    store.updateMemo('long', 'latest');
    await nextTick();
    expect(store.saveFailed).toBe(false);
    expect(storedEntries()).toMatchObject([{ id: 'long', memo: 'latest' }]);

    writes.mockImplementationOnce(full);
    store.addReceipt(receipt('last'));
    await nextTick();
    expect(store.saveFailed).toBe(true);
    useBootstrapStore().authStatus = 'authenticated';
    await nextTick();
    expect(store.saveFailed).toBe(false);
    expect(storedRaw()).toBeNull();
  });

  describe('when the initial receipt read fails', () => {
    async function startOutage() {
      const { store: first } = await loadPage();
      first.addReceipt(receipt('earlier', { memo: 'original' }));
      await nextTick();
      const storage = sessionStoragePrototype();
      const read = storage.getItem;
      vi.spyOn(loggingService, 'error').mockImplementation(() => {});
      const reads = vi.spyOn(storage, 'getItem').mockImplementation(function (this: Storage, key) {
        if (key === STORAGE_KEY) throw new DOMException('unavailable', 'SecurityError');
        return read.call(this, key);
      });
      const { store, axiosMock } = await loadPage();
      axiosMock.onPost('/api/v3/guest/receipts').reply(200, { records: [], count: 0 });
      expect(store.localReceipts).toHaveLength(0);
      return { store, reads };
    }

    it('keeps both memos and numbers after retry and reload', async () => {
      const { store, reads } = await startOutage();
      const writes = spyOnSessionSetItem().mockImplementation(() => {
        throw new DOMException('quota', 'QuotaExceededError');
      });
      store.addReceipt(receipt('later'));
      store.updateMemo('later', 'latest');
      await nextTick();
      expect(store.saveFailed).toBe(true);

      reads.mockRestore();
      writes.mockRestore();
      expect(storedEntries()).toMatchObject([{ id: 'earlier', memo: 'original' }]);
      store.retrySave();
      await nextTick();
      const expected = [
        { id: 'later', memo: 'latest', receiptNumber: 2 },
        { id: 'earlier', memo: 'original', receiptNumber: 1 },
      ];
      expect(store.saveFailed).toBe(false);
      expect(store.localReceipts).toMatchObject(expected);
      expect(store.localReceipts[0].secretExtid).toBeDefined();
      expect(storedRaw()).not.toContain('secretExtid');
      expect((await loadPage()).store.localReceipts).toMatchObject(expected);
    });

    it('blocks writes while reads fail and recovers on the next memo edit', async () => {
      const { store, reads } = await startOutage();
      const writes = spyOnSessionSetItem();
      store.addReceipt(receipt('second'));
      store.addReceipt(receipt('third'));
      await nextTick();
      store.retrySave();
      await nextTick();
      expect(store.saveFailed).toBe(true);
      expect(writes.mock.calls.filter(([key]) => key === STORAGE_KEY)).toHaveLength(0);

      reads.mockRestore();
      store.updateMemo('second', 'edited');
      await nextTick();
      expect(store.saveFailed).toBe(false);
      expect(storedEntries()).toMatchObject([
        { id: 'third', receiptNumber: 3 },
        { id: 'second', receiptNumber: 2, memo: 'edited' },
        { id: 'earlier', receiptNumber: 1, memo: 'original' },
      ]);
    });

    it('keeps the recovered list through a write failure without duplicating a row', async () => {
      const { store, reads } = await startOutage();
      reads.mockRestore();
      spyOnSessionSetItem().mockImplementationOnce(() => {
        throw new DOMException('quota', 'QuotaExceededError');
      });
      store.addReceipt(receipt('later'));
      await nextTick();
      expect(store.saveFailed).toBe(true);
      expect(store.localReceipts.map((row) => row.id)).toEqual(['later', 'earlier']);
      store.retrySave();
      await nextTick();
      expect(storedEntries().map((row) => row.id)).toEqual(['later', 'earlier']);
    });

    it('dismisses only visible receipts when storage recovers before the click', async () => {
      const { store, reads } = await startOutage();
      store.addReceipt(receipt('later', { memo: 'visible' }));
      await nextTick();
      expect(store.localReceipts.map((row) => row.id)).toEqual(['later']);
      reads.mockRestore();
      const remove = vi.spyOn(sessionStoragePrototype(), 'removeItem');

      store.clearReceipts({ dismiss: true });
      await nextTick();

      const expected = [{ id: 'earlier', memo: 'original', receiptNumber: 1 }];
      expect(remove).not.toHaveBeenCalledWith(STORAGE_KEY);
      expect(store.localReceipts).toMatchObject(expected);
      expect(store.storageReadPending).toBe(false);
      expect((await loadPage()).store.localReceipts).toMatchObject(expected);
    });

    it('retries a blocked read without retrying removal of unseen receipts', async () => {
      const { store, reads } = await startOutage();
      store.addReceipt(receipt('later'));
      await nextTick();
      const remove = vi.spyOn(sessionStoragePrototype(), 'removeItem').mockImplementation(() => {
        throw new DOMException('unavailable', 'SecurityError');
      });
      store.clearReceipts({ dismiss: true });
      await nextTick();
      store.retrySave();
      await nextTick();
      expect(store.localReceipts).toHaveLength(0);
      expect(store.storageReadPending).toBe(true);
      expect(store.dismissFailed).toBe(false);
      expect(remove).not.toHaveBeenCalledWith(STORAGE_KEY);

      remove.mockRestore();
      reads.mockRestore();
      store.retrySave();
      await nextTick();
      expect(storedEntries()).toMatchObject([{ id: 'earlier', memo: 'original' }]);
    });

    it('does not report recovered receipts as unsaved when storage is read-only', async () => {
      const { store, reads } = await startOutage();
      reads.mockRestore();
      spyOnSessionSetItem().mockImplementation(() => {
        throw new DOMException('quota', 'QuotaExceededError');
      });
      store.retrySave();
      await nextTick();
      expect(store.localReceipts).toMatchObject([{ id: 'earlier', memo: 'original' }]);
      expect(store.saveFailed).toBe(false);

      store.updateMemo('earlier', 'edited');
      await nextTick();
      expect(store.saveFailed).toBe(true);
      expect(storedEntries()).toMatchObject([{ id: 'earlier', memo: 'original' }]);
    });

    it('cancels recovery on sign-in even if the browser could not remove the old list', async () => {
      const { store, reads } = await startOutage();
      const remove = vi.spyOn(sessionStoragePrototype(), 'removeItem').mockImplementation(() => {
        throw new DOMException('unavailable', 'SecurityError');
      });
      useBootstrapStore().authStatus = 'authenticated';
      await nextTick();
      remove.mockRestore();
      reads.mockRestore();
      expect(storedEntries()).toHaveLength(1);
      useBootstrapStore().authStatus = 'anonymous';
      store.addReceipt(receipt('new-session'));
      await nextTick();
      expect(storedEntries().map((row) => row.id)).toEqual(['new-session']);
    });
  });

  it('clears a cache whose entries do not match the stored schema', async () => {
    const { receiptExtid: _missing, ...broken } = receipt('broken');
    sessionStorage.setItem(STORAGE_KEY, JSON.stringify([receipt('fine'), broken]));
    vi.spyOn(loggingService, 'warn').mockImplementation(() => {});

    const { store } = await loadPage();

    expect(store.localReceipts).toEqual([]);
    expect(storedRaw()).toBeNull();
  });

  describe('guest receipt numbers', () => {
    it('keeps the second link at #2 when an older receipt expires across reloads', async () => {
      const { store } = await loadPage();
      const now = Date.now();
      store.addReceipt(receipt('first', { ttl: 60, createdAt: now }));
      store.addReceipt(receipt('second', { createdAt: now + 1 }));
      await nextTick();

      vi.spyOn(Date, 'now').mockReturnValue(now + 61_000);
      const { store: reloaded } = await loadPage();
      reloaded.addReceipt(receipt('third'));
      await nextTick();

      const { store: final } = await loadPage();
      expect(final.localReceipts.map((r) => [r.id, r.receiptNumber])).toEqual([
        ['third', 3],
        ['second', 2],
      ]);
    });

    it('numbers a legacy list in display order before filtering expired entries', async () => {
      const now = Date.now();
      const old = [
        receipt('newest', { createdAt: now }),
        receipt('older', { createdAt: now }),
        receipt('expired', { createdAt: now - 61_000, ttl: 60 }),
      ];
      sessionStorage.setItem(STORAGE_KEY, JSON.stringify(old));

      await loadPage();
      expect(storedEntries().map((r) => [r.id, r.receiptNumber])).toEqual([
        ['newest', 3],
        ['older', 2],
      ]);
      expect(storedRaw()).not.toContain('secretExtid');
    });

    it('repairs invalid and duplicate numbers without discarding valid rows', async () => {
      const cache = [
        { ...receipt('current'), receiptNumber: 1 },
        { ...receipt('invalid'), receiptNumber: -1 },
        { ...receipt('duplicate'), receiptNumber: 1 },
        { ...receipt('large'), receiptNumber: Number.MAX_SAFE_INTEGER },
      ];
      sessionStorage.setItem(STORAGE_KEY, JSON.stringify(cache));

      const { store } = await loadPage();
      const numbers = store.localReceipts.map((r) => r.receiptNumber);
      expect(numbers[0]).toBe(1);
      expect(numbers[3]).toBe(Number.MAX_SAFE_INTEGER);
      expect(new Set(numbers)).toEqual(new Set([1, 2, 3, Number.MAX_SAFE_INTEGER]));
    });

    it('keeps the remaining numbers after eviction and updating an existing row', async () => {
      const { store } = await loadPage();
      for (let i = 1; i <= 26; i++) store.addReceipt(receipt(String(i)));
      store.addReceipt(receipt('2', { memo: 'updated' }));
      await nextTick();

      const { store: reloaded } = await loadPage();
      expect(reloaded.localReceipts).toHaveLength(25);
      expect(reloaded.localReceipts[0]).toMatchObject({ id: '2', receiptNumber: 2 });
      expect(reloaded.localReceipts.map((r) => r.receiptNumber)).toEqual([
        2,
        ...Array.from({ length: 24 }, (_, i) => 26 - i),
      ]);
    });
  });

  describe('across a reload', () => {
    it('keeps the receipt side and refreshes status by receipt identifier', async () => {
      const { store: before } = await loadPage();
      before.addReceipt(receipt('made-here'));
      await nextTick();
      expect(before.localReceipts[0].secretExtid).toBe('bearer-made-here');
      expect(storedRaw()).not.toContain('bearer-made-here');

      const { store: after, axiosMock } = await loadPage();
      const restored = after.localReceipts[0];
      expect(restored.secretExtid).toBeUndefined();
      expect(restored.receiptExtid).toBe('receipt-made-here');

      axiosMock.onPost('/api/v3/guest/receipts').reply((config) => {
        expect(JSON.parse(config.data)).toEqual({ identifiers: ['receipt-made-here'] });
        return [
          200,
          {
            count: 1,
            records: [
              {
                identifier: 'receipt-made-here',
                shortid: 'r-made-h',
                secret_shortid: 's-made-h',
                is_burned: true,
              },
            ],
          },
        ];
      });

      await expect(after.refreshReceiptStatuses()).resolves.toBe(true);
      expect(after.localReceipts[0].isBurned).toBe(true);
      await nextTick();
      expect(storedEntries()[0]).toMatchObject({ id: 'made-here', isBurned: true });
      expect(storedRaw()).not.toContain('bearer-made-here');
    });

    it('drops an entry that expired while the page was open on the next write', async () => {
      const { store } = await loadPage();
      const createdAt = Date.now();
      store.addReceipt(receipt('short', { ttl: 60, createdAt }));
      await nextTick();
      expect(storedEntries().map((r) => r.id)).toEqual(['short']);

      vi.spyOn(Date, 'now').mockReturnValue(createdAt + 61_000);
      store.addReceipt(receipt('later', { createdAt: createdAt + 61_000 }));
      await nextTick();

      // Still listed on this page (shown as expired)...
      expect(store.localReceipts.map((r) => r.id)).toEqual(['later', 'short']);
      // ...but no longer carried in sessionStorage.
      expect(storedEntries().map((r) => r.id)).toEqual(['later']);
    });
  });

  describe('addReceipt and the real auth status', () => {
    it('records nothing when fully authenticated and leaves storage alone', async () => {
      const { store } = await loadPage('authenticated');
      const setItem = spyOnSessionSetItem();

      store.addReceipt(receipt('signed-in'));
      await nextTick();

      expect(store.localReceipts).toEqual([]);
      expect(setItem).not.toHaveBeenCalled();
      expect(storedRaw()).toBeNull();
      expectInterceptsSessionWrites(setItem);
    });

    it.each<AuthStatus>(['anonymous', 'mfa_pending'])(
      'records the receipt when the status is %s (the list is local then)',
      async (status) => {
        const { store } = await loadPage(status);

        store.addReceipt(receipt(`as-${status}`));
        await nextTick();

        expect(store.localReceipts.map((r) => r.id)).toEqual([`as-${status}`]);
        expect(storedEntries().map((r) => r.id)).toEqual([`as-${status}`]);
      }
    );
  });
});

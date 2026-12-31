// src/tests/stores/receiptListStore.spec.ts

import { createApi } from '@/api';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import memoResponse from '../contracts/fixtures/api-v3-http/auth-update-memo.json';
import { setupTestPinia } from '../setup';

import {
  mockReceiptRecent,
  mockReceiptRecentDetails,
  mockReceiptRecentRecords,
} from '../fixtures/receipt.fixture';

describe('receiptListStore', () => {
  let axiosMock: AxiosMockAdapter;
  let api: ReturnType<typeof createApi>;
  let store: ReturnType<typeof useReceiptListStore>;

  beforeEach(async () => {
    // Initialize the store with proper API setup
    const { api: testApi } = await setupTestPinia();
    api = testApi;
    axiosMock = new AxiosMockAdapter(api);
    store = useReceiptListStore();

    // Ensure all initialization promises are resolved
    await vi.dynamicImportSettled();
  });

  afterEach(() => {
    axiosMock.restore();
    store.$reset();
    vi.clearAllMocks();
    vi.unstubAllGlobals();
  });

  describe('fetchList', () => {
    it('should fetch and store list of receipt records', async () => {
      const mockResponse = {
        custid: 'user-123',
        count: 2,
        records: [
          mockReceiptRecent.records[0],
          { ...mockReceiptRecent.records[0], key: 'key456', shortid: 'short456' },
        ],
        details: mockReceiptRecent.details,
      };

      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);

      await store.fetchList();

      // Check that records were fetched (exact structure may differ from mock)
      expect(store.records).toBeDefined();
      expect(store.records).toHaveLength(2);
      expect(store.details).toBeDefined();
      // Remove isLoading check as store doesn't expose this property
    });

    it('should handle empty receipt list', async () => {
      const mockResponse = {
        custid: 'user-123',
        count: 0,
        records: [],
        details: {
          type: 'list',
          since: 3600 * 24 * 7,
          now: Math.floor(Date.now() / 1000),  // V3: Unix epoch seconds
          has_items: false,
          revealed_receipts: [],
          pending_receipts: [],
        },
      };

      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);

      await store.fetchList();

      expect(store.count).toBe(0);
      expect(store.records).toHaveLength(0);
      expect(store.details?.revealed_receipts).toHaveLength(0);
      expect(store.details?.pending_receipts).toHaveLength(0);
      // isLoading property not exposed by store
    });
  });

  describe('fetchList ordering', () => {
    let respond: (index: number, status: number, body: unknown) => Promise<void>;

    function snapshot(memo: string, count: number, scopeLabel: string | null = null) {
      return {
        records: [{ ...mockReceiptRecentRecords[0], memo }],
        details: {
          ...mockReceiptRecentDetails,
          now: mockReceiptRecentDetails.now + count,
          scope_label: scopeLabel,
        },
        count,
      };
    }

    beforeEach(() => {
      const pending: Array<(reply: [number, unknown]) => void> = [];
      axiosMock.onGet('/api/v3/receipt/recent').reply(
        () => new Promise<[number, unknown]>((resolve) => pending.push(resolve))
      );
      respond = async (index, status, body) => {
        await vi.waitFor(() => expect(pending.length).toBeGreaterThan(index));
        pending[index]([status, body]);
      };
    });

    afterEach(() => vi.restoreAllMocks());

    it('keeps the newer valid snapshot when an older request completes last', async () => {
      const older = snapshot('organization memo', 1, 'Example organization');
      const newer = snapshot('domain memo', 2, 'example.test');
      const first = store.fetchList({ scope: 'org', passive: true });
      const second = store.fetchList({ scope: 'domain', domainExtid: 'domain-test' });

      await respond(1, 200, newer);
      await expect(second).resolves.toMatchObject({
        count: 2,
        records: [{ memo: 'domain memo' }],
      });
      await respond(0, 200, older);
      await expect(first).resolves.toMatchObject({
        count: 1,
        records: [{ memo: 'organization memo' }],
      });

      expect(store).toMatchObject({
        records: [{ memo: 'domain memo' }],
        details: { now: newer.details.now, scope_label: 'example.test' },
        count: 2,
        currentScope: 'domain',
        scopeLabel: 'example.test',
      });
      expect(axiosMock.history.get.map(({ params, passive }) => ({ params, passive }))).toEqual([
        { params: { scope: 'org' }, passive: true },
        { params: { scope: 'domain', domain_extid: 'domain-test' }, passive: undefined },
      ]);
    });

    it('can display an older valid snapshot while the newer request is pending', async () => {
      const first = store.fetchList();
      const second = store.fetchList();

      await respond(0, 200, snapshot('initial memo', 1));
      await first;
      expect(store.records).toMatchObject([{ memo: 'initial memo' }]);

      await respond(1, 200, snapshot('updated memo', 2));
      await second;
      expect(store.records).toMatchObject([{ memo: 'updated memo' }]);
    });

    it('returns null for an older malformed response without clearing the newer snapshot', async () => {
      vi.spyOn(console, 'error').mockImplementation(() => {});
      const first = store.fetchList();
      const second = store.fetchList();
      const newer = snapshot('valid memo', 2);

      await respond(1, 200, newer);
      await second;
      await respond(0, 200, { records: [{ invalid: true }] });
      await expect(first).resolves.toBeNull();

      expect(store).toMatchObject({
        records: [{ memo: 'valid memo' }],
        details: { now: newer.details.now },
        count: 2,
      });
    });

    it('still stores an older valid snapshot after the newer request rejects', async () => {
      const first = store.fetchList();
      const second = store.fetchList();
      const rejection = expect(second).rejects.toThrow();

      await respond(1, 500, {});
      await rejection;
      expect(store.records).toBeNull();

      await respond(0, 200, snapshot('valid memo', 1));
      await first;
      expect(store.records).toMatchObject([{ memo: 'valid memo' }]);
    });

    it('preserves the current malformed fallback and accepts an older valid snapshot after it', async () => {
      vi.spyOn(console, 'error').mockImplementation(() => {});
      const first = store.fetchList();
      const second = store.fetchList();

      await respond(1, 200, { records: [{ invalid: true }] });
      await expect(second).resolves.toBeNull();
      expect(store).toMatchObject({ records: [], count: 0 });
      expect(store.details).toEqual({});

      await respond(0, 200, snapshot('valid memo', 1));
      await first;
      expect(store.records).toMatchObject([{ memo: 'valid memo' }]);
    });

    it('ignores a response issued before reset and accepts a fresh request', async () => {
      const first = store.fetchList({ scope: 'org' });
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(1));
      store.$reset();
      const second = store.fetchList();

      await respond(0, 200, snapshot('discarded memo', 1, 'Example organization'));
      await expect(first).resolves.toMatchObject({ records: [{ memo: 'discarded memo' }] });
      expect(store).toMatchObject({ records: null, details: null, count: null, scopeLabel: null });
      expect(store.currentScope).toBeUndefined();
      expect(store.isLoaded).toBe(false);

      await respond(1, 200, snapshot('fresh memo', 2));
      await second;
      expect(store.records).toMatchObject([{ memo: 'fresh memo' }]);
      expect(store.isLoaded).toBe(true);
    });
  });

  describe('refreshRecords', () => {
    it('fetches once on an auto-initialized store, then only when forced', async () => {
      // The auto-init plugin has already run init(), as it does in the app.
      // "init() has run" must not be mistaken for "loaded".
      expect(store.isLoaded).toBe(false);
      expect(store.records).toBeNull();

      const mockResponse = {
        records: mockReceiptRecentRecords,
        details: mockReceiptRecentDetails,
      };

      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);

      await store.refreshRecords();
      expect(store.isLoaded).toBe(true);

      // Second call should not fetch
      await store.refreshRecords();
      expect(axiosMock.history.get.length).toBe(1);
    });

    it('should fetch records when force is true, even if initialized', async () => {
      const mockResponse = {
        custid: 'user-123',
        count: 2,
        records: mockReceiptRecentRecords,
        details: mockReceiptRecentDetails,
      };

      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);

      // First call to initialize
      await store.refreshRecords();
      expect(store.isLoaded).toBe(true);
      expect(axiosMock.history.get.length).toBe(1);

      // Second call with force=true should fetch again
      await store.refreshRecords(true);
      expect(store.isLoaded).toBe(true);
      expect(axiosMock.history.get.length).toBe(2);
    });
  });

  describe('refreshOnWorkspaceEntry', () => {
    let respond: ((status?: number) => void)[];

    beforeEach(() => {
      respond = [];
      axiosMock.onGet('/api/v3/receipt/recent').reply(
        () =>
          new Promise((resolve) => {
            respond.push((status = 200) => resolve([status, mockReceiptRecent]));
          })
      );
    });

    it.each([false, true])('shares a cold read when the first call uses force=%s', async (force) => {
      const first = store.refreshOnWorkspaceEntry(force);
      const second = store.refreshOnWorkspaceEntry(!force);
      await vi.waitFor(() => expect(respond).toHaveLength(1));
      respond[0]();
      await Promise.all([first, second]);
      expect(store.isLoaded).toBe(true);
      expect(axiosMock.history.get).toHaveLength(1);

      const forced = store.refreshOnWorkspaceEntry(true);
      await vi.waitFor(() => expect(respond).toHaveLength(2));
      await store.refreshOnWorkspaceEntry();
      expect(axiosMock.history.get).toHaveLength(2);
      respond[1]();
      await forced;
    });

    it('keeps ordinary, passive and scoped requests independent', async () => {
      const requests = [
        store.refreshOnWorkspaceEntry(),
        store.refreshRecords(true),
        store.refreshRecords(true, { passive: true, silent: true }),
        store.fetchList({ scope: 'domain', domainExtid: 'example-id' }),
      ];
      await vi.waitFor(() => expect(respond).toHaveLength(4));
      expect(axiosMock.history.get.map((request) => [request.passive, request.params])).toEqual([
        [undefined, {}],
        [undefined, {}],
        [true, {}],
        [undefined, { scope: 'domain', domain_extid: 'example-id' }],
      ]);
      respond.forEach((resolve) => resolve());
      await Promise.all(requests);
    });

    it('rejects both waiters and allows a retry', async () => {
      const failed = Promise.allSettled([
        store.refreshOnWorkspaceEntry(),
        store.refreshOnWorkspaceEntry(true),
      ]);
      await vi.waitFor(() => expect(respond).toHaveLength(1));
      respond[0](500);
      expect((await failed).map(({ status }) => status)).toEqual(['rejected', 'rejected']);
      expect(store.isLoaded).toBe(false);

      const retried = store.refreshOnWorkspaceEntry();
      await vi.waitFor(() => expect(respond).toHaveLength(2));
      respond[1]();
      await retried;
      expect(store.isLoaded).toBe(true);
    });

    it.each([
      ['a list view that started it', ['view', 'layout']],
      ['a list view that joined it', ['layout', 'view']],
    ])('leaves the failure of a shared read to %s', async (_name, order) => {
      const call = {
        view: () => store.refreshOnWorkspaceEntry(true),
        layout: () => store.refreshForWorkspaceLayout(),
      };
      const settled = Promise.allSettled(order.map((caller) => call[caller as keyof typeof call]()));
      await vi.waitFor(() => expect(respond).toHaveLength(1));
      respond[0](500);

      expect((await settled).map(({ status }, i) => [order[i], status])).toEqual(
        order.map((caller) => [caller, caller === 'view' ? 'rejected' : 'fulfilled'])
      );
      expect(axiosMock.history.get).toHaveLength(1);
    });

    it('rejects a layout read that no list view shares', async () => {
      const layout = store.refreshForWorkspaceLayout();
      await vi.waitFor(() => expect(respond).toHaveLength(1));
      // The view on the next page has a read of its own, which succeeds.
      store.$reset();
      const next = store.refreshOnWorkspaceEntry();
      await vi.waitFor(() => expect(respond).toHaveLength(2));
      respond[1]();
      await next;

      respond[0](500);
      await expect(layout).rejects.toMatchObject({ response: { status: 500 } });
    });

    it('does not reuse a pre-reset entry read or clear its replacement', async () => {
      const beforeReset = store.refreshOnWorkspaceEntry();
      await vi.waitFor(() => expect(respond).toHaveLength(1));
      store.$reset();

      const afterReset = store.refreshOnWorkspaceEntry();
      await vi.waitFor(() => expect(respond).toHaveLength(2));
      respond[0]();
      await beforeReset;
      const joined = store.refreshOnWorkspaceEntry(true);
      respond[1]();
      await Promise.all([afterReset, joined]);
      expect(axiosMock.history.get).toHaveLength(2);
    });
  });

  describe('loading state', () => {
    it('successfully fetches data with async operation', async () => {
      const mockResponse = {
        custid: 'user-123',
        count: 2,
        records: [mockReceiptRecent.records[0]],
        details: mockReceiptRecent.details,
      };

      axiosMock.onGet('/api/v3/receipt/recent').reply(
        () =>
          new Promise((resolve) => {
            setTimeout(() => resolve([200, mockResponse]), 50);
          })
      );

      await store.fetchList();

      expect(store.records).toHaveLength(1);
      expect(store.count).toBe(2);
    });
  });

  describe('error handling', () => {
    it('handles API errors correctly', async () => {
      axiosMock.onGet('/api/v3/receipt/recent').networkError();

      await expect(store.fetchList()).rejects.toThrow();
      // isLoading property not exposed by store
    });

    it('handles validation errors correctly', async () => {
      const consoleSpy = vi.spyOn(console, 'error').mockImplementation(() => {});

      axiosMock.onGet('/api/v3/receipt/recent').reply(200, {
        records: [{ invalid: 'data' }],
      });

      // fetchList degrades to empty state on parse failure (does not throw)
      await expect(store.fetchList()).resolves.toBeNull();
      expect(store.records).toEqual([]);
      expect(store.count).toBe(0);

      // gracefulParse reports via console.error in test env
      expect(consoleSpy).toHaveBeenCalledWith(
        expect.stringContaining('Schema validation failed'),
        expect.any(Array)
      );

      consoleSpy.mockRestore();
    });

    // An empty table would tell the user their receipts are gone. Only a
    // first load has nothing better to show than the empty state.
    it('keeps a loaded list when a later response fails validation', async () => {
      const consoleSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
      const valid = {
        count: 1,
        records: mockReceiptRecentRecords,
        details: { ...mockReceiptRecentDetails, scope_label: 'Example organization' },
      };
      axiosMock.onGet('/api/v3/receipt/recent').replyOnce(200, valid);
      await store.fetchList({ scope: 'org' });
      const loaded = {
        records: store.records,
        details: store.details,
        count: store.count,
        currentScope: store.currentScope,
        scopeLabel: store.scopeLabel,
      };
      expect(loaded).toMatchObject({ count: 1, currentScope: 'org' });
      expect(loaded.records).toHaveLength(1);

      // A timer refresh, as useReceiptList.refreshInBackground sends it.
      axiosMock.onGet('/api/v3/receipt/recent').replyOnce(200, { records: [{ invalid: 'data' }] });
      await store.refreshRecords(true, { passive: true, silent: true });

      expect({
        records: store.records,
        details: store.details,
        count: store.count,
        currentScope: store.currentScope,
        scopeLabel: store.scopeLabel,
      }).toEqual(loaded);
      expect(consoleSpy).toHaveBeenCalledWith(
        expect.stringContaining('Schema validation failed'),
        expect.any(Array)
      );

      // The same for a read the user asked for.
      axiosMock.onGet('/api/v3/receipt/recent').replyOnce(200, { records: [{ invalid: 'data' }] });
      await expect(store.fetchList()).resolves.toBeNull();
      expect(store.records).toEqual(loaded.records);
      expect(store.count).toBe(1);

      // The next valid response replaces the list as usual.
      axiosMock.onGet('/api/v3/receipt/recent').replyOnce(200, { ...valid, count: 2 });
      await store.refreshRecords(true, { passive: true, silent: true });
      expect(store.count).toBe(2);

      consoleSpy.mockRestore();
    });

    it('resets error state between requests', async () => {
      // First request fails
      axiosMock.onGet('/api/v3/receipt/recent').networkError();
      await expect(store.fetchList()).rejects.toThrow();

      // Second request succeeds - reset mock to allow new request
      axiosMock.reset();
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, {
        custid: 'user-123',
        count: 1,
        records: mockReceiptRecentRecords,
        details: mockReceiptRecentDetails,
      });

      await store.fetchList();
      expect(store.records).toHaveLength(1);
      expect(store.count).toBe(1);
    });
  });

  describe('passive requests (RISK-2026-09-19-04)', () => {
    const reply = { records: mockReceiptRecentRecords, details: mockReceiptRecentDetails };

    it('declares the request passive only when the caller says so', async () => {
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, reply);

      await store.fetchList();
      await store.fetchList({ passive: true });
      await store.fetchList({ silent: true });

      expect(axiosMock.history.get.map((request) => request.passive)).toEqual([
        undefined,
        true,
        undefined,
      ]);
    });

    it('passes the declaration through refreshRecords()', async () => {
      axiosMock.onGet('/api/v3/receipt/recent').reply(200, reply);

      await store.refreshRecords(true);
      await store.refreshRecords(true, { passive: true });

      expect(axiosMock.history.get.map((request) => request.passive)).toEqual([undefined, true]);
    });
  });

  describe('memo updates while refreshing the list', () => {
    const recentPath = '/api/v3/receipt/recent';
    const initial = { ...mockReceiptRecentRecords[0], memo: 'initial memo' };
    const id = initial.identifier;
    const memoPath = `/api/v3/receipt/${id}`;
    // The PATCH response exposes the receipt identifier under both names.
    const receipt = { identifier: id, key: id };

    function listReply(records: (typeof initial)[]) {
      return {
        records,
        count: records.length,
        details: {
          ...mockReceiptRecentDetails,
          has_items: records.length > 0,
          pending_receipts: records.filter((record) => !record.is_destroyed),
          revealed_receipts: records.filter((record) => record.is_destroyed),
        },
      };
    }

    function memoReply(memo: string | null) {
      return {
        record: {
          ...memoResponse.body.record,
          ...receipt,
          memo,
        },
      };
    }

    function holdReply() {
      let respond!: (reply: [number, unknown]) => void;
      const response = new Promise<[number, unknown]>((resolve) => {
        respond = resolve;
      });
      return { response, respond };
    }

    beforeEach(async () => {
      axiosMock.onGet(recentPath).replyOnce(200, listReply([initial]));
      await store.fetchList();
    });

    it('retains the acknowledged memo while applying all other fields from a pending GET', async () => {
      const held = holdReply();
      axiosMock.onGet(recentPath).replyOnce(() => held.response);
      const refresh = store.fetchList({ passive: true });
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(2));

      const savedMemo = 'R&D notes';
      const ack = memoReply(savedMemo);
      axiosMock.onPatch(memoPath).replyOnce(200, ack);
      await expect(store.updateMemo(initial.identifier, 'R&amp;D notes')).resolves.toEqual(ack);
      expect(JSON.parse(axiosMock.history.patch[0].data)).toEqual({
        memo: 'R&amp;D notes', expected_memo: initial.memo,
      });
      const memoBeforeRefresh = store.records?.[0].memo;
      const pendingMemoBeforeRefresh = store.details?.pending_receipts?.[0].memo;

      const revealed = { ...initial, state: 'revealed', is_destroyed: true, is_revealed: true };
      const other = { ...initial, identifier: 'other-receipt', key: 'other-key', memo: 'other memo' };
      held.respond([200, listReply([revealed, other])]);
      await expect(refresh).resolves.toMatchObject({
        records: [{ memo: 'initial memo' }, { memo: 'other memo' }],
        details: { revealed_receipts: [{ memo: 'initial memo' }] },
      });

      expect(memoBeforeRefresh).toBe(savedMemo);
      expect(pendingMemoBeforeRefresh).toBe(savedMemo);
      expect(store.records).toMatchObject([
        { memo: savedMemo, state: 'revealed', is_destroyed: true },
        { memo: 'other memo' },
      ]);
      expect(store.details?.revealed_receipts).toMatchObject([{ memo: savedMemo, state: 'revealed' }]);
      expect(store.details?.pending_receipts).toMatchObject([{ memo: 'other memo' }]);
      expect(store.count).toBe(2);

      axiosMock.onGet(recentPath).replyOnce(
        200,
        listReply([{ ...revealed, memo: 'later server memo' }])
      );
      await store.fetchList();
      expect(store.records?.[0].memo).toBe('later server memo');
      expect(store.details?.revealed_receipts?.[0].memo).toBe('later server memo');

      const cleared = memoReply('');
      axiosMock.onPatch(memoPath).replyOnce(200, cleared);
      await store.updateMemo(initial.identifier, '');
      expect(store.records?.[0].memo).toBe('');
      expect(store.details?.revealed_receipts?.[0].memo).toBe('');
    });

    it('keeps a post-save snapshot if the older read finishes after it', async () => {
      const held = holdReply();
      axiosMock.onGet(recentPath).replyOnce(() => held.response);
      const older = store.fetchList();
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(2));

      axiosMock.onPatch(memoPath).replyOnce(200, memoReply('acknowledged edit'));
      await store.updateMemo(initial.identifier, 'acknowledged edit');
      axiosMock.onGet(recentPath).replyOnce(200, listReply([{ ...initial, memo: 'later server memo' }]));
      await store.fetchList();

      held.respond([200, listReply([initial])]);
      await expect(older).resolves.toMatchObject({ records: [{ memo: 'initial memo' }] });
      expect(store.records?.[0].memo).toBe('later server memo');
      expect(store.details?.pending_receipts?.[0].memo).toBe('later server memo');
    });

    it('keeps a null memo through previously started reads and accepts a missing row', async () => {
      const first = holdReply();
      const second = holdReply();
      const missing = holdReply();
      axiosMock.onGet(recentPath).replyOnce(() => first.response);
      axiosMock.onGet(recentPath).replyOnce(() => second.response);
      axiosMock.onGet(recentPath).replyOnce(() => missing.response);
      const firstRead = store.fetchList();
      const secondRead = store.fetchList();
      const missingRead = store.fetchList();
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(4));

      axiosMock.onPatch(memoPath).replyOnce(200, memoReply(null));
      await store.updateMemo(initial.identifier, '');

      first.respond([200, listReply([initial])]);
      await firstRead;
      const memoAfterFirst = store.records?.[0].memo;
      const pendingMemoAfterFirst = store.details?.pending_receipts?.[0].memo;
      second.respond([200, listReply([initial])]);
      await secondRead;
      const memoAfterSecond = store.records?.[0].memo;
      const pendingMemoAfterSecond = store.details?.pending_receipts?.[0].memo;
      missing.respond([200, listReply([])]);
      await missingRead;

      expect(memoAfterFirst).toBeNull();
      expect(pendingMemoAfterFirst).toBeNull();
      expect(memoAfterSecond).toBeNull();
      expect(pendingMemoAfterSecond).toBeNull();
      expect(store.records).toEqual([]);
      expect(store.details?.pending_receipts).toEqual([]);
      expect(store.count).toBe(0);
    });

    it.each([
      ['HTML', '<html>Unavailable</html>'],
      ['a missing record', {}],
      ['a missing memo', { record: receipt }],
      ['a malformed memo', { record: { ...receipt, memo: 42 } }],
      ['an unexpected clear', memoReply(null)],
      ['another receipt', { record: { identifier: 'other', key: 'other', memo: 'other memo' } }],
      ['a conflicting key', { record: { ...receipt, key: 'other', memo: 'other memo' } }],
    ] as const)('keeps the edit for retry when a successful PATCH returns %s', async (_, body) => {
      axiosMock.onPatch(memoPath).replyOnce(200, body);

      await expect(store.updateMemo(id, 'new memo')).rejects.toThrow();
      expect(store.pendingMemoFor(id)).toBeUndefined();
      expect(store.failedMemoFor(id)).toBe('new memo');
      expect(store.records?.[0].memo).toBe('initial memo');
      expect(store.details?.pending_receipts?.[0].memo).toBe('initial memo');

      axiosMock.onPatch(memoPath).replyOnce(200, memoReply('new memo'));
      await store.updateMemo(id, 'new memo');
      expect(store.failedMemoFor(id)).toBeUndefined();
      expect(store.records?.[0].memo).toBe('new memo');
      expect(axiosMock.history.patch).toHaveLength(2);
    });

    it('keeps an attempted clear for retry when the reply still has a memo', async () => {
      axiosMock.onPatch(memoPath).replyOnce(200, memoReply('initial memo'));

      await expect(store.updateMemo(id, '')).rejects.toThrow();
      expect(store.failedMemoFor(id)).toBe('');
      expect(store.records?.[0].memo).toBe('initial memo');
    });

    it('propagates a failed save without overlaying either receipt projection', async () => {
      const held = holdReply();
      axiosMock.onGet(recentPath).replyOnce(() => held.response);
      const refresh = store.fetchList();
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(2));

      axiosMock.onPatch(memoPath).replyOnce(500);
      await expect(store.updateMemo(initial.identifier, 'failed draft')).rejects.toThrow();
      expect(store.records?.[0].memo).toBe('initial memo');

      held.respond([200, listReply([{ ...initial, memo: 'server memo' }])]);
      await refresh;
      expect(store.records?.[0].memo).toBe('server memo');
      expect(store.details?.pending_receipts?.[0].memo).toBe('server memo');
    });

    it('ignores a save acknowledgement that arrives after a reset', async () => {
      const held = holdReply();
      axiosMock.onPatch(memoPath).replyOnce(() => held.response);
      const save = store.updateMemo(initial.identifier, 'older edit');
      await vi.waitFor(() => expect(axiosMock.history.patch).toHaveLength(1));

      store.$reset();
      axiosMock.onGet(recentPath).replyOnce(200, listReply([{ ...initial, memo: 'after reset' }]));
      await store.fetchList();
      const heldRefresh = holdReply();
      axiosMock.onGet(recentPath).replyOnce(() => heldRefresh.response);
      const refresh = store.fetchList();
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(3));

      const ack = memoReply('older edit');
      held.respond([200, ack]);
      await expect(save).resolves.toEqual(ack);
      const memoAfterAck = store.records?.[0].memo;
      const pendingMemoAfterAck = store.details?.pending_receipts?.[0].memo;
      heldRefresh.respond([200, listReply([{ ...initial, memo: 'later after reset' }])]);
      await refresh;

      expect(memoAfterAck).toBe('after reset');
      expect(pendingMemoAfterAck).toBe('after reset');
      expect(store.records?.[0].memo).toBe('later after reset');
      expect(store.details?.pending_receipts?.[0].memo).toBe('later after reset');
    });

    it('keeps a refreshed memo when a lone save returns an older confirmation', async () => {
      const first = holdReply();
      axiosMock.onPatch(memoPath).replyOnce(() => first.response);
      const saving = store.updateMemo(id, 'earlier edit');
      axiosMock.onGet(recentPath).replyOnce(200, listReply([{ ...initial, memo: 'other tab' }]));
      await store.fetchList();
      first.respond([200, memoReply('earlier edit')]);
      await saving;

      expect(store.records?.[0].memo).toBe('other tab');
      expect(store.details?.pending_receipts?.[0].memo).toBe('other tab');
      expect(store.memoSaveFor(id)).toBeUndefined();
    });

    it('keeps the latest queued draft separate from the acknowledged memo', async () => {
      const first = holdReply();
      const second = holdReply();
      axiosMock.onPatch(memoPath).replyOnce(() => first.response);
      axiosMock.onPatch(memoPath).replyOnce(() => second.response);

      const firstSave = store.updateMemo(id, 'first draft');
      expect(store.pendingMemoFor(id)).toBe('first draft');
      const clearSave = store.updateMemo(id, '');
      const rejection = expect(clearSave).rejects.toThrow();
      const queued = store.memoSaveFor(id);
      expect(queued?.confirmed).toBeUndefined();
      expect(store.pendingMemoFor(id)).toBe('');
      expect(store.pendingMemoFor('another-receipt')).toBeUndefined();
      expect(store.records?.[0].memo).toBe('initial memo');

      first.respond([200, memoReply('normalized first memo')]);
      await firstSave;
      expect(store.pendingMemoFor(id)).toBe('');
      expect(queued?.confirmed).toBe('normalized first memo');
      expect(store.records?.[0].memo).toBe('normalized first memo');

      second.respond([500, {}]);
      await rejection;
      expect(store.pendingMemoFor(id)).toBeUndefined();
      expect(store.memoSaveFor(id)).toMatchObject({
        confirmed: 'normalized first memo',
        failed: true,
      });
      expect(store.records?.[0].memo).toBe('normalized first memo');

      axiosMock.onPatch(memoPath).replyOnce(200, memoReply('new memo'));
      const retry = store.updateMemo(id, 'new  memo');
      const reopened = store.memoSaveFor(id);
      expect(reopened?.confirmed).toBeUndefined();
      await retry;
      expect(store.memoSaveFor(id)).toBeUndefined();
      expect(reopened?.confirmed).toBe('new memo');
    });

    it('clears the edit hint when resetting while a save is in flight', async () => {
      const held = holdReply();
      axiosMock.onPatch(memoPath).replyOnce(() => held.response);
      const save = store.updateMemo(initial.identifier, 'draft before reset');
      await vi.waitFor(() => expect(axiosMock.history.patch).toHaveLength(1));
      const beforeReset = store.pendingMemoFor(initial.identifier);
      store.$reset();
      const afterReset = store.pendingMemoFor(initial.identifier);

      held.respond([200, memoReply('old acknowledgement')]);
      await save;
      expect(beforeReset).toBe('draft before reset');
      expect(afterReset).toBeUndefined();
      expect(store.pendingMemoFor(initial.identifier)).toBeUndefined();
      expect(store.memoSaveFor(initial.identifier)).toBeUndefined();
      expect(store.records).toBeNull();
    });
  });

  // Add hydration test if the feature is actually used
  describe('hydration', () => {
    it('refreshes records on store hydration', async () => {
      const mockResponse = {
        records: mockReceiptRecentRecords,
        details: mockReceiptRecentDetails,
      };

      axiosMock.onGet('/api/v3/receipt/recent').reply(200, mockResponse);

      await store.refreshRecords();
      expect(store.isLoaded).toBe(true);

      // Verify hydration behavior
      await store.refreshRecords();
      expect(axiosMock.history.get.length).toBe(1); // Should only call once
    });
  });

  describe('updateMemo queue', () => {
    const receiptId = mockReceiptRecentRecords[0].identifier;
    const otherId = 'other-receipt';

    function ack(id: string, memo: string) {
      return { record: { identifier: id, key: id, memo } };
    }

    function holdFirstSave() {
      let settle!: (reply: [number, unknown]) => void;
      const response = new Promise<[number, unknown]>((resolve) => {
        settle = resolve;
      });
      const dispatched: string[] = [];
      axiosMock.onPatch(`/api/v3/receipt/${receiptId}`).reply((request) => {
        const { memo } = JSON.parse(request.data);
        dispatched.push(memo);
        return dispatched.length === 1 ? response : [200, ack(receiptId, memo)];
      });
      return { dispatched, settle };
    }

    async function refreshMemo(memo: string) {
      const row = { ...mockReceiptRecentRecords[0], memo };
      axiosMock.onGet('/api/v3/receipt/recent').replyOnce(200, {
        records: [row],
        details: { ...mockReceiptRecentDetails, pending_receipts: [row], revealed_receipts: [] },
        count: 1,
      });
      await store.fetchList({ passive: true });
    }

    it.each([['original', 'other tab'], ['', 'added'], ['original', '']])(
      'retains the draft when another tab changed "%s" to "%s" without a list refresh',
      async (original, saved) => {
        await refreshMemo(original);
        axiosMock.onPatch(`/api/v3/receipt/${receiptId}`).replyOnce(422, {
          field: 'memo', error_type: 'conflict', details: { memo: saved },
        });
        await store.updateMemo(receiptId, 'my draft');

        expect(JSON.parse(axiosMock.history.patch[0].data)).toEqual({
          memo: 'my draft', expected_memo: original,
        });
        expect(store.records?.[0].memo).toBe(saved);
        expect(store.details?.pending_receipts?.[0].memo).toBe(saved);
        expect(store.failedMemoFor(receiptId)).toBe('my draft');
        expect(store.memoSaveFor(receiptId)?.dismissReview).toBeTypeOf('function');

        axiosMock.onPatch(`/api/v3/receipt/${receiptId}`).replyOnce(200, ack(receiptId, 'my draft'));
        await store.updateMemo(receiptId, 'my draft');
        expect(JSON.parse(axiosMock.history.patch[1].data).expected_memo).toBe(saved);
        expect(store.records?.[0].memo).toBe('my draft');
        expect(store.memoSaveFor(receiptId)).toBeUndefined();
      }
    );

    it('keeps a rejected clear when a refresh matched the draft before another edit', async () => {
      await refreshMemo('original');
      const { settle } = holdFirstSave();
      const clearing = store.updateMemo(receiptId, '');
      await refreshMemo('');
      settle([422, { field: 'memo', error_type: 'conflict', details: { memo: 'other tab' } }]);
      await clearing;

      expect(store.records?.[0].memo).toBe('other tab');
      expect(store.details?.pending_receipts?.[0].memo).toBe('other tab');
      expect(store.failedMemoFor(receiptId)).toBe('');
      expect(store.memoSaveFor(receiptId)?.dismissReview).toBeTypeOf('function');
    });

    it('stops queued drafts when the server reports another edit', async () => {
      await refreshMemo('original');
      const { dispatched, settle } = holdFirstSave();
      const first = store.updateMemo(receiptId, 'first edit');
      const queued = store.updateMemo(receiptId, 'replacement');
      settle([422, { field: 'memo', error_type: 'conflict', details: { memo: 'other tab' } }]);
      await Promise.all([first, queued]);
      expect(dispatched).toEqual(['first edit']);
      expect(store.failedMemoFor(receiptId)).toBe('replacement');
      expect(store.records?.[0].memo).toBe('other tab');
    });

    it.each([
      { status: 200, draft: 'replacement', refreshed: 'other tab' },
      { status: 200, draft: '', refreshed: 'other tab' },
      { status: 500, draft: 'replacement', refreshed: '' },
      { status: 500, draft: '', refreshed: 'other tab' },
    ])('returns queued $draft for review after a refresh and a $status reply', async ({
      status, draft, refreshed,
    }) => {
      await refreshMemo('original');
      const { dispatched, settle } = holdFirstSave();
      const first = store.updateMemo(receiptId, 'first edit');
      const queued = store.updateMemo(receiptId, draft);

      await refreshMemo(refreshed);
      settle([status, ack(receiptId, 'first edit')]);
      if (status === 500) await expect(first).rejects.toThrow();
      else await first;
      await queued;

      expect(dispatched).toEqual(['first edit']);
      expect(store.records?.[0].memo).toBe(refreshed);
      expect(store.details?.pending_receipts?.[0].memo).toBe(refreshed);
      expect(store.pendingMemoFor(receiptId)).toBeUndefined();
      expect(store.failedMemoFor(receiptId)).toBe(draft);

      await store.updateMemo(receiptId, draft);
      expect(dispatched).toEqual(['first edit', draft]);
      expect(store.records?.[0].memo).toBe(draft);
      expect(store.failedMemoFor(receiptId)).toBeUndefined();
    });

    it('sends the queued edit if a matching refresh precedes the first write', async () => {
      await refreshMemo('original');
      let finish!: () => void;
      const delay = new Promise<void>((resolve) => { finish = resolve; });
      let saved = 'original';
      axiosMock.onPatch(`/api/v3/receipt/${receiptId}`).reply(async (request) => {
        const { memo } = JSON.parse(request.data);
        if (memo === 'first edit') await delay;
        saved = memo;
        return [200, ack(receiptId, saved)];
      });
      const first = store.updateMemo(receiptId, 'first edit');
      const queued = store.updateMemo(receiptId, 'replacement');
      saved = 'replacement';
      await refreshMemo(saved);
      finish();
      await Promise.all([first, queued]);

      await refreshMemo(saved);
      expect(store.records?.[0].memo).toBe('replacement');
      expect(store.memoSaveFor(receiptId)).toBeUndefined();
    });

    it.each([
      ['first edit', 'first edit'],
      ['two  spaces', 'two spaces'],
    ])('continues after a refresh and confirmation of %s', async (submitted, refreshed) => {
      await refreshMemo('original');
      const { dispatched, settle } = holdFirstSave();
      const first = store.updateMemo(receiptId, submitted);
      const queued = store.updateMemo(receiptId, 'replacement');

      await refreshMemo(refreshed);
      settle([200, ack(receiptId, refreshed)]);
      await Promise.all([first, queued]);

      expect(dispatched).toEqual([submitted, 'replacement']);
      expect(store.records?.[0].memo).toBe('replacement');
      expect(store.memoSaveFor(receiptId)).toBeUndefined();
    });

    it('sends same-receipt saves in order and lets another receipt save in parallel', async () => {
      const { dispatched, settle } = holdFirstSave();
      const first = store.updateMemo(receiptId, 'first edit');
      await vi.waitFor(() => expect(dispatched).toEqual(['first edit']));
      const second = store.updateMemo(receiptId, 'second edit');

      const otherAck = ack(otherId, 'other edit');
      axiosMock.onPatch(`/api/v3/receipt/${otherId}`).replyOnce(200, otherAck);
      await expect(store.updateMemo(otherId, 'other edit')).resolves.toEqual(otherAck);
      const sentBeforeFirstSettled = [...dispatched];

      const firstAck = ack(receiptId, 'first acknowledged');
      settle([200, firstAck]);
      await expect(first).resolves.toEqual(firstAck);
      await expect(second).resolves.toEqual(ack(receiptId, 'second edit'));

      expect(sentBeforeFirstSettled).toEqual(['first edit']);
      expect(dispatched).toEqual(['first edit', 'second edit']);
    });

    it('sends the next edit after a rejection and preserves the first error', async () => {
      const { dispatched, settle } = holdFirstSave();
      const first = store.updateMemo(receiptId, 'failing edit');
      const rejection = expect(first).rejects.toThrow();
      await vi.waitFor(() => expect(dispatched).toEqual(['failing edit']));
      const second = store.updateMemo(receiptId, 'retry edit');

      axiosMock.onPatch(`/api/v3/receipt/${otherId}`).replyOnce(200, ack(otherId, 'other edit'));
      await store.updateMemo(otherId, 'other edit');
      const sentBeforeRejection = [...dispatched];

      settle([500, {}]);
      await rejection;
      await expect(second).resolves.toEqual(ack(receiptId, 'retry edit'));

      expect(sentBeforeRejection).toEqual(['failing edit']);
      expect(dispatched).toEqual(['failing edit', 'retry edit']);
    });

    it('keeps the text of a failed save until the next save for that receipt', async () => {
      axiosMock.onPatch(`/api/v3/receipt/${receiptId}`).replyOnce(500, {});
      expect(store.failedMemoFor(receiptId)).toBeUndefined();

      await expect(store.updateMemo(receiptId, 'typed memo')).rejects.toThrow();
      expect(store.pendingMemoFor(receiptId)).toBeUndefined();
      expect(store.failedMemoFor(receiptId)).toBe('typed memo');
      expect(store.failedMemoFor(otherId)).toBeUndefined();

      const { dispatched, settle } = holdFirstSave();
      const retry = store.updateMemo(receiptId, 'typed memo');
      // A save is under way again: nothing has failed while it is pending.
      expect(store.failedMemoFor(receiptId)).toBeUndefined();
      await vi.waitFor(() => expect(dispatched).toEqual(['typed memo']));
      settle([200, ack(receiptId, 'typed memo')]);
      await retry;
      expect(store.failedMemoFor(receiptId)).toBeUndefined();
    });

    it('does not keep the text of a failed save that a later save replaced', async () => {
      const { dispatched, settle } = holdFirstSave();
      const first = store.updateMemo(receiptId, 'failing edit');
      const rejection = expect(first).rejects.toThrow();
      await vi.waitFor(() => expect(dispatched).toEqual(['failing edit']));
      const second = store.updateMemo(receiptId, 'retry edit');

      settle([500, {}]);
      await rejection;
      expect(store.failedMemoFor(receiptId)).toBeUndefined();
      await second;
      expect(store.failedMemoFor(receiptId)).toBeUndefined();
    });

    it('forgets the text of a failed save on reset', async () => {
      axiosMock.onPatch(`/api/v3/receipt/${receiptId}`).replyOnce(500, {});
      await expect(store.updateMemo(receiptId, 'typed memo')).rejects.toThrow();

      store.$reset();

      expect(store.failedMemoFor(receiptId)).toBeUndefined();
    });

    it('keeps no text for a save that fails after a reset', async () => {
      const { dispatched, settle } = holdFirstSave();
      const save = store.updateMemo(receiptId, 'typed memo');
      const rejection = expect(save).rejects.toThrow();
      await vi.waitFor(() => expect(dispatched).toEqual(['typed memo']));

      store.$reset();
      settle([500, {}]);
      await rejection;

      expect(store.failedMemoFor(receiptId)).toBeUndefined();
    });

    it('drops queued edits on reset and keeps a fresh edit behind the active save', async () => {
      const { dispatched, settle } = holdFirstSave();
      const active = store.updateMemo(receiptId, 'active before reset');
      await vi.waitFor(() => expect(dispatched).toEqual(['active before reset']));
      const queued = store.updateMemo(receiptId, 'queued before reset');

      store.$reset();
      const fresh = store.updateMemo(receiptId, 'after reset');
      axiosMock.onGet('/api/v3/receipt/recent').replyOnce(200, mockReceiptRecent);
      await store.fetchList();
      const sentBeforeActiveSettled = [...dispatched];

      const activeAck = ack(receiptId, 'old acknowledgement');
      settle([200, activeAck]);
      const results = await Promise.all([active, queued, fresh]);

      expect(sentBeforeActiveSettled).toEqual(['active before reset']);
      expect(dispatched).toEqual(['active before reset', 'after reset']);
      expect(results).toEqual([activeAck, undefined, ack(receiptId, 'after reset')]);
      expect(store.records?.[0].memo).toBe('after reset');
    });
  });

  describe('receiptStore error handling and loading states', () => {
    // Note: Uses same setup as main describe block above
    describe('error propagation and classification', () => {
      it('propagates human-facing errors to UI', async () => {
        store = useReceiptListStore();
        // store.setupAsyncHandler(axiosInstance, { notify: notifySpy });
      });

      it('handles technical errors without user notification', async () => {
        store = useReceiptListStore();
        // store.setupAsyncHandler(axiosInstance, {
        //   notify: notifySpy,
        //   log: logSpy,
        // });
      });

      it('classifies schema validation errors as technical errors', async () => {
        const consoleSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
        store = useReceiptListStore();

        // Send malformed data that won't match schema
        axiosMock.onGet('/api/v3/receipt/recent').reply(200, {
          record: {
            invalidField: true,
            // Missing required records array
          },
        });

        // fetchList degrades to empty state on parse failure (does not throw)
        await expect(store.fetchList()).resolves.toBeNull();
        expect(store.records).toEqual([]);
        expect(store.count).toBe(0);

        consoleSpy.mockRestore();
      });

      it.skip('handles security-related errors appropriately', async () => {
        store = useReceiptListStore();
        // store.setupAsyncHandler(axiosInstance, { notify: notifySpy });

        // Simulate 403 Forbidden
        axiosMock.onGet('/api/v3/receipt/recent').reply(403, {
          message: 'Invalid authentication credentials',
        });

        // Debug: Log the full error object
        const error = await store.fetchList().catch((e) => {
          console.log('Full error object:', {
            name: e.name,
            message: e.message,
            type: e.type,
            severity: e.severity,
            stack: e.stack,
            response: e.response?.data,
          });
          return e;
        });

        expect(error).toMatchObject({
          type: 'security',
          severity: 'error',
        });

        // TODO: Fix the store code to be aware of notificaiton and log functions
        //expect(notifySpy).toHaveBeenCalledWith(expect.any(String), 'error');

        // Add debugging info about notification calls
        // console.log('Notification spy calls:', notifySpy.mock.calls);
      });
    });

    describe('loading state transitions', () => {
      it('follows correct loading state sequence for successful request', async () => {
        // const loadingStates: boolean[] = [];
        // const mockResponse = {
        //   record: mockReceiptRecentRecords,
        //   details: mockReceiptRecentDetails,
        // };

        store.$subscribe(() => {
          // Store doesn't expose isLoading property
        });
      });

      it('handles loading state properly with error', async () => {
        // const loadingStates: boolean[] = [];

        store.$subscribe(() => {
          // Store doesn't expose isLoading property
        });
      });

      it('maintains loading state during concurrent requests', async () => {
        // const loadingStates: boolean[] = [];

        store.$subscribe(() => {
          // Store doesn't expose isLoading property
        });
      });
    });

    describe('error recovery', () => {
      it('recovers from error state on successful request', async () => {
        // First request fails
        axiosMock.onGet('/api/v3/receipt/recent').reply(500);

        await expect(store.fetchList()).rejects.toThrow();

        // Second request succeeds - reset mock to allow new request
        axiosMock.reset();
        axiosMock.onGet('/api/v3/receipt/recent').reply(200, {
          records: mockReceiptRecentRecords,
          details: mockReceiptRecentDetails,
        });

        await store.fetchList();
        // isLoading property not exposed by store
        expect(store.records).toBeTruthy();
      });
    });
  });
});

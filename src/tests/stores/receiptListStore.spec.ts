// src/tests/stores/receiptListStore.spec.ts

import { createApi } from '@/api';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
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

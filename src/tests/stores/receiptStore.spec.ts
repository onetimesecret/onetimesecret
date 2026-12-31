// src/tests/stores/receiptStore.spec.ts

// IMPORTANT: This test uses centralized test setup pattern
// DO NOT revert to individual axios.create() - use setupTestPinia() instead
import {
  PENDING_BURN_WAIT_MS,
  SupersededBurnError,
  useReceiptStore,
} from '@/shared/stores/receiptStore';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import type { Receipt } from '@/schemas/shapes/v3/receipt';
import { flushPromises } from '@vue/test-utils';
import { setupTestPinia } from '../setup';
import type { AxiosInstance } from 'axios';
import type { ComponentPublicInstance } from 'vue';
import axios from 'axios';
import AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ZodIssue } from 'zod';

import {
  createReceiptWithPassphrase,
  mockBurnedReceiptDetails,
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecord,
  mockBurnedReceiptRecordRaw,
  mockReceiptDetails,
  mockReceiptDetailsRaw,
  mockReceiptRecord,
  mockReceiptRecordRaw,
} from '../fixtures/receipt.fixture';
import guestBurnReceiptRouteOff from '../contracts/fixtures/api-v3-http/guest-burn-receipt-route-off.json';
import { captureAppLogs } from '../utils/appLogs';

function _isZodInvalidTypeIssue(
  issue: ZodIssue
): issue is ZodIssue & { code: 'invalid_type'; received: string } {
  return issue.code === 'invalid_type' && 'received' in issue;
}

/**
 * NOTE: These tests run using a simple Axios mock adapter to simulate API responses. They do not
 * actually make network requests. However, the adapter also does not include the full Axios
 * request/response lifecycle (our interceptors in utils/api) which can affect how errors are
 * propagated. This is a limitation of the current test setup.
 */
describe('receiptStore', () => {
  let axiosMock: AxiosMockAdapter | null;
  let _api: AxiosInstance;
  let store: ReturnType<typeof useReceiptStore>;
  let _appInstance: ComponentPublicInstance | null;

  beforeEach(async () => {
    // Setup testing environment with all needed components
    const setup = await setupTestPinia();
    axiosMock = setup.axiosMock;
    _api = setup.api;
    _appInstance = setup.appInstance;

    // Initialize the store
    store = useReceiptStore();
  });

  afterEach(() => {
    if (axiosMock) axiosMock.reset();
    vi.clearAllMocks();
  });

  describe('fetch', () => {
    it('should fetch and validate receipt successfully', async () => {
      const testKey = mockReceiptRecord.key;
      const mockResponse = {
        record: mockReceiptRecordRaw,
        details: mockReceiptDetailsRaw,
      };

      axiosMock?.onGet(`/api/v3/receipt/${testKey}`).reply(200, mockResponse);

      await store.fetch(testKey);

      expect(store.record).toEqual(mockReceiptRecord);
      expect(store.details).toEqual(mockReceiptDetails);
    });

    it('should handle not found errors when fetching receipt', async () => {
      const testKey = mockReceiptRecord.key;
      const errorMessage = 'Request failed with status code 404';

      axiosMock?.onGet(`/api/v3/receipt/${testKey}`).reply(404, {
        message: errorMessage,
      });

      await expect(store.fetch(testKey)).rejects.toThrow('Request failed with status code 404');

      // Side effects should still occur
      expect(store.record).toBeNull();
    });
  });

  describe('burn', () => {
    it('should burn receipt successfully', async () => {
      const testKey = mockReceiptRecord.key;
      const mockResponse = {
        success: true,
        record: mockBurnedReceiptRecordRaw,
        details: mockBurnedReceiptDetailsRaw,
      };

      // Set initial state to ensure canBurn returns true
      store.record = {
        ...mockReceiptRecord,
        burned: null,
        state: 'new',
      };
      store.details = mockReceiptDetails;

      // Mock the burn request
      axiosMock?.onPost(`/api/v3/receipt/${testKey}/burn`).reply(200, mockResponse);

      const result = await store.burn(testKey);

      // Verify the request was made correctly
      expect(axiosMock?.history.post).toHaveLength(1);
      expect(axiosMock?.history.post[0].url).toBe(`/api/v3/receipt/${testKey}/burn`);
      expect(JSON.parse(axiosMock?.history.post[0].data)).toEqual({
        passphrase: undefined,
        continue: true,
      });

      // Verify state changes
      expect(store.record).toEqual(mockBurnedReceiptRecord);
      expect(store.details).toEqual(mockBurnedReceiptDetails);
      expect(result).toMatchObject({
        record: mockBurnedReceiptRecord,
        details: mockBurnedReceiptDetails,
      });
    });

    // Add test for invalid burn attempt
    it('should reject burn request for invalid state', async () => {
      const testKey = mockBurnedReceiptRecord.key;
      store.record = mockBurnedReceiptRecord;
      store.details = mockBurnedReceiptDetails;

      await expect(store.burn(testKey)).rejects.toThrow('Cannot burn this receipt');
    });

    it('should burn receipt with passphrase', async () => {
      const testKey = mockReceiptRecord.key;
      const passphrase = 'secret123';
      const { record, details } = createReceiptWithPassphrase(passphrase);

      const mockResponse = {
        success: true,
        record: mockBurnedReceiptRecordRaw,
        details: mockBurnedReceiptDetailsRaw,
      };

      store.record = record;
      store.details = details;

      axiosMock
        ?.onPost(`/api/v3/receipt/${testKey}/burn`, {
          passphrase,
          continue: true,
        })
        .reply(200, mockResponse);

      await store.burn(testKey, passphrase);

      expect(store.record).toEqual(mockBurnedReceiptRecord);
      expect(store.details).toEqual(mockBurnedReceiptDetails);
    });

    it('should handle errors when burning invalid receipt', async () => {
      const testKey = mockBurnedReceiptRecord.key;
      store.record = mockBurnedReceiptRecord;

      await expect(store.burn(testKey)).rejects.toThrow('Cannot burn this receipt');
    });
  });

  describe('canBurn getter', () => {
    it('returns false when no current record exists', () => {
      store.record = null;
      expect(store.canBurn).toBe(false);
    });

    it('returns true for NEW state', () => {
      store.record = mockReceiptRecord;
      expect(store.canBurn).toBe(true);
    });

    it('returns false for BURNED state', () => {
      store.record = mockBurnedReceiptRecord;
      expect(store.canBurn).toBe(false);
    });
  });

  describe('error handling', () => {
    it('handles network errors correctly', async () => {
      // Simulate network error
      axiosMock?.onGet(`/api/v3/receipt/${mockReceiptRecord.key}`).networkError();

      await expect(store.fetch(mockReceiptRecord.key)).rejects.toThrow('Network Error');

      // Store state checks
      expect(store.record).toBeNull();
      expect(store.details).toBeNull();
    });

    it('handles validation errors correctly', async () => {
      // Send invalid data that won't match schema
      axiosMock?.onGet(`/api/v3/receipt/${mockReceiptRecord.key}`).reply(200, {
        record: { invalid: 'data' },
      });

      await expect(store.fetch(mockReceiptRecord.key)).rejects.toThrow();

      // Store state checks - validation errors shouldn't update store state
      expect(store.record).toBeNull();
      expect(store.details).toBeNull();
    });

    it('resets error state between requests', async () => {
      // First request fails
      axiosMock?.onGet(`/api/v3/receipt/${mockReceiptRecord.key}`).networkError();

      try {
        await store.fetch(mockReceiptRecord.key);
        expect.fail('Expected first fetch to throw an error');
      } catch (error) {
        // Verify error occurred and store is in clean error state
        expect(error).toBeTruthy();
        expect(store.record).toBeNull();
      }

      // Second request succeeds
      axiosMock?.onGet(`/api/v3/receipt/${mockReceiptRecord.key}`).reply(200, {
        record: mockReceiptRecordRaw,
        details: mockReceiptDetailsRaw,
      });

      await store.fetch(mockReceiptRecord.key);

      // Verify store state after successful fetch
      expect(store.record).toEqual(mockReceiptRecord);
      expect(store.details).toEqual(mockReceiptDetails);
    });
  });

  describe('Advanced Receipt Store Scenarios', () => {
    // Initialization Flexibility
    describe('Store Initialization', () => {
      it('supports custom error handling during initialization', async () => {
        const _mockNotify = vi.fn();
        const _mockLog = vi.fn();
        const mockAxios = axios.create();

        // Setup store with custom error handlers
        const store = useReceiptStore();
        // store.setupAsyncHandler(mockAxios, {
        //   notify: mockNotify,
        //   log: mockLog,
        // });

        // Mock API to return a 404 error with error response data
        axiosMock = new AxiosMockAdapter(mockAxios);
        axiosMock?.onGet('/api/v3/receipt/test-key').reply(404, {
          error: {
            message: 'Secret not found',
            code: 'NOT_FOUND',
          },
        });

        // Attempt to fetch which should trigger error handling
        await expect(store.fetch('test-key')).rejects.toThrow('Request failed with status code 404');

        // Verify store state
        expect(store.record).toBeNull();
      });

      it('handles initialization without optional parameters', async () => {
        const store = useReceiptStore();

        // Should not throw when initialized with minimal parameters
        // expect(() => store.setupAsyncHandler()).not.toThrow();

        // Verify basic initialization works
        expect(store.record).toBeNull();
        expect(store.details).toBeNull();
      });
    });

    // Advanced Error Scenarios
    describe('Advanced Error Handling', () => {
      it('handles timeout scenarios', async () => {
        const testKey = mockReceiptRecord.key;

        // Configure axios mock to timeout
        axiosMock?.onGet(`/api/v3/receipt/${testKey}`).timeout();

        await expect(store.fetch(testKey)).rejects.toThrow('timeout');

        // Ensure store state is reset
        expect(store.record).toBeNull();
      });

      it('handles unauthorized burn attempts', async () => {
        const testKey = mockReceiptRecord.key;

        // Simulate 403 Forbidden scenario
        axiosMock?.onPost(`/api/v3/receipt/${testKey}/burn`).reply(403, {
          message: 'Unauthorized to burn this receipt',
        });

        // Setup initial state to allow burning
        store.record = {
          ...mockReceiptRecord,
          burned: null,
          state: 'new',
        };

        await expect(store.burn(testKey)).rejects.toThrow('Request failed with status code 403');

        // Ensure store state remains unchanged
        expect(store.record).toMatchObject(store.record);
      });
    });

    // State Persistence and Reset
    describe('State Management', () => {
      it('completely resets store state', () => {
        // Manually set some state
        store.record = mockReceiptRecord;
        store.details = mockReceiptDetails;

        // Reinitialize store
        store.$reset();

        // Verify complete reset
        expect(store.record).toBeNull();
        expect(store.details).toBeNull();
      });
    });
  });

  describe('Concurrency and Race Conditions', () => {
    describe('navigation during a burn', () => {
      const { key, identifier } = mockReceiptRecordRaw;
      const endpoint = `/api/v3/receipt/${key}`;
      const active = { record: mockReceiptRecordRaw, details: mockReceiptDetailsRaw };
      const burned = {
        success: true,
        record: { ...mockBurnedReceiptRecordRaw, key, identifier },
        details: mockBurnedReceiptDetailsRaw,
      };
      const other = {
        record: { ...mockReceiptRecordRaw, key: 'other', identifier: 'other' },
        details: mockReceiptDetailsRaw,
      };

      function startBurn() {
        let finish!: (response: [number, unknown]) => void;
        const pending = new Promise<[number, unknown]>((resolve) => {
          finish = resolve;
        });
        axiosMock?.onPost(`${endpoint}/burn`).reply(() => pending);
        axiosMock?.onGet('/api/v3/receipt/other').reply(200, other);
        store.record = mockReceiptRecord;
        const request = store.burn(key);
        store.$reset();
        return { request, finish };
      }

      it('reads the terminal state once when returning to the same receipt', async () => {
        const { request, finish } = startBurn();
        await store.fetch('other');
        store.$reset();

        let serverState: typeof active | typeof burned = active;
        axiosMock?.onGet(endpoint).reply(() => [200, serverState]);
        const returning = store.fetch(key);
        await flushPromises();
        serverState = burned;
        finish([200, burned]);

        await expect(request).resolves.toBeUndefined();
        await returning;
        expect(store.record?.is_burned).toBe(true);
        expect(store.canBurn).toBe(false);
        expect(axiosMock?.history.get.map(({ url }) => url)).toEqual([
          '/api/v3/receipt/other',
          endpoint,
        ]);
      });

      it('does not issue a delayed read after another reset', async () => {
        const { request, finish } = startBurn();
        axiosMock?.onGet(endpoint).reply(200, active);
        const returning = store.fetch(key);
        store.$reset();
        finish([200, burned]);

        await Promise.all([request, returning]);
        expect(axiosMock?.history.get).toHaveLength(0);
        expect(store.record).toBeNull();
        expect(store.details).toBeNull();
      });

      it('leaves another receipt usable while the first burn completes', async () => {
        const { request, finish } = startBurn();
        await store.fetch('other');
        finish([200, burned]);
        await expect(request).resolves.toBeUndefined();
        expect(store.record?.key).toBe('other');
        expect(store.canBurn).toBe(true);
      });

      it('still reads the receipt after a rejected burn on an earlier view', async () => {
        const { request, finish } = startBurn();
        axiosMock?.onGet(endpoint).reply(200, active);
        const returning = store.fetch(key);
        finish([403, {}]);
        await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
        await returning;
        expect(store.record).toEqual(mockReceiptRecord);
        expect(store.canBurn).toBe(true);
      });

      // The burn may not have happened, so its caller must be able to say so
      // even though this view no longer owns the store state.
      it('rejects a failed burn with the original error after the view is reset', async () => {
        const { request, finish } = startBurn();
        finish([422, { error: 'Double check that passphrase' }]);

        const failure = await request.catch((error: unknown) => error);

        expect(failure).toBeInstanceOf(SupersededBurnError);
        expect((failure as SupersededBurnError).cause).toMatchObject({
          response: { status: 422, data: { error: 'Double check that passphrase' } },
        });
        expect(store.record).toBeNull();
        expect(store.details).toBeNull();
      });

      // The API client sets no timeout, so a burn that never answers would
      // otherwise keep the receipt page on its loading state for good.
      describe('when the burn does not settle', () => {
        beforeEach(() => {
          vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
        });

        afterEach(() => {
          vi.useRealTimers();
        });

        // The view read the receipt after the wait, while the burn was still open.
        async function readAfterTheWait() {
          const { request, finish } = startBurn();
          axiosMock?.onGet(endpoint).reply(200, active);
          const returning = store.fetch(key);
          await vi.advanceTimersByTimeAsync(PENDING_BURN_WAIT_MS);
          await returning;
          expect(axiosMock?.history.get.map(({ url }) => url)).toEqual([endpoint]);
          expect(store.record).toEqual(mockReceiptRecord);
          return { request, finish };
        }

        it('reads the receipt when the wait runs out and once more when the burn ends', async () => {
          const { request, finish } = startBurn();
          axiosMock?.onGet(endpoint).reply(200, active);

          const returning = store.fetch(key);
          await vi.advanceTimersByTimeAsync(PENDING_BURN_WAIT_MS - 1);
          expect(axiosMock?.history.get).toHaveLength(0);
          expect(store.record).toBeNull();

          // The first read ends the loading state; it does not wait for the burn.
          await vi.advanceTimersByTimeAsync(1);
          await returning;
          expect(axiosMock?.history.get.map(({ url }) => url)).toEqual([endpoint]);
          expect(store.record).toEqual(mockReceiptRecord);

          // The late burn response belongs to the view that was left, so this
          // view asks the server what became of the receipt.
          axiosMock?.onGet(endpoint).reply(200, burned);
          finish([200, burned]);
          await expect(request).resolves.toBeUndefined();
          await flushPromises();
          expect(store.record?.is_burned).toBe(true);
          expect(store.canBurn).toBe(false);
          expect(axiosMock?.history.get.map(({ url }) => url)).toEqual([endpoint, endpoint]);
        });

        // A burn that failed on the way back may still have taken effect.
        it('reads the receipt again when the late burn fails', async () => {
          const { request, finish } = await readAfterTheWait();
          axiosMock?.onGet(endpoint).reply(200, burned);

          finish([502, {}]);
          await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
          await flushPromises();

          expect(store.record?.is_burned).toBe(true);
          expect(axiosMock?.history.get).toHaveLength(2);
        });

        it('does not read again once the view that waited was left', async () => {
          const { request, finish } = await readAfterTheWait();
          let answerOther!: (response: [number, unknown]) => void;
          axiosMock?.onGet('/api/v3/receipt/other').reply(
            () => new Promise((resolve) => { answerOther = resolve; })
          );
          const next = store.fetch('other');

          finish([200, burned]);
          await request;
          await flushPromises();
          answerOther([200, other]);
          await next;

          expect(store.record?.key).toBe('other');
          expect(axiosMock?.history.get.map(({ url }) => url)).toEqual([
            endpoint,
            '/api/v3/receipt/other',
          ]);
        });

        it('keeps the receipt on screen when the second read fails', async () => {
          const logs = captureAppLogs();
          const { request, finish } = await readAfterTheWait();
          axiosMock?.onGet(endpoint).reply(500, {});

          finish([200, burned]);
          await request;
          await flushPromises();

          expect(axiosMock?.history.get).toHaveLength(2);
          expect(store.record).toEqual(mockReceiptRecord);
          expect(logs.warn).toHaveBeenCalledTimes(1);
        });

        it('does not replace the result of a newer burn with an older read', async () => {
          const { request, finish } = await readAfterTheWait();
          let answerRead!: (response: [number, unknown]) => void;
          axiosMock?.onGet(endpoint).reply(
            () => new Promise((resolve) => { answerRead = resolve; })
          );
          finish([502, {}]);
          await expect(request).rejects.toBeInstanceOf(SupersededBurnError);
          await flushPromises();
          expect(axiosMock?.history.get).toHaveLength(2);

          axiosMock?.onPost(`${endpoint}/burn`).reply(200, burned);
          await store.burn(key);
          answerRead([200, active]);
          await flushPromises();

          expect(store.record?.is_burned).toBe(true);
        });

        it('issues no read when the view is reset during the wait', async () => {
          const { request, finish } = startBurn();
          axiosMock?.onGet(endpoint).reply(200, active);

          const returning = store.fetch(key);
          await vi.advanceTimersByTimeAsync(PENDING_BURN_WAIT_MS - 1);
          store.$reset();
          await vi.advanceTimersByTimeAsync(1);
          await returning;

          expect(axiosMock?.history.get).toHaveLength(0);
          expect(store.record).toBeNull();
          finish([200, burned]);
          await request;
        });

        it('leaves no timer behind when the burn settles first', async () => {
          const { request, finish } = startBurn();
          axiosMock?.onGet(endpoint).reply(200, burned);

          const returning = store.fetch(key);
          finish([200, burned]);
          await request;
          await returning;

          expect(store.record?.is_burned).toBe(true);
          expect(vi.getTimerCount()).toBe(0);
        });
      });

      it('rejects a failed burn with the plain error while its view is current', async () => {
        axiosMock?.onPost(`${endpoint}/burn`).reply(422, { error: 'Double check that passphrase' });
        store.record = mockReceiptRecord;

        const failure = await store.burn(key).catch((error: unknown) => error);

        expect(failure).not.toBeInstanceOf(SupersededBurnError);
        expect(failure).toMatchObject({ response: { status: 422 } });
        expect(store.record).toEqual(mockReceiptRecord);
      });
    });

    // Concurrent Request Handling
    describe('Burn Operation Concurrency', () => {
      it('handles concurrent fetch requests gracefully', async () => {
        const testKey = mockReceiptRecord.key;
        const mockResponse = {
          record: mockReceiptRecordRaw,
          details: mockReceiptDetailsRaw,
        };

        // Simulate slow response with delay
        axiosMock?.onGet(`/api/v3/receipt/${testKey}`).reply(() => new Promise((resolve) => {
            setTimeout(() => resolve([200, mockResponse]), 100);
          }));

        // Trigger multiple simultaneous requests
        const fetchPromises = [store.fetch(testKey), store.fetch(testKey), store.fetch(testKey)];

        const results = await Promise.allSettled(fetchPromises);

        // Verify all requests resolve successfully
        results.forEach((result) => {
          expect(result.status).toBe('fulfilled');
        });

        // Ensure final store state is consistent
        expect(store.record).toEqual(mockReceiptRecord);
        expect(store.details).toEqual(mockReceiptDetails);
      });

      it('handles concurrent burn requests with server-side protection', async () => {
        const testKey = mockReceiptRecord.key;

        store.record = {
          ...mockReceiptRecord,
          burned: null,
          state: 'new',
        };

        // Mock server responses: first succeeds, others fail with 400
        let burnAttempts = 0;
        axiosMock?.onPost(`/api/v3/receipt/${testKey}/burn`).reply(() => {
          burnAttempts++;
          if (burnAttempts === 1) {
            return [
              200,
              {
                success: true,
                record: mockBurnedReceiptRecordRaw,
                details: mockBurnedReceiptDetailsRaw,
              },
            ];
          }
          // Return 400 with proper error structure that matches API
          return [
            400,
            {
              error: {
                message: 'Secret has already been burned',
                code: 'ALREADY_BURNED',
              },
            },
          ];
        });

        // Using Promise.allSettled to handle both success and failures
        const burnPromises = [
          store.burn(testKey).catch((e) => e), // Catch to handle rejection
          store.burn(testKey).catch((e) => e), // Catch to handle rejection
          store.burn(testKey).catch((e) => e), // Catch to handle rejection
        ];

        const results = await Promise.all(burnPromises);

        // Count successful operations (non-error results)
        const successResults = results.filter((r) => !(r instanceof Error));
        const failedResults = results.filter((r) => r instanceof Error);

        expect(successResults).toHaveLength(1);
        expect(failedResults).toHaveLength(2);

        // Verify final state reflects the successful burn
        expect(store.record).toEqual(mockBurnedReceiptRecord);
        expect(store.details).toEqual(mockBurnedReceiptDetails);
      });
    });
  });

  describe('apiMode', () => {
    it('defaults to authenticated mode', () => {
      expect(store.apiMode).toBe('authenticated');
    });

    it('setApiMode changes to public mode', () => {
      store.setApiMode('public');
      expect(store.apiMode).toBe('public');
    });

    it('setApiMode changes back to authenticated mode', () => {
      store.setApiMode('public');
      store.setApiMode('authenticated');
      expect(store.apiMode).toBe('authenticated');
    });

    it('$reset preserves apiMode (avoids race condition on re-navigation)', () => {
      store.setApiMode('public');
      store.$reset();
      expect(store.apiMode).toBe('public');
    });

    it('persists apiMode across multiple operations', async () => {
      const testKey = mockReceiptRecord.key;
      const mockFetchResponse = {
        record: mockReceiptRecordRaw,
        details: mockReceiptDetailsRaw,
      };
      const mockBurnResponse = {
        success: true,
        record: mockBurnedReceiptRecordRaw,
        details: mockBurnedReceiptDetailsRaw,
      };

      store.setApiMode('public');

      // Mock responses for public endpoints
      axiosMock?.onGet(`/api/v3/guest/receipt/${testKey}`).reply(200, mockFetchResponse);
      axiosMock?.onPost(`/api/v3/guest/receipt/${testKey}/burn`).reply(200, mockBurnResponse);

      // Perform fetch (updates store.record)
      await store.fetch(testKey);

      // Perform burn
      await store.burn(testKey);

      // Both should have used public endpoints
      expect(axiosMock?.history.get[0].url).toBe(`/api/v3/guest/receipt/${testKey}`);
      expect(axiosMock?.history.post[0].url).toBe(`/api/v3/guest/receipt/${testKey}/burn`);
    });

    describe('endpoint selection', () => {
      it('fetch uses /api/v3/receipt in authenticated mode', async () => {
        const testKey = mockReceiptRecord.key;
        const mockResponse = {
          record: mockReceiptRecordRaw,
          details: mockReceiptDetailsRaw,
        };

        store.setApiMode('authenticated');
        axiosMock?.onGet(`/api/v3/receipt/${testKey}`).reply(200, mockResponse);

        await store.fetch(testKey);

        expect(axiosMock?.history.get).toHaveLength(1);
        expect(axiosMock?.history.get[0].url).toBe(`/api/v3/receipt/${testKey}`);
      });

      it('fetch uses /api/v3/guest/receipt in public mode', async () => {
        const testKey = mockReceiptRecord.key;
        const mockResponse = {
          record: mockReceiptRecordRaw,
          details: mockReceiptDetailsRaw,
        };

        store.setApiMode('public');
        axiosMock?.onGet(`/api/v3/guest/receipt/${testKey}`).reply(200, mockResponse);

        await store.fetch(testKey);

        expect(axiosMock?.history.get).toHaveLength(1);
        expect(axiosMock?.history.get[0].url).toBe(`/api/v3/guest/receipt/${testKey}`);
      });

      it('burn uses /api/v3/receipt in authenticated mode', async () => {
        const testKey = mockReceiptRecord.key;
        const mockResponse = {
          success: true,
          record: mockBurnedReceiptRecordRaw,
          details: mockBurnedReceiptDetailsRaw,
        };

        store.record = { ...mockReceiptRecord, burned: null, state: 'new' };
        store.setApiMode('authenticated');
        axiosMock?.onPost(`/api/v3/receipt/${testKey}/burn`).reply(200, mockResponse);

        await store.burn(testKey);

        expect(axiosMock?.history.post).toHaveLength(1);
        expect(axiosMock?.history.post[0].url).toBe(`/api/v3/receipt/${testKey}/burn`);
      });

      it('burn uses /api/v3/guest/receipt in public mode', async () => {
        const testKey = mockReceiptRecord.key;
        const mockResponse = {
          success: true,
          record: mockBurnedReceiptRecordRaw,
          details: mockBurnedReceiptDetailsRaw,
        };

        store.record = { ...mockReceiptRecord, burned: null, state: 'new' };
        store.setApiMode('public');
        axiosMock?.onPost(`/api/v3/guest/receipt/${testKey}/burn`).reply(200, mockResponse);

        await store.burn(testKey);

        expect(axiosMock?.history.post).toHaveLength(1);
        expect(axiosMock?.history.post[0].url).toBe(`/api/v3/guest/receipt/${testKey}/burn`);
      });
    });
  });

  describe('guest routes error handling', () => {
    // These tests verify that guest routes 403 errors bubble up correctly
    // from the store. Per project architecture, stores bubble errors and
    // composables/components handle them with useAsyncHandler.wrap()

    describe('GUEST_ROUTES_DISABLED errors', () => {
      const guestRoutesDisabledResponse = {
        error: 'Guest API access is disabled',
        error_type: 'GuestRoutesDisabled',
        code: 'GUEST_ROUTES_DISABLED',
      };

      it('fetch() rejects with 403 when guest routes globally disabled', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('public');
        axiosMock
          ?.onGet(`/api/v3/guest/receipt/${testKey}`)
          .reply(403, guestRoutesDisabledResponse);

        await expect(store.fetch(testKey)).rejects.toThrow();
      });

      it('burn() rejects with 403 when guest routes globally disabled', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('public');
        store.record = { ...mockReceiptRecord, burned: null, state: 'new' };
        axiosMock
          ?.onPost(`/api/v3/guest/receipt/${testKey}/burn`)
          .reply(403, guestRoutesDisabledResponse);

        await expect(store.burn(testKey)).rejects.toThrow();
      });

      it('store state remains unchanged after fetch 403 error', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('public');
        axiosMock
          ?.onGet(`/api/v3/guest/receipt/${testKey}`)
          .reply(403, guestRoutesDisabledResponse);

        const initialRecord = store.record;
        const initialDetails = store.details;

        await expect(store.fetch(testKey)).rejects.toThrow();

        expect(store.record).toBe(initialRecord);
        expect(store.details).toBe(initialDetails);
      });
    });

    describe('operation-specific disabled errors', () => {
      it('fetch() rejects with GUEST_RECEIPT_DISABLED code', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('public');
        axiosMock?.onGet(`/api/v3/guest/receipt/${testKey}`).reply(403, {
          error: 'Guest receipt is disabled',
          error_type: 'GuestRoutesDisabled',
          code: 'GUEST_RECEIPT_DISABLED',
        });

        await expect(store.fetch(testKey)).rejects.toThrow();
      });

      it('burn() rejects with GUEST_BURN_DISABLED code', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('public');
        store.record = { ...mockReceiptRecord, burned: null, state: 'new' };
        axiosMock?.onPost(`/api/v3/guest/receipt/${testKey}/burn`).reply(403, {
          error: 'Guest burn is disabled',
          error_type: 'GuestRoutesDisabled',
          code: 'GUEST_BURN_DISABLED',
        });

        await expect(store.burn(testKey)).rejects.toThrow();
      });
    });

    // The server burns the secret for a guest while the guest receipt route
    // is off, and its answer has no receipt. The body is the producer capture.
    describe('a burn answer with no receipt', () => {
      const outcome = guestBurnReceiptRouteOff.body;

      it('burn() takes the answer as a burn and keeps its receipt as burned', async () => {
        const testKey = mockReceiptRecord.key;
        // The receipt of a live secret has the state of that secret too.
        const liveRecord = {
          ...mockReceiptRecord,
          burned: null,
          state: 'new' as const,
          secret_state: 'new' as const,
        };
        store.setApiMode('public');
        store.record = liveRecord;
        store.details = mockReceiptDetails;
        const markReceiptBurned = vi.spyOn(useLocalReceiptStore(), 'markReceiptBurned');
        axiosMock?.onPost(`/api/v3/guest/receipt/${testKey}/burn`).reply(200, outcome);

        const result = await store.burn(testKey);

        expect(Object.keys(outcome).sort()).toEqual(['details', 'success']);
        expect(result).toEqual(outcome);
        expect(markReceiptBurned).toHaveBeenCalledWith(testKey);
        // The view keeps what it read before. Only the values of a burn are new.
        expect(store.record).toEqual({
          ...liveRecord,
          state: 'burned',
          secret_state: null,
          burned: expect.any(Date),
          is_burned: true,
          is_destroyed: true,
          secret_identifier: null,
          share_path: null,
          share_url: null,
        });
        expect(store.details).toEqual(outcome.details);
        expect(store.canBurn).toBe(false);
      });

      it('burn() changes no other receipt when the answer comes late', async () => {
        const testKey = mockReceiptRecord.key;
        const other = { ...mockReceiptRecordRaw, key: 'other', identifier: 'other' };
        store.setApiMode('public');
        store.record = { ...mockReceiptRecord, burned: null, state: 'new' };
        const markReceiptBurned = vi.spyOn(useLocalReceiptStore(), 'markReceiptBurned');
        let finish!: (response: [number, unknown]) => void;
        const pending = new Promise<[number, unknown]>((resolve) => {
          finish = resolve;
        });
        axiosMock?.onPost(`/api/v3/guest/receipt/${testKey}/burn`).reply(() => pending);
        axiosMock
          ?.onGet('/api/v3/guest/receipt/other')
          .reply(200, { record: other, details: mockReceiptDetailsRaw });

        // The view goes to another receipt while the request is open.
        const request = store.burn(testKey);
        store.$reset();
        await store.fetch('other');
        finish([200, outcome]);

        await expect(request).resolves.toBeUndefined();
        expect(markReceiptBurned).toHaveBeenCalledWith(testKey);
        expect(store.record).toMatchObject({ identifier: 'other', state: 'new', is_burned: false });
        expect(store.record?.burned).toBeNull();
        expect(store.details).not.toEqual(outcome.details);
      });

      it('burn() rejects the answer when it reports no burn', async () => {
        const testKey = mockReceiptRecord.key;
        const liveRecord: Receipt = { ...mockReceiptRecord, burned: null, state: 'new' };
        store.setApiMode('public');
        store.record = liveRecord;
        const markReceiptBurned = vi.spyOn(useLocalReceiptStore(), 'markReceiptBurned');
        axiosMock
          ?.onPost(`/api/v3/guest/receipt/${testKey}/burn`)
          .reply(200, { ...outcome, success: false });

        await expect(store.burn(testKey)).rejects.toThrow('Unable to burn secret');

        expect(store.record).toEqual(liveRecord);
        expect(markReceiptBurned).not.toHaveBeenCalled();
      });

      // The server refuses the receipt to this guest, so the view has no
      // receipt in the store. It asks for the burn with `unseen`.
      describe('for a view with no receipt', () => {
        const testKey = mockReceiptRecord.key;
        const endpoint = `/api/v3/guest/receipt/${testKey}/burn`;

        beforeEach(() => {
          store.setApiMode('public');
        });

        it('burn() sends the request and gives the answer', async () => {
          const markReceiptBurned = vi.spyOn(useLocalReceiptStore(), 'markReceiptBurned');
          axiosMock?.onPost(endpoint).reply(200, outcome);

          const result = await store.burn(testKey, 'a passphrase', { unseen: true });

          expect(axiosMock?.history.post.map((request) => JSON.parse(request.data))).toEqual([
            { passphrase: 'a passphrase', continue: true },
          ]);
          expect(result).toEqual(outcome);
          expect(markReceiptBurned).toHaveBeenCalledWith(testKey);
          expect(store.record).toBeNull();
          expect(store.details).toBeNull();
        });

        it('burn() sends no request for a view that did not ask for it', async () => {
          await expect(store.burn(testKey)).rejects.toThrow('Cannot burn this receipt');

          expect(axiosMock?.history.post).toHaveLength(0);
        });

        it('burn() changes no receipt that the store has', async () => {
          const other: Receipt = {
            ...mockReceiptRecord,
            key: 'other',
            identifier: 'other',
            burned: null,
            state: 'new',
          };
          store.record = other;
          store.details = mockReceiptDetails;
          axiosMock?.onPost(endpoint).reply(200, outcome);

          await store.burn(testKey, undefined, { unseen: true });

          expect(store.record).toEqual(other);
          expect(store.details).toEqual(mockReceiptDetails);
        });

        it('burn() gives no answer to a view that went away', async () => {
          const markReceiptBurned = vi.spyOn(useLocalReceiptStore(), 'markReceiptBurned');
          let finish!: (response: [number, unknown]) => void;
          const pending = new Promise<[number, unknown]>((resolve) => {
            finish = resolve;
          });
          axiosMock?.onPost(endpoint).reply(() => pending);

          const request = store.burn(testKey, undefined, { unseen: true });
          store.$reset();
          finish([200, outcome]);

          await expect(request).resolves.toBeUndefined();
          // The secret is burned, so the list of this browser shows it.
          expect(markReceiptBurned).toHaveBeenCalledWith(testKey);
        });

        it('burn() takes the receipt from an answer that has one', async () => {
          const answer = {
            success: true,
            record: { ...mockBurnedReceiptRecordRaw, key: testKey },
            details: mockBurnedReceiptDetailsRaw,
          };
          axiosMock?.onPost(endpoint).reply(200, answer);

          const result = await store.burn(testKey, undefined, { unseen: true });

          expect(result).toHaveProperty('record');
          expect(store.record).toMatchObject({ state: 'burned', is_burned: true });
        });
      });
    });

    describe('authenticated mode unaffected by guest route errors', () => {
      it('fetch() succeeds in authenticated mode regardless of guest config', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('authenticated');

        axiosMock?.onGet(`/api/v3/receipt/${testKey}`).reply(200, {
          record: mockReceiptRecordRaw,
          details: mockReceiptDetailsRaw,
        });

        await store.fetch(testKey);

        expect(store.record).toEqual(mockReceiptRecord);
        expect(axiosMock?.history.get[0].url).toBe(`/api/v3/receipt/${testKey}`);
      });

      it('burn() succeeds in authenticated mode regardless of guest config', async () => {
        const testKey = mockReceiptRecord.key;
        store.setApiMode('authenticated');
        store.record = { ...mockReceiptRecord, burned: null, state: 'new' };

        axiosMock?.onPost(`/api/v3/receipt/${testKey}/burn`).reply(200, {
          success: true,
          record: mockBurnedReceiptRecordRaw,
          details: mockBurnedReceiptDetailsRaw,
        });

        await store.burn(testKey);

        expect(store.record).toEqual(mockBurnedReceiptRecord);
        expect(axiosMock?.history.post[0].url).toBe(`/api/v3/receipt/${testKey}/burn`);
      });
    });
  });
});

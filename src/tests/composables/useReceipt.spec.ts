// src/tests/composables/useReceipt.spec.ts

import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { burnOutcomeResponseSchema } from '@/schemas/api/base';
import { useReceipt } from '@/shared/composables/useReceipt';
import type { Receipt, ReceiptDetails } from '@/schemas/shapes/v3/receipt';
import { AxiosError } from 'axios';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { SupersededBurnError, useReceiptStore } from '@/shared/stores/receiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { createPinia, setActivePinia } from 'pinia';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { Router, useRouter } from 'vue-router';
import { getRouter } from 'vue-router-mock';

import {
  mockBurnedReceiptRecord,
  mockReceiptDetails,
  mockReceiptRecord,
} from '../fixtures/receipt.fixture';
import guestBurnReceiptRouteOff from '../contracts/fixtures/api-v3-http/guest-burn-receipt-route-off.json';
import { captureAppLogs } from '@/tests/utils/appLogs';

// Mock vue-i18n for useAsyncHandler dependency. A message with parameters
// renders as its key followed by them, so a test can assert on both.
vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string, params?: Record<string, unknown>) =>
      params ? `${key} ${JSON.stringify(params)}` : key,
  }),
}));

vi.mock('@/shared/stores/authStore');
// Only the store is replaced: SupersededBurnError stays the real class, so
// the composable's instanceof check and the error's cause behave as shipped.
vi.mock('@/shared/stores/receiptStore', async (importOriginal) => ({
  ...(await importOriginal<typeof import('@/shared/stores/receiptStore')>()),
  useReceiptStore: vi.fn(),
}));
vi.mock('@/shared/stores/notificationsStore');
vi.mock('vue-router');

const storeMock: Partial<ReturnType<typeof useReceiptStore>> = {
  fetch: vi.fn(),
  record: mockReceiptRecord,
  details: mockReceiptDetails,
  setApiMode: vi.fn(),
  $reset: vi.fn(),
};

const authStoreMock: Partial<ReturnType<typeof useAuthStore>> = {
  isAuthenticated: true,
};

const notificationsMock: Partial<ReturnType<typeof useNotificationsStore>> = {
  show: vi.fn(),
};

const mockRouter: Router = getRouter();

vi.mocked(useRouter).mockReturnValue(mockRouter);
vi.mocked(useAuthStore).mockReturnValue(authStoreMock as ReturnType<typeof useAuthStore>);
vi.mocked(useReceiptStore).mockReturnValue(storeMock as ReturnType<typeof useReceiptStore>);
vi.mocked(useNotificationsStore).mockReturnValue(
  notificationsMock as ReturnType<typeof useNotificationsStore>
);

describe('useReceipt', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });

  describe('lifecycle', () => {
    // record/details/canBurn are real `ref()`s here (not the unwrapped values
    // Pinia's Store<> type presents) so storeToRefs(store) - which special-
    // cases "already a ref" (see Pinia's storeToRefs source) and otherwise
    // DROPS plain-value keys entirely - actually returns live, mutable refs
    // for these tests to read/assert against. That intentional shape doesn't
    // structurally match Store<"receipt", ...>, hence the `unknown` bridge.
    const store = {
      init: vi.fn(),
      fetch: vi.fn().mockResolvedValue(mockReceiptRecord),
      burn: vi.fn().mockResolvedValue(undefined),
      record: ref(null),
      details: ref(null),
      canBurn: ref(false),
      setApiMode: vi.fn(),
      $reset: vi.fn(),
    };

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
    });

    it('should initialize with empty state', () => {
      const { record, details, isLoading, passphrase } = useReceipt('test-key');

      expect(record.value).toBeNull();
      expect(details.value).toBeNull();
      expect(isLoading.value).toBe(false);
      expect(passphrase.value).toBe('');
    });

    it('should cleanup state on reset', () => {
      const { reset, passphrase } = useReceipt('test-key');

      passphrase.value = 'secret123';
      reset();

      expect(passphrase.value).toBe('');
      expect(store.$reset).toHaveBeenCalled();
    });
  });

  describe('lifecycle', () => {
    it('should handle error state reset', () => {
      const { error, reset } = useReceipt('test-key');
      error.value = {
        name: 'ApplicationError' as const,
        message: 'Test error',
        type: 'human',
        severity: 'error',
        code: null,
      };
      reset();
      expect(error.value).toBeNull();
    });

    it('should handle loading state', () => {
      const { isLoading } = useReceipt('test-key');
      expect(isLoading.value).toBe(false);
    });

    it('should initialize with empty passphrase', () => {
      const { passphrase } = useReceipt('test-key');
      expect(passphrase.value).toBe('');
    });
  });

  describe('router integration', () => {
    // Only `push` is exercised by these tests (see assertions below). Cast via
    // `unknown`, matching the pattern used elsewhere in this file (e.g. the
    // 'burning secrets' describe block): a real Router has many more required
    // members (resolve, addRoute, currentRoute as a full RouteLocationNormalizedLoaded,
    // etc.) that a hand-rolled mock has no need to implement.
    const routerMock = {
      push: vi.fn(),
      replace: vi.fn(),
      back: vi.fn(),
      forward: vi.fn(),
      go: vi.fn(),
    } as unknown as Router;

    beforeEach(() => {
      vi.mocked(useRouter).mockReturnValue(routerMock);
      // Note: `isLoading` is NOT part of ReceiptStore's shape - it's a local
      // ref inside useReceipt() itself (driven by useAsyncHandler's wrap()),
      // never read from the store. Omitted here accordingly.
      //
      // record/details/canBurn are real `ref()`s (see the 'lifecycle' describe
      // block above for why), so this bridges through `unknown` rather than
      // matching Store<"receipt", ...>'s unwrapped shape directly.
      const storeMock = {
        burn: vi.fn().mockResolvedValue({ record: mockBurnedReceiptRecord }),
        canBurn: ref(true),
        fetch: vi.fn(),
        record: ref(null),
        details: ref(null),
        setApiMode: vi.fn(),
        $reset: vi.fn(),
      };
      vi.mocked(useReceiptStore).mockReturnValue(
        storeMock as unknown as ReturnType<typeof useReceiptStore>
      );
    });

    it('should redirect after burn with correct params', async () => {
      const { burn } = useReceipt('test-key');
      await burn();

      expect(routerMock.push).toHaveBeenCalledWith({
        name: 'Receipt link',
        params: { receiptIdentifier: 'test-key' },
        query: expect.objectContaining({
          ts: expect.any(String),
        }),
      });
    });

    // The server gives a guest no receipt while the guest receipt route is
    // off, and it refuses the receipt view too. The view stays where it is.
    it('stays on the view after a burn answer with no receipt', async () => {
      // The store gives the parsed answer. The capture is the body that the
      // server sent, so the schema reads it here as the store does.
      vi.mocked(useReceiptStore().burn).mockResolvedValueOnce(
        burnOutcomeResponseSchema.parse(guestBurnReceiptRouteOff.body)
      );

      const { burn, receiptWithheld } = useReceipt('test-key');
      await burn();

      expect(routerMock.push).not.toHaveBeenCalled();
      // The view then offers no link to the receipt page.
      expect(receiptWithheld.value).toBe(true);
    });

    it('skips the burn redirect after a cancelled navigation attempt', async () => {
      const { createRouter, createMemoryHistory } =
        await vi.importActual<typeof import('vue-router')>('vue-router');
      const router = createRouter({
        history: createMemoryHistory(),
        routes: [
          { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: {} },
          { path: '/away', component: {} },
        ],
      });
      watchNavigationAttempts(router);
      await router.push('/receipt/abc');
      router.beforeEach((to) => to.path !== '/away');
      const push = vi.spyOn(router, 'push');
      vi.mocked(useRouter).mockReturnValueOnce(router);
      vi.mocked(useReceiptStore().burn).mockImplementationOnce(async () => {
        await router.push('/away');
        return { shrimp: 'test', success: true, record: mockBurnedReceiptRecord };
      });

      await useReceipt('abc').burn();

      expect(push).toHaveBeenCalledExactlyOnceWith('/away');
      expect(router.currentRoute.value.fullPath).toBe('/receipt/abc');
    });

    // The navigation went nowhere, so the view is still there. The secret
    // is burned, and the view must show that.
    it('tells the view about an answer with no receipt after a cancelled navigation', async () => {
      const { createRouter, createMemoryHistory } =
        await vi.importActual<typeof import('vue-router')>('vue-router');
      const router = createRouter({
        history: createMemoryHistory(),
        routes: [
          { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: {} },
          { path: '/away', component: {} },
        ],
      });
      watchNavigationAttempts(router);
      await router.push('/receipt/abc');
      router.beforeEach((to) => to.path !== '/away');
      const push = vi.spyOn(router, 'push');
      vi.mocked(useRouter).mockReturnValueOnce(router);
      vi.mocked(useReceiptStore().burn).mockImplementationOnce(async () => {
        await router.push('/away');
        return burnOutcomeResponseSchema.parse(guestBurnReceiptRouteOff.body);
      });

      const { burn, receiptWithheld } = useReceipt('abc');
      await burn();

      expect(receiptWithheld.value).toBe(true);
      expect(push).toHaveBeenCalledExactlyOnceWith('/away');
    });

    it('should include timestamp in redirect query', async () => {
      const { burn } = useReceipt('test-key');
      vi.useFakeTimers();
      const now = new Date('2024-01-01');
      vi.setSystemTime(now);

      await burn();

      expect(routerMock.push).toHaveBeenCalledWith(
        expect.objectContaining({
          query: { ts: now.getTime().toString() },
        })
      );

      vi.useRealTimers();
    });
  });

  describe('fetching receipt', () => {
    // record/details are real `ref()`s (see the 'lifecycle' describe block
    // above for why: storeToRefs(store) needs an actual ref to pass through)
    // so the fetch mock can write through them like the real store does.
    // `isLoading` is NOT part of ReceiptStore - it's useReceipt()'s own local
    // ref (see composable) - so it's intentionally absent here.
    const store = {
      fetch: vi.fn().mockImplementation(async () => {
        store.record.value = mockReceiptRecord;
        store.details.value = mockReceiptDetails;
        return;
      }),
      record: ref<Receipt | null>(null),
      details: ref<ReceiptDetails | null>(null),
      setApiMode: vi.fn(),
    };

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      store.record.value = null;
      store.details.value = null;
    });

    it('should handle successful receipt fetch', async () => {
      const { fetch, record, details, isLoading } = useReceipt('test-key');

      const promise = fetch();
      expect(isLoading.value).toBe(true);

      await promise;
      expect(store.fetch).toHaveBeenCalledWith('test-key');
      expect(record.value).toEqual(mockReceiptRecord);
      expect(details.value).toEqual(mockReceiptDetails);
      expect(isLoading.value).toBe(false);
    });

    it('should handle fetch errors', async () => {
      // Setup
      const networkError = new Error('Network error');
      store.fetch.mockRejectedValueOnce(networkError);
      const logs = captureAppLogs();
      const notifications: Partial<ReturnType<typeof useNotificationsStore>> = { show: vi.fn() };
      vi.mocked(useNotificationsStore).mockReturnValue(
        notifications as ReturnType<typeof useNotificationsStore>
      );

      // Execute
      const { fetch, isLoading, error } = useReceipt('test-key');
      await fetch();

      // Verify
      expect(store.fetch).toHaveBeenCalledWith('test-key');
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ message: 'Network error' })
      );
      expect(isLoading.value).toBe(false);
      expect(notifications.show).toHaveBeenCalledWith('web.COMMON.unexpected_error', 'error', 'top');
      expect(error.value).toBeDefined();
      expect(error.value?.type).toBe('technical');
      expect(error.value?.severity).toBe('error');
    });

    it('should handle 404 errors as human-facing', async () => {
      // Setup
      const notFoundError = new AxiosError(
        'Request failed with status 404',
        'ERR_NOT_FOUND',
        undefined,
        undefined,
        {
          status: 404,
          data: { error: 'Secret not found or has been burned' },
        } as any
      );

      store.fetch.mockRejectedValueOnce(notFoundError);
      const notifications: Partial<ReturnType<typeof useNotificationsStore>> = { show: vi.fn() };
      vi.mocked(useNotificationsStore).mockReturnValue(
        notifications as ReturnType<typeof useNotificationsStore>
      );

      // Execute
      const { fetch, isLoading, error } = useReceipt('test-key');
      await fetch();

      // Verify
      expect(store.fetch).toHaveBeenCalledWith('test-key');
      expect(isLoading.value).toBe(false);
      expect(error.value).toMatchObject({
        message: 'Secret not found or has been burned',
        type: 'human',
        severity: 'error',
        code: 404,
      });
      expect(notifications.show).toHaveBeenCalledWith(
        'Secret not found or has been burned',
        'error',
        'top'
      );
    });
  });

  // The settings of the site, as the page has them, say if the server
  // refuses the receipt to a guest. They do not apply to an account.
  describe('receiptRouteOff', () => {
    const store = {
      fetch: vi.fn(),
      record: ref<Receipt | null>(null),
      details: ref<ReceiptDetails | null>(null),
      setApiMode: vi.fn(),
      $reset: vi.fn(),
    };
    const asGuest = () =>
      vi
        .mocked(useAuthStore)
        .mockReturnValueOnce({ isAuthenticated: false } as ReturnType<typeof useAuthStore>);
    const guestRoutes = (settings: { enabled?: boolean; receipt?: boolean }) =>
      useBootstrapStore().$patch({ api: { guest_routes: settings } });

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
    });

    it('is false for a guest with the settings that the site has by default', () => {
      asGuest();

      expect(useReceipt('test-key').receiptRouteOff.value).toBe(false);
    });

    it('is true for a guest while the guest receipt route is off', () => {
      guestRoutes({ receipt: false });
      asGuest();

      expect(useReceipt('test-key').receiptRouteOff.value).toBe(true);
    });

    it('is false for an account while the guest receipt route is off', () => {
      guestRoutes({ receipt: false });

      expect(useReceipt('test-key').receiptRouteOff.value).toBe(false);
    });

    it('is false for a guest while all guest routes are off', () => {
      guestRoutes({ enabled: false, receipt: false });
      asGuest();

      expect(useReceipt('test-key').receiptRouteOff.value).toBe(false);
    });
  });

  // The server's own refusal of the receipt to a guest. Other refusals say
  // nothing about the receipt route.
  describe('isRefused', () => {
    const store = {
      fetch: vi.fn(),
      burn: vi.fn(),
      canBurn: ref(false),
      record: ref<Receipt | null>(null),
      details: ref<ReceiptDetails | null>(null),
      setApiMode: vi.fn(),
      $reset: vi.fn(),
    };
    const refusedWith = (code: string) =>
      new AxiosError('Request failed with status code 403', undefined, undefined, undefined, {
        status: 403,
        data: { error: 'Refused', error_type: 'GuestRoutesDisabled', code },
      } as any);

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      captureAppLogs();
    });

    it('is false before any read', () => {
      expect(useReceipt('test-key').isRefused.value).toBe(false);
    });

    it('is true after the server refuses the receipt to a guest', async () => {
      store.fetch.mockRejectedValueOnce(refusedWith('GUEST_RECEIPT_DISABLED'));
      const { fetch, isRefused } = useReceipt('test-key');

      await fetch();

      expect(isRefused.value).toBe(true);
    });

    it.each(['GUEST_ROUTES_DISABLED', 'GUEST_BURN_DISABLED'])(
      'is false after the refusal %s',
      async (code) => {
        store.fetch.mockRejectedValueOnce(refusedWith(code));
        const { fetch, isRefused } = useReceipt('test-key');

        await fetch();

        expect(isRefused.value).toBe(false);
      }
    );

    // A view can show the refusal itself: the burn page offers its form, or
    // says that the information is not available.
    describe('the notification', () => {
      const show = vi.fn();

      beforeEach(() => {
        vi.mocked(useNotificationsStore).mockReturnValue({ show } as unknown as ReturnType<
          typeof useNotificationsStore
        >);
      });

      it('shows the refusal of the receipt for a view that does not show it', async () => {
        store.fetch.mockRejectedValueOnce(refusedWith('GUEST_RECEIPT_DISABLED'));

        await useReceipt('test-key').fetch();

        expect(show).toHaveBeenCalledExactlyOnceWith('Refused', expect.any(String), 'top');
      });

      it('shows no refusal of the receipt for a view that shows it', async () => {
        store.fetch.mockRejectedValueOnce(refusedWith('GUEST_RECEIPT_DISABLED'));

        await useReceipt('test-key', { showsReceiptRefusal: true }).fetch();

        expect(show).not.toHaveBeenCalled();
      });

      it('shows a different refusal for a view that shows the refusal of the receipt', async () => {
        store.fetch.mockRejectedValueOnce(refusedWith('GUEST_ROUTES_DISABLED'));

        await useReceipt('test-key', { showsReceiptRefusal: true }).fetch();

        expect(show).toHaveBeenCalledExactlyOnceWith('Refused', expect.any(String), 'top');
      });
    });

    it('is false again after a burn with no receipt that the server permits', async () => {
      store.fetch.mockRejectedValueOnce(refusedWith('GUEST_RECEIPT_DISABLED'));
      store.burn.mockResolvedValueOnce(
        burnOutcomeResponseSchema.parse(guestBurnReceiptRouteOff.body)
      );
      const { fetch, burnUnseen, isRefused } = useReceipt('test-key');
      await fetch();

      await burnUnseen();

      expect(isRefused.value).toBe(false);
    });
  });

  // A view with no receipt has no state to check before the request. The
  // server refuses the receipt to this guest and decides about the burn.
  describe('burnUnseen', () => {
    const store = {
      fetch: vi.fn(),
      burn: vi.fn(),
      canBurn: ref(false),
      record: ref<Receipt | null>(null),
      details: ref<ReceiptDetails | null>(null),
      setApiMode: vi.fn(),
      $reset: vi.fn(),
    };
    const router = { push: vi.fn() } as unknown as Router;
    const withheld = burnOutcomeResponseSchema.parse(guestBurnReceiptRouteOff.body);

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      vi.mocked(useRouter).mockReturnValue(router);
    });

    it('asks the store for a burn with no receipt', async () => {
      store.burn.mockResolvedValueOnce(withheld);
      const { burnUnseen, passphrase } = useReceipt('test-key');
      passphrase.value = 'secret123';

      await burnUnseen();

      expect(store.burn).toHaveBeenCalledExactlyOnceWith('test-key', 'secret123', { unseen: true });
    });

    it('tells the view that the answer had no receipt, and stays on the view', async () => {
      store.burn.mockResolvedValueOnce(withheld);
      const { burnUnseen, receiptWithheld } = useReceipt('test-key');
      expect(receiptWithheld.value).toBe(false);

      await burnUnseen();

      expect(receiptWithheld.value).toBe(true);
      expect(router.push).not.toHaveBeenCalled();
    });

    it('forgets the answer on a reset', async () => {
      store.burn.mockResolvedValueOnce(withheld);
      const { burnUnseen, reset, receiptWithheld } = useReceipt('test-key');
      await burnUnseen();

      reset();

      expect(receiptWithheld.value).toBe(false);
    });

    it('goes to the receipt page after an answer with the receipt', async () => {
      store.burn.mockResolvedValueOnce({ success: true, record: mockBurnedReceiptRecord });
      const { burnUnseen, receiptWithheld } = useReceipt('test-key');

      await burnUnseen();

      expect(receiptWithheld.value).toBe(false);
      expect(router.push).toHaveBeenCalledWith(
        expect.objectContaining({ name: 'Receipt link', params: { receiptIdentifier: 'test-key' } })
      );
    });
  });

  describe('isUnavailable', () => {
    const store = {
      fetch: vi.fn(),
      record: ref<Receipt | null>(null),
      details: ref<ReceiptDetails | null>(null),
      setApiMode: vi.fn(),
      $reset: vi.fn(),
    };
    const answeredWith = (status: number) =>
      new AxiosError(`Request failed with status code ${status}`, undefined, undefined, undefined, {
        status,
        data: {},
      } as any);

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      captureAppLogs();
    });

    it('is false before any read', () => {
      expect(useReceipt('test-key').isUnavailable.value).toBe(false);
    });

    it.each([404, 410])('is true after the read is answered with %s', async (status) => {
      store.fetch.mockRejectedValueOnce(answeredWith(status));
      const { fetch, isUnavailable } = useReceipt('test-key');

      await fetch();

      expect(isUnavailable.value).toBe(true);
    });

    it.each([403, 500])('is false after the read is answered with %s', async (status) => {
      store.fetch.mockRejectedValueOnce(answeredWith(status));
      const { fetch, isUnavailable } = useReceipt('test-key');

      await fetch();

      expect(isUnavailable.value).toBe(false);
    });

    it('is false after a read with no response', async () => {
      store.fetch.mockRejectedValueOnce(new Error('Network Error'));
      const { fetch, isUnavailable } = useReceipt('test-key');

      await fetch();

      expect(isUnavailable.value).toBe(false);
    });

    it('is false again once a later read succeeds, and after a reset', async () => {
      store.fetch.mockRejectedValueOnce(answeredWith(404));
      store.fetch.mockResolvedValueOnce({ record: mockReceiptRecord });
      store.fetch.mockRejectedValueOnce(answeredWith(410));
      const { fetch, reset, isUnavailable } = useReceipt('test-key');

      await fetch();
      expect(isUnavailable.value).toBe(true);
      await fetch();
      expect(isUnavailable.value).toBe(false);
      await fetch();
      expect(isUnavailable.value).toBe(true);
      reset();
      expect(isUnavailable.value).toBe(false);
    });
  });

  describe('burning secrets', () => {
    it('should handle successful burn operation', async () => {
      const store = {
        burn: vi.fn().mockResolvedValue({ record: mockBurnedReceiptRecord }),
        fetch: vi.fn().mockResolvedValue(mockBurnedReceiptRecord),
        canBurn: ref(true),
        record: ref(mockReceiptRecord),
        details: ref(mockReceiptDetails),
        setApiMode: vi.fn(),
      };
      const notifications: Partial<ReturnType<typeof useNotificationsStore>> = { show: vi.fn() };
      const mockRouter = {
        push: vi.fn().mockResolvedValue(undefined), // Router push returns a promise
      } as unknown as Router;

      // record/details/canBurn are real `ref()`s (see 'lifecycle' above for why).
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      vi.mocked(useNotificationsStore).mockReturnValue(
        notifications as ReturnType<typeof useNotificationsStore>
      );
      vi.mocked(useRouter).mockReturnValue(mockRouter);

      const { burn, passphrase } = useReceipt('test-key');
      passphrase.value = 'secret123';

      // Wait for all async operations to complete
      await burn();

      // Verify the entire sequence completed
      expect(store.burn).toHaveBeenCalledWith('test-key', 'secret123');

      // expect(notifications.show).toHaveBeenCalledWith('Secret burned successfully', 'success');
      expect(mockRouter.push).toHaveBeenCalledWith({
        name: 'Receipt link',
        params: { receiptIdentifier: 'test-key' },
        query: expect.objectContaining({ ts: expect.any(String) }),
      });
    });

    it('should prevent plop burn attempts', async () => {
      // Setup
      const store = {
        burn: vi.fn(),
        fetch: vi.fn().mockResolvedValue(mockReceiptRecord),
        canBurn: ref(false),
        record: ref(mockReceiptRecord),
        setApiMode: vi.fn(),
      };
      const notifications: Partial<ReturnType<typeof useNotificationsStore>> = { show: vi.fn() };
      const router = { push: vi.fn() } as unknown as Router;

      // canBurn/record are real `ref()`s (see 'lifecycle' above for why).
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      vi.mocked(useNotificationsStore).mockReturnValue(
        notifications as ReturnType<typeof useNotificationsStore>
      );
      vi.mocked(useRouter).mockReturnValue(router);

      // Execute
      const { burn, error } = useReceipt('test-key');
      await burn();

      // Verify
      expect(store.burn).not.toHaveBeenCalled();
      expect(error.value).toMatchObject({
        message: 'Cannot burn this secret',
        type: 'human',
        severity: 'error',
      });
      expect(notifications.show).toHaveBeenCalledWith('Cannot burn this secret', 'error', 'top');
    });

    // The user left the page before the burn request came back with an
    // error. The secret may still be active, so the failure is shown on
    // whatever page they are on now.
    describe('a burn that fails after its view was left', () => {
      const failAfterLeaving = (cause: unknown) => {
        const store = {
          burn: vi.fn().mockRejectedValue(new SupersededBurnError(cause)),
          fetch: vi.fn(),
          canBurn: ref(true),
          record: ref(mockReceiptRecord),
          details: ref(mockReceiptDetails),
          setApiMode: vi.fn(),
        };
        const notifications = { show: vi.fn() };
        const router = { push: vi.fn() } as unknown as Router;

        vi.mocked(useReceiptStore).mockReturnValue(
          store as unknown as ReturnType<typeof useReceiptStore>
        );
        vi.mocked(useNotificationsStore).mockReturnValue(
          notifications as unknown as ReturnType<typeof useNotificationsStore>
        );
        vi.mocked(useRouter).mockReturnValue(router);
        return { notifications, router };
      };

      it('names the burn and gives the server reason', async () => {
        const wrongPassphrase = new AxiosError(
          'Request failed with status code 422',
          'ERR_BAD_REQUEST',
          undefined,
          undefined,
          { status: 422, data: { error: 'Double check that passphrase' } } as any
        );
        const { notifications, router } = failAfterLeaving(wrongPassphrase);

        const { burn, error, isLoading } = useReceipt('test-key');
        await burn();

        expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
          'web.secrets.burn_request_failed {"reason":"Double check that passphrase"}',
          'error',
          'top'
        );
        // The view that submitted the burn is gone; its own state is left alone.
        expect(error.value).toBeNull();
        expect(isLoading.value).toBe(false);
        expect(router.push).not.toHaveBeenCalled();
      });

      it('logs a technical failure and shows the generic reason', async () => {
        const logs = captureAppLogs();
        const { notifications, router } = failAfterLeaving(new Error('Network Error'));

        await useReceipt('test-key').burn();

        expect(notifications.show).toHaveBeenCalledExactlyOnceWith(
          'web.secrets.burn_request_failed {"reason":"web.COMMON.unexpected_error"}',
          'error',
          'top'
        );
        expect(logs.error).toHaveBeenCalledExactlyOnceWith(
          expect.objectContaining({ message: 'Network Error', type: 'technical' })
        );
        expect(router.push).not.toHaveBeenCalled();
      });
    });
  });

  describe('API mode selection', () => {
    // record/details/canBurn are real `ref()`s (see 'lifecycle' above for why).
    const store = {
      fetch: vi.fn().mockResolvedValue(mockReceiptRecord),
      burn: vi.fn(),
      record: ref(null),
      details: ref(null),
      canBurn: ref(false),
      setApiMode: vi.fn(),
      $reset: vi.fn(),
    };

    beforeEach(() => {
      vi.mocked(useReceiptStore).mockReturnValue(
        store as unknown as ReturnType<typeof useReceiptStore>
      );
      store.setApiMode.mockClear();
    });

    it('uses authenticated mode when user is authenticated', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);

      useReceipt('test-key');

      expect(store.setApiMode).toHaveBeenCalledWith('authenticated');
    });

    it('uses public mode when user is not authenticated', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isAuthenticated: false,
      } as ReturnType<typeof useAuthStore>);

      useReceipt('test-key');

      expect(store.setApiMode).toHaveBeenCalledWith('public');
    });

    it('uses public mode when isAuthenticated is null/undefined', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isAuthenticated: null,
      } as unknown as ReturnType<typeof useAuthStore>);

      useReceipt('test-key');

      expect(store.setApiMode).toHaveBeenCalledWith('public');
    });

    it('usePublicApi: true forces public mode regardless of auth state', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);

      useReceipt('test-key', { usePublicApi: true });

      expect(store.setApiMode).toHaveBeenCalledWith('public');
    });

    it('usePublicApi: false forces authenticated mode regardless of auth state', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isAuthenticated: false,
      } as ReturnType<typeof useAuthStore>);

      useReceipt('test-key', { usePublicApi: false });

      expect(store.setApiMode).toHaveBeenCalledWith('authenticated');
    });
  });
});

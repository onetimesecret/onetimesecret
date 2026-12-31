// src/tests/apps/workspace/dashboard/passiveRefresh.spec.ts
//
// Dashboard receipt requests on navigation and in the background (RISK-2026-09-19-04).
//
// DashboardRecent and RecentSecretsTable both load the receipt list when the
// person arrives (navigation: an ordinary request) and then keep it fresh on a
// 5-minute timer and on tab-visibility changes (nobody asked: passive). The
// real components, composables, store and request interceptor run here, and
// the assertion is the header on the outgoing request.

import RecentSecretsTable from '@/apps/secret/components/RecentSecretsTable.vue';
import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
import SecretReceiptTable from '@/apps/secret/components/SecretReceiptTable.vue';
import DashboardMain from '@/apps/workspace/dashboard/DashboardMain.vue';
import DashboardRecent from '@/apps/workspace/dashboard/DashboardRecent.vue';
import WorkspaceLayout from '@/apps/workspace/layouts/WorkspaceLayout.vue';
import { requestInterceptor, SESSION_ACTIVITY_HEADER } from '@/plugins/axios/interceptors';
import { _resetForTesting } from '@/services/bootstrap.service';
import EmptyState from '@/shared/components/ui/EmptyState.vue';
import ErrorDisplay from '@/shared/components/ui/ErrorDisplay.vue';
import {
  BACKGROUND_REFRESH_INTERVAL_MS,
  BACKGROUND_REFRESH_THROTTLE_MS,
} from '@/shared/composables/useBackgroundRefresh';
import { useReceiptList } from '@/shared/composables/useReceiptList';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { toWire } from '@/tests/fixtures/bootstrap-wire';
import { authenticatedBootstrap } from '@/tests/fixtures/bootstrap.fixture';
import { mockReceiptRecent } from '@/tests/fixtures/receipt.fixture';
import { captureAppLogs, captureConsole } from '@/tests/utils/appLogs';
import { dropRouterMockProvides } from '@/tests/utils/routerSetup';
import { mount, type VueWrapper } from '@vue/test-utils';
import { AxiosError, type AxiosInstance, type InternalAxiosRequestConfig } from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { h, type Component } from 'vue';
import { createMemoryHistory, createRouter, RouterView, type Router } from 'vue-router';

import { createTestI18n, setupTestPinia } from '../../../setup';

const RECENT = '/api/v3/receipt/recent';
const BOOTSTRAP_KEY = '__BOOTSTRAP_ME__';
const emptyList = {
  records: [],
  count: 0,
  details: {
    ...mockReceiptRecent.details,
    has_items: false,
    pending_receipts: [],
    revealed_receipts: [],
  },
};

describe('dashboard receipt refreshes', () => {
  let api: AxiosInstance;
  let axiosMock: AxiosMockAdapter;
  let pinia: Awaited<ReturnType<typeof setupTestPinia>>['pinia'];
  let interceptorId: number;
  let wrapper: VueWrapper | null = null;

  /** `X-Session-Activity` of each receipt-list GET so far, in order. */
  const declarations = () =>
    axiosMock.history.get
      .filter((request) => request.url === RECENT)
      .map(
        (request) =>
          (request.headers as Record<string, unknown> | undefined)?.[SESSION_ACTIVITY_HEADER]
      );

  const setVisibility = (state: 'visible' | 'hidden') => {
    Object.defineProperty(document, 'visibilityState', { value: state, configurable: true });
    document.dispatchEvent(new Event('visibilitychange'));
  };

  const layoutError = vi.fn();

  async function mountAuthenticated(component: Component, router?: Router) {
    wrapper = mount(component, {
      global: {
        plugins: [pinia, createTestI18n(), ...(router ? [router] : [])],
        provide: { api },
        config: router ? { errorHandler: layoutError } : undefined,
        stubs: {
          ...(router ? { RouterView: false } : {}),
          BaseLayout: { template: '<div><slot name="main" /></div>' },
          PrivacyOptionsBar: true,
          UpgradeBanner: true,
          WorkspaceSecretForm: true,
          SecretReceiptTable: true,
          SecretLinksTable: true,
          TableSkeleton: true,
          EmptyState: true,
          ErrorDisplay: true,
          InlineToast: true,
          OIcon: true,
        },
      },
    });
    await vi.advanceTimersByTimeAsync(0);
  }

  async function mountWorkspace(path: string) {
    dropRouterMockProvides();
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path: '/account', component: { render: () => null } },
        { path: '/dashboard', component: DashboardMain },
        { path: '/recent', component: DashboardRecent },
      ],
    });
    await router.push(path);
    await mountAuthenticated({ render: () => h(WorkspaceLayout, () => h(RouterView)) }, router);
    return router;
  }

  beforeEach(async () => {
    layoutError.mockClear();
    _resetForTesting();
    (window as unknown as Record<string, unknown>)[BOOTSTRAP_KEY] = toWire(authenticatedBootstrap);

    const setup = await setupTestPinia();
    api = setup.api;
    axiosMock = setup.axiosMock as AxiosMockAdapter;
    pinia = setup.pinia;
    // The harness instance is bare; the app's client carries this interceptor
    // (src/api/index.ts), and it is what writes the header.
    interceptorId = api.interceptors.request.use(requestInterceptor);

    axiosMock.onGet(RECENT).reply(200, emptyList);
    Object.defineProperty(document, 'visibilityState', { value: 'visible', configurable: true });

    vi.useFakeTimers(); // before the stores: authStore.init() schedules its interval
    // ADR-046#auth-completion-caller-contract: after #4451 landed authStatus,
    // `isFullyAuthenticated` is a computed over `bootstrapStore.authStatus === 'authenticated'`.
    // That status only exists once the bootstrap store hydrates from
    // window.__BOOTSTRAP_ME__ — a bare `useBootstrapStore()` never triggers
    // it, so init() has to be called explicitly here.
    useBootstrapStore().init();
    useAuthStore().init();
    expect(useAuthStore().isFullyAuthenticated).toBe(true);
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
    useAuthStore().$dispose();
    api.interceptors.request.eject(interceptorId);
    vi.useRealTimers();
    _resetForTesting();
    delete (window as unknown as Record<string, unknown>)[BOOTSTRAP_KEY];
  });

  const delayNextList = (status = 200) => {
    let finish!: () => void;
    const pending = new Promise<[number, object]>((resolve) => {
      finish = () => resolve([status, status === 200 ? emptyList : {}]);
    });
    axiosMock.resetHandlers();
    axiosMock.onGet(RECENT).replyOnce(() => pending);
    axiosMock.onGet(RECENT).reply(200, {
      records: mockReceiptRecent.details.pending_receipts,
      details: { ...mockReceiptRecent.details, revealed_receipts: [] },
      count: 1,
    });
    return finish;
  };

  it.each(['/dashboard', '/recent'])(
    'refreshes %s once after returning while the first list is still loading',
    async (path) => {
      const finish = delayNextList();
      await mountWorkspace(path);

      // Another tab added a receipt after the first snapshot.
      setVisibility('hidden');
      setVisibility('visible');
      setVisibility('hidden');
      setVisibility('visible');
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined]);

      finish();
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, 'passive']);
      if (path === '/dashboard') {
        expect(wrapper!.getComponent(SecretLinksTable).props('records')).toHaveLength(1);
      } else {
        expect(wrapper!.getComponent(SecretReceiptTable).props('pendingReceipts')).toHaveLength(1);
      }
    }
  );

  it.each([
    ['/dashboard', 200],
    ['/dashboard', 503],
    ['/recent', 200],
    ['/recent', 503],
  ] as const)(
    'catches up on %s after a tab return during a background read that returns %i',
    async (path, status) => {
      if (status === 503) captureAppLogs();
      await mountWorkspace(path);
      const finish = delayNextList(status);
      setVisibility('hidden');
      setVisibility('visible');
      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_THROTTLE_MS);

      // A receipt was created elsewhere after the background request began.
      setVisibility('hidden');
      setVisibility('visible');
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, 'passive']);

      finish();
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, 'passive', 'passive']);
      if (path === '/dashboard') {
        expect(wrapper!.getComponent(SecretLinksTable).props('records')).toHaveLength(1);
      } else {
        expect(wrapper!.getComponent(SecretReceiptTable).props('pendingReceipts')).toHaveLength(1);
      }
    }
  );

  it('waits for the next return if the tab is hidden again when the first read finishes', async () => {
    const finish = delayNextList();
    await mountWorkspace('/recent');
    setVisibility('hidden');
    setVisibility('visible');
    setVisibility('hidden');
    finish();
    await vi.advanceTimersByTimeAsync(0);
    expect(declarations()).toEqual([undefined]);

    setVisibility('visible');
    await vi.advanceTimersByTimeAsync(0);
    expect(declarations()).toEqual([undefined, 'passive']);
  });

  it('discards an early return if the view unmounts before the first read finishes', async () => {
    const finish = delayNextList();
    const router = await mountWorkspace('/dashboard');
    setVisibility('hidden');
    setVisibility('visible');
    await router.push('/account');
    finish();
    await vi.advanceTimersByTimeAsync(0);
    expect(declarations()).toEqual([undefined]);
  });

  it('shares one active request between the layout and dashboard on direct entry', async () => {
    axiosMock.onGet(RECENT).reply(200, { ...mockReceiptRecent, count: 1 });
    await mountWorkspace('/dashboard');

    expect(declarations()).toEqual([undefined]);
    expect(wrapper!.getComponent(SecretLinksTable).props('records')).toMatchObject([
      { shortid: 'sec-short1' },
    ]);
    expect(layoutError).not.toHaveBeenCalled();
  });

  it.each([500, 200])(
    'loads the dashboard while the account receipt request is pending and later returns %s',
    async (status) => {
      const logs = captureAppLogs();
      let replyToAccount!: (response: [number, object]) => void;
      const accountResponse = new Promise<[number, object]>((resolve) => {
        replyToAccount = resolve;
      });
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(() => accountResponse);
      axiosMock.onGet(RECENT).reply(200, { ...mockReceiptRecent, count: 1 });
      const router = await mountWorkspace('/account');
      const layout = wrapper!.getComponent(WorkspaceLayout).element;
      expect(declarations()).toEqual([undefined]);

      await router.push('/dashboard');
      await vi.advanceTimersByTimeAsync(0);
      expect(wrapper!.getComponent(WorkspaceLayout).element).toBe(layout);
      expect(declarations()).toEqual([undefined, undefined]);
      const table = wrapper!.getComponent(SecretLinksTable);
      expect(table.props('records')).toMatchObject([{ shortid: 'sec-short1' }]);

      replyToAccount([status, { records: [], details: {}, count: 0 }]);
      await vi.advanceTimersByTimeAsync(0);
      expect(table.props('records')).toMatchObject([{ shortid: 'sec-short1' }]);
      // The layout handles the failure of its own read: it is classified and
      // logged once, and nothing reaches the app-level error handler.
      expect(layoutError).not.toHaveBeenCalled();
      expect(logs.error.mock.calls).toEqual(
        status === 500 ? [[expect.objectContaining({ type: 'technical' })]] : []
      );
    }
  );

  // The layout and the list view share one request. Its failure belongs to the
  // view, which has a place to show it; the layout reports it when it is alone.
  it.each([
    ['/dashboard', 1],
    ['/recent', 1],
    ['/account', 0],
  ])('reports one failed read once on %s, with %i message(s)', async (path, messages) => {
    const logs = captureAppLogs();
    axiosMock.resetHandlers();
    axiosMock.onGet(RECENT).reply(500, {});
    const show = vi.spyOn(useNotificationsStore(), 'show');

    await mountWorkspace(path);

    expect(declarations()).toEqual([undefined]);
    expect(logs.error.mock.calls).toEqual([[expect.objectContaining({ type: 'technical' })]]);
    expect(show).toHaveBeenCalledTimes(messages);
    expect(layoutError).not.toHaveBeenCalled();
  });

  it('handles a refused layout read on a page without the list, with no message', async () => {
    const logs = captureAppLogs();
    axiosMock.resetHandlers();
    // A real AxiosError: the classifier recognises the class, and an error
    // the mock adapter builds itself is not an instance of it here.
    axiosMock.onGet(RECENT).reply((request) => {
      const config = request as InternalAxiosRequestConfig;
      return Promise.reject(
        new AxiosError('Request failed with status code 403', 'ERR_BAD_REQUEST', config, null, {
          status: 403,
          statusText: 'Forbidden',
          headers: {},
          config,
          data: { error: 'Not available on this plan' },
        })
      );
    });

    await mountWorkspace('/account');

    expect(declarations()).toEqual([undefined]);
    expect(layoutError).not.toHaveBeenCalled();
    expect(logs.error).not.toHaveBeenCalled();
    expect(useNotificationsStore().message).toBe('');
  });

  describe.each([
    ['DashboardRecent (/recent)', DashboardRecent],
    ['RecentSecretsTable (dashboard)', RecentSecretsTable],
  ])('%s', (_name, component) => {
    it('loads on arrival with an ordinary, active request', async () => {
      await mountAuthenticated(component);

      expect(declarations()).toEqual([undefined]);
    });

    it('declares the 5-minute timer refresh passive', async () => {
      await mountAuthenticated(component);

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);

      expect(declarations()).toEqual([undefined, 'passive', 'passive']);
    });

    it('declares the tab-visibility refresh passive', async () => {
      await mountAuthenticated(component);

      setVisibility('hidden');
      setVisibility('visible');
      await vi.advanceTimersByTimeAsync(0);

      expect(declarations()).toEqual([undefined, 'passive']);
    });

    it('sends nothing from a hidden tab', async () => {
      await mountAuthenticated(component);
      setVisibility('hidden');

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS * 3);

      expect(declarations()).toEqual([undefined]);
    });

    it('stops when the component unmounts', async () => {
      await mountAuthenticated(component);
      wrapper?.unmount();
      wrapper = null;

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS * 2);

      expect(declarations()).toEqual([undefined]);
    });
  });

  describe('dashboard receipt list recovery', () => {
    const retry = () => wrapper!.find('[data-testid="receipt-list-retry"]');
    const table = () => wrapper!.findComponent(SecretLinksTable);

    it('waits for confirmation before showing an empty list', async () => {
      let finish!: () => void;
      const pending = new Promise<[number, object]>((resolve) => {
        finish = () => resolve([200, emptyList]);
      });
      axiosMock.onGet(RECENT).reply(() => pending);
      await mountWorkspace('/dashboard');
      expect(table().exists()).toBe(false);

      finish();
      await vi.advanceTimersByTimeAsync(0);
      expect(table().props('records')).toEqual([]);
      expect(declarations()).toEqual([undefined]);
    });

    it('offers one active retry after an unreadable response and accepts a valid empty list', async () => {
      captureConsole('error');
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(200, { records: [{ invalid: true }] });
      axiosMock.onGet(RECENT).reply(200, emptyList);
      await mountWorkspace('/dashboard');
      expect(table().exists()).toBe(false);

      const button = retry();
      await Promise.all([button.trigger('click'), button.trigger('click')]);
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, undefined]);
      expect(table().props('records')).toEqual([]);
    });

    it('keeps the retry through a failed passive refresh and clears it on recovery', async () => {
      captureAppLogs();
      captureConsole('error');
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(503, {});
      axiosMock.onGet(RECENT).replyOnce(200, { records: [{ invalid: true }] });
      axiosMock.onGet(RECENT).reply(200, { ...mockReceiptRecent, count: 1 });
      await mountWorkspace('/dashboard');
      expect(retry().exists()).toBe(true);

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      expect(retry().exists()).toBe(true);
      expect(table().exists()).toBe(false);

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      expect(table().props('records')).toHaveLength(1);
      expect(retry().exists()).toBe(false);
      expect(declarations()).toEqual([undefined, 'passive', 'passive']);
    });

    it('keeps retry when an older empty read arrives after a failed post-creation read', async () => {
      captureAppLogs();
      let release!: () => void;
      const pending = new Promise<[number, object]>((resolve) => {
        release = () => resolve([200, emptyList]);
      });
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(200, emptyList);
      axiosMock.onGet(RECENT).replyOnce(() => pending);
      axiosMock.onGet(RECENT).replyOnce(503, {});
      axiosMock.onGet(RECENT).reply(200, { ...mockReceiptRecent, count: 1 });
      await mountWorkspace('/dashboard');

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      await wrapper!.getComponent(RecentSecretsTable).vm.fetch();
      expect(retry().exists()).toBe(true);

      release();
      await vi.advanceTimersByTimeAsync(0);
      expect(retry().exists()).toBe(true);
      await retry().trigger('click');
      await vi.advanceTimersByTimeAsync(0);
      expect(table().props('records')).toHaveLength(1);
      expect(declarations()).toEqual([undefined, 'passive', undefined, undefined]);
    });

    it('does not report a late retry failure after the list has recovered', async () => {
      captureAppLogs();
      captureConsole('error');
      let rejectRetry!: () => void;
      const pending = new Promise<[number, object]>((resolve) => {
        rejectRetry = () => resolve([500, {}]);
      });
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(200, { records: [{ invalid: true }] });
      axiosMock.onGet(RECENT).replyOnce(() => pending);
      axiosMock.onGet(RECENT).reply(200, { ...mockReceiptRecent, count: 1 });
      await mountWorkspace('/dashboard');
      const show = vi.spyOn(useNotificationsStore(), 'show');

      await retry().trigger('click');
      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      expect(table().props('records')).toHaveLength(1);
      rejectRetry();
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, undefined, 'passive']);
      expect(table().props('records')).toHaveLength(1);
      expect(show).not.toHaveBeenCalled();
    });

    it.each([emptyList, { ...mockReceiptRecent, count: 1 }])(
      'keeps a confirmed list of $count after a background failure',
      async (list) => {
        captureAppLogs();
        axiosMock.resetHandlers();
        axiosMock.onGet(RECENT).replyOnce(200, list);
        axiosMock.onGet(RECENT).reply(500, {});
        await mountWorkspace('/dashboard');

        await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
        expect(declarations()).toEqual([undefined, 'passive']);
        expect(table().props('records')).toHaveLength(list.count);
        expect(retry().exists()).toBe(false);
      }
    );
  });

  describe('opening Recent Secrets from the dashboard', () => {
    const list = {
      records: mockReceiptRecent.details.pending_receipts,
      details: { ...mockReceiptRecent.details, revealed_receipts: [] },
      count: 1,
    };
    const table = () => wrapper!.findComponent(SecretReceiptTable);
    const retry = () => wrapper!.find('[data-testid="receipt-list-retry"]');

    it('requests the current rows on each visit, even with cached results', async () => {
      const router = await mountWorkspace('/dashboard');
      const layout = wrapper!.getComponent(WorkspaceLayout).element;
      axiosMock.onGet(RECENT).reply(200, list);

      await router.push('/recent');
      await vi.advanceTimersByTimeAsync(0);
      expect(wrapper!.getComponent(WorkspaceLayout).element).toBe(layout);
      expect(declarations()).toEqual([undefined, undefined]);
      expect(table().props('pendingReceipts')).toMatchObject([{ shortid: 'nrcv-short-1' }]);

      await router.push('/account');
      axiosMock.onGet(RECENT).reply(200, emptyList);
      await router.push('/recent');
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, undefined, undefined]);
      expect(table().exists()).toBe(false);
      expect(retry().exists()).toBe(false);
    });

    it.each([
      [503, {}],
      [200, { records: [{ invalid: true }] }],
    ] as const)(
      'offers one active retry instead of stale rows after a %i failure',
      async (status, body) => {
        captureAppLogs();
        captureConsole('error');
        axiosMock.onGet(RECENT).reply(200, list);
        const router = await mountWorkspace('/dashboard');
        axiosMock.resetHandlers();
        axiosMock.onGet(RECENT).replyOnce(status, body);
        axiosMock.onGet(RECENT).reply(200, emptyList);

        await router.push('/recent');
        await vi.advanceTimersByTimeAsync(0);
        expect(table().exists()).toBe(false);
        expect(retry().exists()).toBe(true);
        const button = retry();
        await Promise.all([button.trigger('click'), button.trigger('click')]);
        await vi.advanceTimersByTimeAsync(0);
        expect(declarations()).toEqual([undefined, undefined, undefined]);
        expect(retry().exists()).toBe(false);
        expect(wrapper!.findComponent(ErrorDisplay).exists()).toBe(false);
        expect(wrapper!.findComponent(EmptyState).exists()).toBe(true);
      }
    );

    it('does not notify the dashboard about a late failure after leaving Recent Secrets', async () => {
      const logs = captureAppLogs();
      const show = vi.spyOn(useNotificationsStore(), 'show');
      const router = await mountWorkspace('/dashboard');
      let failEntry!: () => void;
      const pending = new Promise<[number, object]>((resolve) => {
        failEntry = () => resolve([500, {}]);
      });
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(() => pending);
      axiosMock.onGet(RECENT).reply(200, list);

      await router.push('/recent');
      await vi.advanceTimersByTimeAsync(0);
      await router.push('/dashboard');
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, undefined, undefined]);
      expect(wrapper!.getComponent(SecretLinksTable).props('records')).toHaveLength(1);

      failEntry();
      await vi.advanceTimersByTimeAsync(0);
      expect(logs.error).toHaveBeenCalledTimes(1);
      expect(show).not.toHaveBeenCalled();
    });

    it('keeps the retry button when an older background read succeeds mid-retry', async () => {
      captureAppLogs();
      let finishRefresh!: () => void;
      const refresh = new Promise<[number, object]>((resolve) => {
        finishRefresh = () => resolve([200, list]);
      });
      let failRetry!: () => void;
      const pending = new Promise<[number, object]>((resolve) => {
        failRetry = () => resolve([503, {}]);
      });
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(503, {});
      axiosMock.onGet(RECENT).replyOnce(() => refresh);
      axiosMock.onGet(RECENT).replyOnce(() => pending);
      await mountWorkspace('/recent');
      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      const button = retry();
      await button.trigger('click');
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, 'passive', undefined]);

      finishRefresh();
      await vi.advanceTimersByTimeAsync(0);
      expect(retry().exists()).toBe(true);
      expect(retry().element).toBe(button.element);
      expect(retry().attributes('aria-disabled')).toBe('true');
      expect(table().exists()).toBe(false);

      failRetry();
      await vi.advanceTimersByTimeAsync(0);
      expect(retry().element).toBe(button.element);
      expect(retry().attributes('aria-disabled')).toBe('false');
    });

    it('keeps the newer list when a pending retry fails after background recovery', async () => {
      captureAppLogs();
      let failRetry!: () => void;
      const pending = new Promise<[number, object]>((resolve) => {
        failRetry = () => resolve([503, {}]);
      });
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(503, {});
      axiosMock.onGet(RECENT).replyOnce(() => pending);
      axiosMock.onGet(RECENT).reply(200, list);
      const show = vi.spyOn(useNotificationsStore(), 'show');
      await mountWorkspace('/recent');
      expect(show).toHaveBeenCalledTimes(1);
      await retry().trigger('click');
      expect(retry().attributes('aria-disabled')).toBe('true');

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      expect(table().exists()).toBe(true);
      failRetry();
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, undefined, 'passive']);
      expect(table().exists()).toBe(true);
      expect(retry().exists()).toBe(false);
      expect(show).toHaveBeenCalledTimes(1);
    });

    it('recovers on entry after an unreadable dashboard list', async () => {
      captureConsole('error');
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(200, { records: [{ invalid: true }] });
      axiosMock.onGet(RECENT).reply(200, list);
      const router = await mountWorkspace('/dashboard');
      expect(retry().exists()).toBe(true);

      await router.push('/recent');
      await vi.advanceTimersByTimeAsync(0);
      expect(declarations()).toEqual([undefined, undefined]);
      expect(table().exists()).toBe(true);
      expect(retry().exists()).toBe(false);
    });
  });

  // DashboardRecent shows its error panel in place of the list for as long as
  // the composable's error is set.
  describe('/recent after a failed first load', () => {
    const failFirstLoad = (laterStatus: number) => {
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(500, {});
      axiosMock.onGet(RECENT).reply(laterStatus, { ...mockReceiptRecent, count: 1 });
    };

    it('shows the list once a background refresh succeeds', async () => {
      captureAppLogs();
      failFirstLoad(200);
      await mountAuthenticated(DashboardRecent);
      expect(wrapper!.findComponent(ErrorDisplay).exists()).toBe(true);
      expect(wrapper!.findComponent(SecretReceiptTable).exists()).toBe(false);

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);

      expect(declarations()).toEqual([undefined, 'passive']);
      expect(wrapper!.findComponent(ErrorDisplay).exists()).toBe(false);
      expect(wrapper!.findComponent(SecretReceiptTable).exists()).toBe(true);
    });

    it('keeps the error panel while background refreshes fail too', async () => {
      captureAppLogs();
      failFirstLoad(500);
      await mountAuthenticated(DashboardRecent);

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);

      expect(declarations()).toEqual([undefined, 'passive']);
      expect(wrapper!.findComponent(ErrorDisplay).exists()).toBe(true);
    });

    it('keeps the error panel when the background response fails validation', async () => {
      captureAppLogs();
      const validation = captureConsole('error');
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(500, {});
      axiosMock.onGet(RECENT).reply(200, { records: [{ invalid: 'data' }] });
      await mountAuthenticated(DashboardRecent);

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);

      expect(declarations()).toEqual([undefined, 'passive']);
      expect(validation).toHaveBeenCalledWith(
        expect.stringContaining('Schema validation failed'),
        expect.any(Array)
      );
      expect(wrapper!.findComponent(ErrorDisplay).exists()).toBe(true);
    });

    it('clears the error when a refresh the user asked for succeeds', async () => {
      captureAppLogs();
      failFirstLoad(200);
      let list!: ReturnType<typeof useReceiptList>;
      await mountAuthenticated({
        setup() {
          list = useReceiptList();
          return () => null;
        },
      });

      await list.fetch();
      expect(list.error.value).toMatchObject({ type: 'technical' });

      await list.refreshRecords(true);
      expect(list.error.value).toBeNull();
      expect(list.recordCount.value).toBe(1);
    });
  });

  // The list is not a live region: a screen reader would read out every
  // change inside a row. A status element announces a changed count instead.
  describe('/recent count announcement', () => {
    const countStatus = () => wrapper!.get('[data-testid="recent-count-status"]');
    const listOf = (count: number) => ({ ...mockReceiptRecent, count });

    it('keeps the list out of any live region', async () => {
      axiosMock.onGet(RECENT).reply(200, listOf(1));
      await mountAuthenticated(DashboardRecent);

      const table = wrapper!.getComponent(SecretReceiptTable);
      expect(table.element.closest('[aria-live], [role="status"]')).toBeNull();
      expect(wrapper!.find('[aria-live]').exists()).toBe(false);
    });

    it('announces nothing for the first load and the new count after a refresh', async () => {
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(200, listOf(1));
      axiosMock.onGet(RECENT).replyOnce(200, listOf(1));
      axiosMock.onGet(RECENT).reply(200, listOf(2));
      await mountAuthenticated(DashboardRecent);

      const status = countStatus();
      expect(status.attributes('role')).toBe('status');
      expect(status.classes()).toContain('sr-only');
      expect(status.text()).toBe('');

      // Same count: nothing to say.
      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      expect(status.text()).toBe('');

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
      expect(declarations()).toEqual([undefined, 'passive', 'passive']);
      // The same element as before the change, now with the count message.
      expect(countStatus().element).toBe(status.element);
      expect(status.text()).toBe('web.LABELS.items_count');
    });

    it('announces the count when the list empties', async () => {
      axiosMock.resetHandlers();
      axiosMock.onGet(RECENT).replyOnce(200, listOf(1));
      axiosMock.onGet(RECENT).reply(200, { ...mockReceiptRecent, records: [], count: 0 });
      await mountAuthenticated(DashboardRecent);
      const status = countStatus();
      expect(status.text()).toBe('');

      await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);

      expect(countStatus().element).toBe(status.element);
      expect(status.text()).toBe('web.LABELS.items_count');
    });
  });

  it('a later arrival is active again: the declaration does not stick', async () => {
    await mountAuthenticated(DashboardRecent);
    await vi.advanceTimersByTimeAsync(BACKGROUND_REFRESH_INTERVAL_MS);
    wrapper?.unmount();

    await mountAuthenticated(RecentSecretsTable);

    expect(declarations()).toEqual([undefined, 'passive', undefined]);
  });
});

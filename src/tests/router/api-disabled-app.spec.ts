// src/tests/router/api-disabled-app.spec.ts
//
// API_ENABLED=false in the whole customer app: the real root component, route
// table and guards, with every HTTP request recorded. A page that needs the
// API shows the notice and makes no request to /api, its own guards included.

import App from '@/App.vue';
import { createAppRouter } from '@/router';
import { setupRouterGuards } from '@/router/guards.routes';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { flushPromises, mount } from '@vue/test-utils';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { baseBootstrap, mockCustomer, snapshotOrdering } from '../fixtures/bootstrap.fixture';
import { createTestI18n, setupTestPinia } from '../setup';
import { useRealRouter } from '../utils/routerSetup';

vi.mock('@/shared/composables/useBrandTheme', () => ({ useBrandTheme: vi.fn() }));
vi.mock('@/shared/components/icons/sprites', () => ({ iconLibraryComponents: {} }));

const NOTICE = '[data-testid="api-unavailable"]';
const LOGOUT = '[data-testid="api-unavailable-logout"]';

useRealRouter();

describe('the customer app while the API is disabled', () => {
  let axiosMock: AxiosMockAdapter;
  let pinia: Awaited<ReturnType<typeof setupTestPinia>>['pinia'];
  let wrapper: ReturnType<typeof mount>;

  beforeEach(async () => {
    const setup = await setupTestPinia();
    pinia = setup.pinia;
    axiosMock = setup.axiosMock!;
    axiosMock.onAny().reply(404, { error_type: 'ApiDisabled', code: 'API_DISABLED' });
  });

  afterEach(() => wrapper?.unmount());

  async function open(url: string, signedIn: boolean) {
    const bootstrap = useBootstrapStore();
    bootstrap.$patch({
      ...(signedIn && snapshotOrdering),
      authenticated: signedIn,
      authStatus: signedIn ? 'authenticated' : 'anonymous',
    });
    bootstrap.update({
      billing_enabled: true,
      api: { ...baseBootstrap.api, enabled: false },
      cust: signedIn ? mockCustomer : null,
    });
    const router = createAppRouter();
    await setupRouterGuards(router);
    await router.push(url);
    wrapper = mount(App, {
      global: {
        plugins: [pinia, router, createTestI18n()],
        stubs: { CriticalSprites: true, NotificationHost: true, RouterView: false, RouterLink: false },
      },
    });
    await flushPromises();
    return router;
  }

  function apiRequests() {
    return Object.values(axiosMock.history)
      .flat()
      .map((request) => request.url)
      .filter((url) => url?.startsWith('/api'));
  }

  it.each(['/', '/secret/abc123', '/receipt/abc123', '/incoming', '/invite/token1', '/signup'])(
    'shows a visitor the notice at %s',
    async (url) => {
      const router = await open(url, false);
      expect(wrapper.find(NOTICE).exists()).toBe(true);
      expect(wrapper.find(LOGOUT).exists()).toBe(false);
      expect(wrapper.find('form, textarea').exists()).toBe(false);
      expect(router.currentRoute.value.path).toBe(url);
      expect(apiRequests()).toEqual([]);
    }
  );

  it.each([
    '/dashboard',
    '/recent',
    '/account/settings/api',
    '/account/settings/close',
    '/orgs',
    '/org/on123/members',
    '/billing/plans',
    '/secret/abc123',
  ])('shows a signed-in user the notice and a sign-out link at %s', async (url) => {
    await open(url, true);
    expect(wrapper.find(NOTICE).exists()).toBe(true);
    expect(wrapper.find(LOGOUT).attributes('href')).toBe('/logout');
    expect(apiRequests()).toEqual([]);
  });

  it.each(['/help', '/signin', '/forgot'])('keeps %s', async (url) => {
    await open(url, false);
    expect(wrapper.find(NOTICE).exists()).toBe(false);
    expect(apiRequests()).toEqual([]);
  });
});

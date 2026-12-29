// src/tests/router/api-disabled-app.spec.ts
//
// API_ENABLED=false turns off API access for scripts, not the web UI. In
// 0.27.1 it replaced most pages with a notice. This mounts the whole customer
// app (root component, route table, guards) and compares each page with the
// API on and off.

import App from '@/App.vue';
import { createAppRouter } from '@/router';
import { setupRouterGuards } from '@/router/guards.routes';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { baseBootstrap, mockCustomer, snapshotOrdering } from '../fixtures/bootstrap.fixture';
import { createTestI18n, setupTestPinia } from '../setup';
import { captureConsole } from '../utils/appLogs';
import { useRealRouter } from '../utils/routerSetup';

vi.mock('@/shared/composables/useBrandTheme', () => ({ useBrandTheme: vi.fn() }));
vi.mock('@/shared/components/icons/sprites', () => ({ iconLibraryComponents: {} }));

useRealRouter();

describe('the customer app with API_ENABLED=false', () => {
  let wrapper: ReturnType<typeof mount> | undefined;

  // There is no server here: each request fails, and the pages report it.
  beforeEach(() => {
    captureConsole('error');
    captureConsole('warn');
  });
  afterEach(() => wrapper?.unmount());

  async function open(url: string, { signedIn, api }: { signedIn: boolean; api: boolean }) {
    const { pinia, axiosMock } = await setupTestPinia();
    axiosMock!.onAny().reply(500);
    const bootstrap = useBootstrapStore();
    bootstrap.$patch({
      ...(signedIn && snapshotOrdering),
      authenticated: signedIn,
      authStatus: signedIn ? 'authenticated' : 'anonymous',
    });
    bootstrap.update({
      api: { ...baseBootstrap.api, enabled: api },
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
    const requests = Object.values(axiosMock!.history)
      .flat()
      .map((request) => `${request.method} ${request.url}`);
    const page = {
      name: router.currentRoute.value.name,
      path: router.currentRoute.value.path,
      requests,
      forms: wrapper.findAll('form').length,
    };
    wrapper.unmount();
    wrapper = undefined;
    return page;
  }

  it.each([
    ['/', false],
    ['/secret/abc123', false],
    ['/receipt/abc123', false],
    ['/signup', false],
    ['/dashboard', true],
    ['/recent', true],
    ['/account/settings/profile', true],
    ['/account/settings/api', true],
  ])('opens %s as it does with the API on (signed in: %s)', async (url, signedIn) => {
    const on = await open(url, { signedIn, api: true });
    const off = await open(url, { signedIn, api: false });
    expect(off).toMatchObject({ name: on.name, path: on.path, requests: on.requests });
    expect(off.name).not.toBe('NotFound');
  });

  it('gives a visitor the form that creates a secret', async () => {
    const page = await open('/', { signedIn: false, api: false });
    expect(page.forms).toBeGreaterThan(0);
  });
});

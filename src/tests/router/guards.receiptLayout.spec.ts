import secretRoutes from '@/apps/secret/routes';
import { setupRouterGuards } from '@/router/guards.routes';
import { createTestingPinia } from '@pinia/testing';
import { describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter } from 'vue-router';

vi.mock('@/shared/composables/usePageTitle', () => ({
  usePageTitle: () => ({ setTitle: vi.fn() }),
}));
vi.mock('@/shared/stores/authStore', () => ({
  useAuthStore: () => ({
    authStatus: 'anonymous',
    isAuthenticated: false,
    isFullyAuthenticated: false,
    awaitingMfa: false,
  }),
}));
vi.mock('@/shared/stores/languageStore', () => ({
  useLanguageStore: () => ({ currentLocale: 'en', resumeLanguageUpdate: async () => false }),
}));

// Exercise the route records and global guards together without mounting any views.
async function guestRouter(strategy: 'custom' | 'canonical', logo: string | null) {
  createTestingPinia({
    createSpy: vi.fn,
    initialState: {
      bootstrap: {
        authenticated: false,
        domain_strategy: strategy,
        domains_enabled: true,
        domain_logo: logo,
      },
    },
  });
  const router = createRouter({ history: createMemoryHistory(), routes: secretRoutes });
  await setupRouterGuards(router);
  return router;
}

// The embedded confirmation and the dedicated page both return to this named route.
const refreshed = {
  name: 'Receipt link',
  params: { receiptIdentifier: 'first' },
  query: { ts: '1700000000000' },
};

describe.each([
  { logo: '/imagine/tenant/logo.png', masthead: true },
  { logo: null, masthead: false },
])('guest receipt layout on a custom domain with logo $logo', ({ logo, masthead }) => {
  const expected = {
    displayMasthead: masthead,
    displayNavigation: false,
    displayFooterLinks: false,
    displayPoweredBy: true,
    displayVersion: true,
  };

  it.each(['/receipt/first', '/receipt/first/burn'])(
    'keeps the custom layout on a named receipt refresh from %s',
    async path => {
      const router = await guestRouter('custom', logo);
      await router.push(path);
      expect(router.currentRoute.value.meta.layoutProps).toMatchObject(expected);

      await router.push(refreshed);
      expect(router.currentRoute.value.fullPath).toBe('/receipt/first?ts=1700000000000');
      expect(router.currentRoute.value.meta.layoutProps).toMatchObject(expected);
    }
  );

  it.each(['/receipt/first', '/receipt/first/burn'])(
    'keeps the custom layout when only the identifier changes on %s',
    async path => {
      const router = await guestRouter('custom', logo);
      await router.push(path);
      expect(router.currentRoute.value.meta.layoutProps).toMatchObject(expected);

      const next = path.replace('first', 'second');
      await router.push(next);
      expect(router.currentRoute.value.fullPath).toBe(next);
      expect(router.currentRoute.value.meta.layoutProps).toMatchObject(expected);
    }
  );
});

it('leaves the custom incoming and reveal layouts without a masthead or attribution', async () => {
  const router = await guestRouter('custom', '/imagine/tenant/logo.png');
  await router.push('/receipt/first');
  for (const path of ['/incoming', '/secret/second']) {
    await router.push(path);
    expect(router.currentRoute.value.fullPath).toBe(path);
    expect(router.currentRoute.value.meta.layoutProps).toMatchObject({
      displayMasthead: false,
      displayPoweredBy: false,
      displayNavigation: false,
      displayFooterLinks: false,
    });
  }
});

it('preserves the canonical receipt and burn defaults', async () => {
  const router = await guestRouter('canonical', null);
  await router.push('/receipt/first');
  await router.push(refreshed);
  expect(router.currentRoute.value.fullPath).toBe('/receipt/first?ts=1700000000000');
  expect(router.currentRoute.value.meta.layoutProps).toMatchObject({
    displayMasthead: true,
    displayNavigation: true,
    displayFooterLinks: true,
    displayPoweredBy: false,
  });
  await router.push('/receipt/first/burn');
  await router.push('/receipt/second/burn');
  expect(router.currentRoute.value.fullPath).toBe('/receipt/second/burn');
  expect(router.currentRoute.value.meta.layoutProps).toMatchObject({
    displayMasthead: false,
    displayNavigation: false,
    displayFooterLinks: false,
    displayPoweredBy: true,
  });
});

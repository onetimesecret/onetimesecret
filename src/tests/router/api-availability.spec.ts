// src/tests/router/api-availability.spec.ts
//
// API_ENABLED=false: the server answers 404 to all of /api, and the router
// shows the unavailable notice in place of each page that needs it. The matrix
// below is checked in both directions: a page is withheld unless it is listed,
// so a page that gains or loses `availableWithoutApi` fails until the decision
// is recorded here.

import { createTestingPinia } from '@pinia/testing';
import { setActivePinia } from 'pinia';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, type RouteRecordRaw } from 'vue-router';

import adminRoutes from '@/apps/admin/routes';
import { createAdminRouter } from '@/apps/admin/router';
import { createAppRouter } from '@/router';
import { apiUnavailableRoute, handleApiDisabled } from '@/utils/apiAvailability';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';

const AVAILABLE_WITHOUT_API = [
  // Static pages
  '/disabled',
  '/help',
  '/icons',
  '/pricing',
  '/pricing/:product',
  '/pricing/:product/:interval',
  // Sign-in and sign-out use /auth, not /api
  '/email-login',
  '/forgot',
  '/link-sso/:token',
  '/logout',
  '/mfa-verify',
  '/reset-password',
  '/signin',
  '/sso-link-confirm/:token',
  '/verify-account',
].sort();

function setApi(enabled: boolean) {
  useBootstrapStore().$patch({ api: { enabled } });
}

beforeEach(() => {
  setActivePinia(createTestingPinia({ createSpy: vi.fn, stubActions: false }));
});

describe('which pages work without the API', () => {
  it('matches the pinned set in the customer router', () => {
    const flagged = createAppRouter()
      .getRoutes()
      .filter((route) => route.meta.availableWithoutApi && route.name !== 'ApiUnavailable')
      .map((route) => route.path)
      .sort();
    expect(flagged).toEqual(AVAILABLE_WITHOUT_API);
  });

  it('flags no admin console page', () => {
    expect(adminRoutes.filter((route) => route.meta?.availableWithoutApi)).toEqual([]);
  });
});

describe('navigation while the API is disabled', () => {
  const beforeEnter = vi.fn(() => true);
  const page = { render: () => null };

  function makeRouter() {
    const routes: RouteRecordRaw[] = [
      { path: '/', name: 'Home', component: page },
      { path: '/help', name: 'Help', component: page, meta: { availableWithoutApi: true } },
      { path: '/secret/:id', name: 'Secret', component: page, beforeEnter },
      { path: '/:pathMatch(.*)*', name: 'NotFound', component: page },
      apiUnavailableRoute(),
    ];
    const router = createRouter({ history: createMemoryHistory(), routes });
    router.beforeEach((to) => handleApiDisabled(to) ?? true);
    return router;
  }

  beforeEach(() => beforeEnter.mockClear());

  it.each(['/', '/secret/abc123', '/secret/abc123?locale=de#x', '/secret/a%20b%2Fc'])(
    'shows the notice for %s, keeps the URL and does not run the page guard',
    async (url) => {
      setApi(false);
      const router = makeRouter();
      await router.push(url);
      expect(router.currentRoute.value.name).toBe('ApiUnavailable');
      expect(decodeURIComponent(router.currentRoute.value.fullPath)).toBe(decodeURIComponent(url));
      expect(beforeEnter).not.toHaveBeenCalled();
    }
  );

  it('keeps the pages that work without the API, and the not-found page', async () => {
    setApi(false);
    const router = makeRouter();
    await router.push('/help');
    expect(router.currentRoute.value.name).toBe('Help');
    await router.push('/no/such/page');
    expect(router.currentRoute.value.name).toBe('NotFound');
  });

  it('changes nothing while the API is enabled', async () => {
    setApi(true);
    const router = makeRouter();
    await router.push('/secret/abc123');
    expect(router.currentRoute.value.name).toBe('Secret');
    expect(beforeEnter).toHaveBeenCalledOnce();
  });

  it.each([
    ['customer', createAppRouter, '/no-such-page'],
    ['admin', createAdminRouter, '/colonel/no-such-page'],
  ])('never matches the notice by URL in the %s router', (_name, create, url) => {
    const router = create();
    expect(router.hasRoute('ApiUnavailable')).toBe(true);
    expect(router.resolve(url).name).toBe('NotFound');
  });
});

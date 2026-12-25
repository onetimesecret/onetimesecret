// src/tests/router/guards.routes.spec.ts

import { createTestingPinia } from '@pinia/testing';
import { setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, Mocked, test, vi } from 'vitest';
import {
  createMemoryHistory,
  createRouter,
  NavigationGuardReturn,
  RouteLocationNormalized,
  RouteLocationRaw,
  Router,
} from 'vue-router';

import {
  AuthValidator,
  handleColonelRequirement,
  handleOrgRoleRequirement,
  handleSsoOnlyRoute,
  setupRouterGuards,
  validateAuthentication,
  verifyIfChecking,
} from '@/router/guards.routes';
import { loggingService } from '@/services/logging.service';
import { useAuthStore } from '@/shared/stores';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import {
  useDomainPermissionLookup,
  useDomainSsoPermissionLookup,
  useOrganizationPermissionLookup,
  useResourcePermissions,
} from '@/shared/composables/useResourcePermissions';
import { isSsoOnlyMode } from '@/utils/features';
import { mockCustomer } from '../fixtures/bootstrap.fixture';
import { captureAppLogs } from '../utils/appLogs';

vi.mock('@/shared/composables/useResourcePermissions');

/**
 * Registration order of the beforeEach guards in setupRouterGuards(). Tests
 * pull a guard out of the mocked router by position; naming the positions
 * keeps a newly inserted guard a one-line change here.
 */
const GUARD = { verify: 0, layout: 1, api: 2, authFeature: 3, ssoOnly: 4, auth: 5 } as const;

/** Sync guard that blocks routes for disabled auth features. */
type FeatureGuard = (to: RouteLocationNormalized) => RouteLocationRaw | true;

/** Async guard that handles auth redirects and validation. */
type AuthGuard = (
  to: RouteLocationNormalized
) => Promise<NavigationGuardReturn>;

const protectedRoute: RouteLocationNormalized = {
  meta: { requiresAuth: true },
  fullPath: '/protected',
  path: '/protected',
  name: 'Protected',
  params: {},
  query: {},
  hash: '',
  matched: [],
  redirectedFrom: undefined,
};

const publicRoute: RouteLocationNormalized = {
  ...protectedRoute,
  meta: { requiresAuth: false },
};

vi.mock('@/shared/stores/authStore', () => ({
  useAuthStore: vi.fn(() => ({
    authStatus: 'anonymous',
    isAuthenticated: false,
    isFullyAuthenticated: false,
    awaitingMfa: false,
    refresh: vi.fn(),
  })),
}));

// The languageStore surface the main guard uses, with state, so the
// navigation-locale cases can see what was activated. Reset in beforeEach to
// "en already active": most specs call a guard directly without `from`,
// which the guard treats as a later navigation, after the first activation.
// The store's own recovery rules (which fallback, what is recorded) are in
// the languageStore specs; here recovery keeps the active locale or shows
// `fallback`, or throws `recoveryError` as when not even English activates.
const languageState = vi.hoisted(() => ({
  currentLocale: 'en' as string | null,
  supported: ['en', 'bg', 'de', 'fr'],
  preferred: 'en',
  failing: new Set<string>(),
  activations: [] as string[],
  /** `remember` as each setCurrentLocale call passed it (undefined: the default). */
  remembered: [] as Array<[string, boolean | undefined]>,
  fallback: 'en',
  recoveryError: null as Error | null,
  recoveries: [] as string[],
}));

vi.mock('@/shared/stores/languageStore', () => ({
  useLanguageStore: vi.fn(() => ({
    get currentLocale() {
      return languageState.currentLocale;
    },
    resolveSupportedLocale: (locale: string) =>
      languageState.supported.includes(locale) ? locale : null,
    preferredLocale: () => languageState.preferred,
    resumeLanguageUpdate: async () => false,
    // Resolves after the messages "load": a turn of the event loop, so a
    // guard that forgot to await it would let the navigation finish first.
    setCurrentLocale: async (locale: string, options?: { remember?: boolean }) => {
      languageState.activations.push(locale);
      languageState.remembered.push([locale, options?.remember]);
      await new Promise((resolve) => setTimeout(resolve, 0));
      if (languageState.failing.has(locale)) throw new Error(`messages for ${locale} did not load`);
      languageState.currentLocale = locale;
      return locale;
    },
    recoverFromLocaleLoadFailure: async (requested: string) => {
      languageState.recoveries.push(requested);
      await new Promise((resolve) => setTimeout(resolve, 0));
      if (languageState.recoveryError) throw languageState.recoveryError;
      languageState.currentLocale ??= languageState.fallback;
      return languageState.currentLocale;
    },
  })),
}));

// The theme query parameter's handler; a test makes it throw, as it does when
// localStorage is blocked.
const themeState = vi.hoisted(() => ({ error: null as Error | null }));

vi.mock('@/shared/composables/useTheme', () => ({
  useTheme: () => ({
    setTheme: () => {
      if (themeState.error) throw themeState.error;
    },
  }),
}));

vi.mock('@/shared/composables/usePageTitle', () => ({
  usePageTitle: vi.fn(() => ({
    setTitle: vi.fn(),
    useComputedTitle: vi.fn(),
    formatTitle: vi.fn(),
  })),
}));

vi.mock('@/utils/features', () => ({
  isSsoOnlyMode: vi.fn(() => false),
}));

vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: vi.fn(),
}));

// The org-role guard raises a notice when it refuses (#4566) via enqueue(),
// so a notice already on screen is kept and this one waits behind it. Hoisted
// so the factory below can close over them; vi.clearAllMocks() in beforeEach
// resets the spies and the visible flag. show stays on the mock for any caller
// that still replaces the visible notice outright.
const { notificationShow, notificationEnqueue, notificationState } = vi.hoisted(() => ({
  notificationShow: vi.fn(),
  notificationEnqueue: vi.fn(),
  notificationState: { isVisible: false },
}));

vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: vi.fn(() => ({
    show: notificationShow,
    enqueue: notificationEnqueue,
    get isVisible() {
      return notificationState.isVisible;
    },
  })),
}));

// The guard translates outside any component scope via the global composer;
// echo the key so assertions can name the string that was chosen.
vi.mock('@/i18n', () => ({
  globalComposer: { t: (key: string) => key },
}));

describe('Router Guards', () => {
  let router: Router;
  let pinia: ReturnType<typeof createTestingPinia>;


  beforeEach(() => {
    pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
      initialState: {
        bootstrap: {
          authenticated: false,
          domain_strategy: 'canonical',
          site_host: 'onetimesecret.com',
          display_domain: 'onetimesecret.com',
          domains_enabled: false,
          cust: null,
        },
      },
    });
    setActivePinia(pinia);
    useBootstrapStore();

    router = {
      beforeEach: vi.fn(),
      afterEach: vi.fn(),
      // The router owns every path unless a test says otherwise (routerOwnsPath).
      resolve: vi.fn(() => ({ name: 'Matched' })),
    } as unknown as Router;

    vi.clearAllMocks();
    notificationState.isVisible = false;
    languageState.currentLocale = 'en';
    languageState.preferred = 'en';
    languageState.failing.clear();
    languageState.activations = [];
    languageState.remembered = [];
    languageState.fallback = 'en';
    languageState.recoveryError = null;
    languageState.recoveries = [];
    themeState.error = null;
  });

  it('should setup router guards', () => {
    setupRouterGuards(router);
    expect(router.beforeEach).toHaveBeenCalled();
  });

  describe('custom domain layout guard (guard index 0)', () => {
    /**
     * The first beforeEach guard applies custom domain layout defaults
     * for guest/public routes. It skips:
     * - Non-custom domains (domain_strategy !== 'custom')
     * - Routes with requiresAuth (authenticated workspace pages)
     * - Routes with isAuthRoute (signin/signup handle their own branding)
     */

    type LayoutGuard = (to: RouteLocationNormalized) => true | undefined;

    const getLayoutGuard = (): LayoutGuard => {
      setupRouterGuards(router);
      return vi.mocked(router.beforeEach).mock.calls[GUARD.layout][0] as LayoutGuard;
    };

    it('returns early for non-custom domains', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ domain_strategy: 'canonical' });

      const guard = getLayoutGuard();
      const to = {
        meta: {},
        path: '/secret/abc123',
        name: 'SecretReveal',
        query: {},
        params: {},
        hash: '',
        fullPath: '/secret/abc123',
        matched: [],
        redirectedFrom: undefined,
      } as RouteLocationNormalized;

      const result = guard(to);
      expect(result).toBe(true);
      // meta.layoutProps should NOT be set
      expect(to.meta.layoutProps).toBeUndefined();
    });

    it('returns early for requiresAuth routes on custom domain', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ domain_strategy: 'custom' });

      const guard = getLayoutGuard();
      const to = {
        meta: { requiresAuth: true },
        path: '/dashboard',
        name: 'Dashboard',
        query: {},
        params: {},
        hash: '',
        fullPath: '/dashboard',
        matched: [],
        redirectedFrom: undefined,
      } as RouteLocationNormalized;

      const result = guard(to);
      expect(result).toBe(true);
      expect(to.meta.layoutProps).toBeUndefined();
    });

    it('returns early for isAuthRoute routes on custom domain (signin/signup handle own branding)', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ domain_strategy: 'custom' });

      const guard = getLayoutGuard();
      const to = {
        meta: { isAuthRoute: true },
        path: '/signin',
        name: 'Sign In',
        query: {},
        params: {},
        hash: '',
        fullPath: '/signin',
        matched: [],
        redirectedFrom: undefined,
      } as RouteLocationNormalized;

      const result = guard(to);
      expect(result).toBe(true);
      // Auth routes handle their own layout — guard should NOT override layoutProps
      expect(to.meta.layoutProps).toBeUndefined();
    });

    it('overrides layoutProps for public routes on custom domain', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ domain_strategy: 'custom', domain_logo: 'https://example.com/logo.png' });

      const guard = getLayoutGuard();
      const to = {
        meta: {},
        path: '/secret/abc123',
        name: 'SecretReveal',
        query: {},
        params: {},
        hash: '',
        fullPath: '/secret/abc123',
        matched: [],
        redirectedFrom: undefined,
      } as RouteLocationNormalized;

      guard(to);
      const layoutProps = to.meta.layoutProps as Record<string, unknown>;
      expect(layoutProps).toBeDefined();
      // Masthead is always off on custom domains, even with a logo configured:
      // the page body owns the logo. Gating it on logo presence duplicated the
      // /incoming header and leaked the masthead onto the reveal page.
      expect(layoutProps.displayMasthead).toBe(false);
      expect(layoutProps.displayNavigation).toBe(false);
      expect(layoutProps.displayFooterLinks).toBe(false);
    });

    it('keeps displayMasthead false when custom domain has no logo', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ domain_strategy: 'custom', domain_logo: null });

      const guard = getLayoutGuard();
      const to = {
        meta: {},
        path: '/secret/abc123',
        name: 'SecretReveal',
        query: {},
        params: {},
        hash: '',
        fullPath: '/secret/abc123',
        matched: [],
        redirectedFrom: undefined,
      } as RouteLocationNormalized;

      guard(to);
      const layoutProps = to.meta.layoutProps as Record<string, unknown>;
      expect(layoutProps.displayMasthead).toBe(false);
    });
  });

  it('should redirect authenticated users from auth routes', async () => {
    setupRouterGuards(router);

    // Index 3: main guard (0=custom-domain, 1=feature-check, 2=sso-only, 3=main)
    const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.auth][0] as AuthGuard;
    const to: RouteLocationNormalized = {
      meta: { isAuthRoute: true },
      query: {},
      path: '/auth',
      name: 'Auth',
      params: {},
      hash: '',
      fullPath: '/auth',
      matched: [],
      redirectedFrom: undefined
    };

    const authStore = { authStatus: 'authenticated', isAuthenticated: true, isFullyAuthenticated: true };
    vi.mocked(useAuthStore).mockReturnValue(authStore as ReturnType<typeof useAuthStore>);

    const result = await guard(to);

    expect(result).toEqual({ name: 'Dashboard' });
  });

  describe('auth-route redirect param validation (L-5, via main guard)', () => {
    // handleAuthRouteRedirect validates the ?redirect param with the shared
    // isValidInternalPath (rejects protocol-relative, embedded '://',
    // backslashes, control characters, encoded traversal and over-length
    // paths), falling back to Dashboard. Exercised through the main guard
    // (index 3) for an authenticated user hitting an auth route.
    //
    // A valid param resolves to the RAW STRING, not { path }: vue-router runs
    // a `path` through parseURL as a path only, which silently strips ?query
    // and #hash. See the string/object cases below.

    const authRouteWithRedirect = (redirect: string): RouteLocationNormalized => ({
      meta: { isAuthRoute: true },
      query: { redirect },
      path: '/signin',
      name: 'Sign In',
      params: {},
      hash: '',
      fullPath: '/signin',
      matched: [],
      redirectedFrom: undefined,
    });

    const getMainGuard = (): AuthGuard => {
      setupRouterGuards(router);
      const authStore = { authStatus: 'authenticated', isAuthenticated: true, isFullyAuthenticated: true };
      vi.mocked(useAuthStore).mockReturnValue(authStore as ReturnType<typeof useAuthStore>);
      // Index 3: main guard (0=custom-domain, 1=feature-check, 2=sso-only, 3=main)
      return vi.mocked(router.beforeEach).mock.calls[GUARD.auth][0] as AuthGuard;
    };

    it('honours a valid internal redirect param', async () => {
      const result = await getMainGuard()(authRouteWithRedirect('/dashboard/settings'));
      expect(result).toBe('/dashboard/settings');
    });

    it('rejects repeated redirect params and falls back to Dashboard', async () => {
      const to = authRouteWithRedirect(
        ['/dashboard/settings', '/account'] as unknown as string
      );

      expect(await getMainGuard()(to)).toEqual({ name: 'Dashboard' });
    });

    it('preserves the query string and hash through the guard', async () => {
      // The regression: returning { path: redirectParam } handed vue-router a
      // value it parses as a path ONLY, so '?view=raw' and '#content' were
      // dropped and the user landed on a bare /secret/abc.
      const target = '/secret/abc?view=raw#content';
      const result = await getMainGuard()(authRouteWithRedirect(target));

      expect(result).toBe(target);
      // Explicitly NOT the object form, which is what loses them.
      expect(result).not.toEqual({ path: target });
    });

    it('preserves multiple query params and their ordering', async () => {
      const target = '/search?q=a%20b&sort=desc&page=2#results';
      expect(await getMainGuard()(authRouteWithRedirect(target))).toBe(target);
    });

    it('rejects a protocol-relative redirect (//evil) and falls back to Dashboard', async () => {
      const result = await getMainGuard()(authRouteWithRedirect('//evil'));
      expect(result).toEqual({ name: 'Dashboard' });
    });

    it('rejects an embedded-protocol redirect (/a://b) and falls back to Dashboard', async () => {
      const result = await getMainGuard()(authRouteWithRedirect('/a://b'));
      expect(result).toEqual({ name: 'Dashboard' });
    });

    it('rejects an over-length redirect (>2048 chars) and falls back to Dashboard', async () => {
      const overLength = '/' + 'a'.repeat(2048);
      const result = await getMainGuard()(authRouteWithRedirect(overLength));
      expect(result).toEqual({ name: 'Dashboard' });
    });

    it('rejects a backslash-disguised authority and falls back to Dashboard', async () => {
      const result = await getMainGuard()(authRouteWithRedirect('/\\evil.example'));
      expect(result).toEqual({ name: 'Dashboard' });
    });

    it('rejects an encoded traversal and falls back to Dashboard', async () => {
      const result = await getMainGuard()(authRouteWithRedirect('/%2e%2e/admin'));
      expect(result).toEqual({ name: 'Dashboard' });
    });

    it('rejects a CRLF-carrying redirect and falls back to Dashboard', async () => {
      const result = await getMainGuard()(authRouteWithRedirect('/x%0D%0ASet-Cookie:%20a=b'));
      expect(result).toEqual({ name: 'Dashboard' });
    });

    describe('redirect to a path outside this bundle (/colonel from the customer router)', () => {
      // Returning '/colonel' as a SPA redirect rendered the customer router's
      // NotFound under the new URL. The guard hard-navigates instead and
      // returns false to abort the SPA nav (same posture as the colonel gate).
      // What the real customer router resolves /colonel to is pinned in
      // src/tests/utils/navigation.spec.ts.
      let originalLocation: Location;
      let assignMock: ReturnType<typeof vi.fn>;

      beforeEach(() => {
        originalLocation = window.location;
        assignMock = vi.fn();
        // Keep origin: hardNavigate resolves the target against it.
        Object.defineProperty(window, 'location', {
          value: { ...originalLocation, assign: assignMock },
          writable: true,
          configurable: true,
        });
      });

      afterEach(() => {
        Object.defineProperty(window, 'location', {
          value: originalLocation,
          writable: true,
          configurable: true,
        });
      });

      it('hard-navigates and aborts instead of returning the path', async () => {
        const guard = getMainGuard();
        vi.mocked(router.resolve).mockReturnValueOnce({ name: 'NotFound' } as ReturnType<
          Router['resolve']
        >);

        const result = await guard(authRouteWithRedirect('/colonel'));

        expect(router.resolve).toHaveBeenCalledWith('/colonel');
        expect(assignMock).toHaveBeenCalledWith('/colonel');
        // false, not the Dashboard fallback: the main guard must not treat the
        // abort as "no redirect" and fall through.
        expect(result).toBe(false);
      });

      it('does not hard-navigate a path the router owns', async () => {
        const result = await getMainGuard()(authRouteWithRedirect('/dashboard/settings'));

        expect(result).toBe('/dashboard/settings');
        expect(assignMock).not.toHaveBeenCalled();
      });
    });
  });

  it('should handle root path redirect for authenticated users', async () => {
    setupRouterGuards(router);

    // Index 3: main guard (0=custom-domain, 1=feature-check, 2=sso-only, 3=main)
    const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.auth][0] as AuthGuard;
    const to: RouteLocationNormalized = {
      path: '/',
      query: {},
      name: 'Home',
      params: {},
      hash: '',
      fullPath: '/',
      matched: [],
      redirectedFrom: undefined,
      meta: {}
    };

    const authStore = { authStatus: 'authenticated', isAuthenticated: true, isFullyAuthenticated: true };
    vi.mocked(useAuthStore).mockReturnValue(authStore as ReturnType<typeof useAuthStore>);

    const result = await guard(to);

    expect(result).toEqual({ name: 'Dashboard' });
  });

  describe('disabled auth feature guard', () => {
    it('should redirect /signup to / when signup is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: false, signin: true },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signup' as const, isAuthRoute: true },
        path: '/signup',
        name: 'Sign Up',
        query: {},
        params: {},
        hash: '',
        fullPath: '/signup',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should allow /signup when signup is enabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: true },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signup' as const, isAuthRoute: true },
        path: '/signup',
        name: 'Sign Up',
        query: {},
        params: {},
        hash: '',
        fullPath: '/signup',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toBe(true);
    });

    it('should redirect /signin to / when signin is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: false },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/signin',
        name: 'Sign In',
        query: {},
        params: {},
        hash: '',
        fullPath: '/signin',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should redirect when auth is entirely disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: false, signup: true, signin: true },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signup' as const, isAuthRoute: true },
        path: '/signup',
        name: 'Sign Up',
        query: {},
        params: {},
        hash: '',
        fullPath: '/signup',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should redirect /mfa-verify to / when signin is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: false },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/mfa-verify',
        name: 'MFA Verify',
        query: {},
        params: {},
        hash: '',
        fullPath: '/mfa-verify',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should redirect /reset-password to / when signin is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: false },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/reset-password',
        name: 'Reset Password (Rodauth)',
        query: {},
        params: {},
        hash: '',
        fullPath: '/reset-password',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should block signin sub-routes when auth is entirely disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: false, signup: true, signin: true },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/email-login',
        name: 'Email Login',
        query: {},
        params: {},
        hash: '',
        fullPath: '/email-login',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should redirect /forgot to / when signin is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: false },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/forgot',
        name: 'Forgot Password',
        query: {},
        params: {},
        hash: '',
        fullPath: '/forgot',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should allow /mfa-verify when signin is enabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: true },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/mfa-verify',
        name: 'MFA Verify',
        query: {},
        params: {},
        hash: '',
        fullPath: '/mfa-verify',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toBe(true);
    });

    it('should redirect /email-login to / when signin is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: true, signin: false },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signin' as const, isAuthRoute: true },
        path: '/email-login',
        name: 'Email Login',
        query: {},
        params: {},
        hash: '',
        fullPath: '/email-login',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should redirect /signup/:planCode to / when signup is disabled', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({
        authentication: { enabled: true, signup: false, signin: true },
      });

      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: { requiresFeature: 'signup' as const, isAuthRoute: true },
        path: '/signup/professional',
        name: 'Sign Up with Plan',
        query: {},
        params: { planCode: 'professional' },
        hash: '',
        fullPath: '/signup/professional',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toEqual({ path: '/' });
    });

    it('should not redirect routes without requiresFeature', () => {
      setupRouterGuards(router);
      const guard = vi.mocked(router.beforeEach).mock.calls[GUARD.authFeature][0] as FeatureGuard;
      const to = {
        meta: {},
        path: '/some-page',
        name: 'Some Page',
        query: {},
        params: {},
        hash: '',
        fullPath: '/some-page',
        matched: [],
        redirectedFrom: undefined,
      };

      const result = guard(to as RouteLocationNormalized);
      expect(result).toBe(true);
    });
  });

  describe('validateAuthentication (#4456)', () => {
    let mockValidator: Mocked<AuthValidator>;
    let protectedRoute: RouteLocationNormalized;

    beforeEach(() => {
      mockValidator = {
        authStatus: 'authenticated',
        refresh: vi.fn().mockResolvedValue('applied'),
      } satisfies Mocked<AuthValidator>;

      protectedRoute = {
        meta: { requiresAuth: true },
        fullPath: '/protected',
        path: '/protected',
        name: 'Protected',
        params: {},
        query: {},
        hash: '',
        matched: [],
        redirectedFrom: undefined,
      } as RouteLocationNormalized;
    });

    test('allows a hydrated authenticated session without any request', async () => {
      const result = await validateAuthentication(mockValidator, protectedRoute);
      expect(mockValidator.refresh).not.toHaveBeenCalled();
      expect(result).toBe(true);
    });

    test.each(['anonymous', 'mfa_pending'] as const)(
      'refuses %s without any request',
      async (status) => {
        mockValidator.authStatus = status;
        const result = await validateAuthentication(mockValidator, protectedRoute);
        expect(mockValidator.refresh).not.toHaveBeenCalled();
        expect(result).toBe(false);
      }
    );

    test('always returns true for public routes, even while checking', async () => {
      mockValidator.authStatus = 'checking';
      const result = await validateAuthentication(mockValidator, publicRoute);
      expect(mockValidator.refresh).not.toHaveBeenCalled();
      expect(result).toBe(true);
    });

    test('checking verifies exactly once, then decides from the answer', async () => {
      mockValidator.authStatus = 'checking';
      mockValidator.refresh.mockImplementationOnce(async () => {
        mockValidator.authStatus = 'anonymous';
        return 'applied';
      });

      const result = await validateAuthentication(mockValidator, protectedRoute);

      expect(mockValidator.refresh).toHaveBeenCalledTimes(1);
      expect(mockValidator.refresh).toHaveBeenCalledWith({
        kind: 'ordinary',
        reason: 'initial-verification',
      });
      expect(result).toBe(false);
    });

    test('checking never becomes a /signin bounce when verification fails', async () => {
      mockValidator.authStatus = 'checking';
      mockValidator.refresh.mockImplementationOnce(async () => {
        mockValidator.authStatus = 'unavailable';
        return 'failed';
      });

      // true = do not redirect to /signin. `unavailable` is not a sign-out.
      expect(await validateAuthentication(mockValidator, protectedRoute)).toBe(true);
    });

    test('unavailable is not a sign-out: no redirect, no request', async () => {
      mockValidator.authStatus = 'unavailable';
      const result = await validateAuthentication(mockValidator, protectedRoute);
      expect(mockValidator.refresh).not.toHaveBeenCalled();
      expect(result).toBe(true);
    });
  });

  describe('first guard: verifyIfChecking (#4456)', () => {
    test.each(['authenticated', 'anonymous', 'mfa_pending', 'unavailable'] as const)(
      'a verified %s status makes no request during navigation',
      async (status) => {
        const store: Mocked<AuthValidator> = { authStatus: status, refresh: vi.fn() };
        await verifyIfChecking(store);
        expect(store.refresh).not.toHaveBeenCalled();
      }
    );

    test('is registered ahead of every guard that reads auth state', async () => {
      const router = { beforeEach: vi.fn(), afterEach: vi.fn() } as unknown as Router;
      const store = { authStatus: 'checking', refresh: vi.fn().mockResolvedValue('failed') };
      vi.mocked(useAuthStore).mockReturnValue(store as unknown as ReturnType<typeof useAuthStore>);

      await setupRouterGuards(router);
      const first = vi.mocked(router.beforeEach).mock.calls[GUARD.verify][0] as () => Promise<boolean>;

      expect(GUARD.verify).toBe(0);
      expect(await first()).toBe(true);
      expect(store.refresh).toHaveBeenCalledTimes(1);
    });
  });

  describe('SSO-only mode guard (handleSsoOnlyRoute)', () => {
    // Direct unit tests for handleSsoOnlyRoute — no router registration needed.

    const makeRoute = (
      overrides: Partial<RouteLocationNormalized> = {}
    ): RouteLocationNormalized => ({
      meta: {},
      path: '/test',
      name: 'Test',
      query: {},
      params: {},
      hash: '',
      fullPath: '/test',
      matched: [],
      redirectedFrom: undefined,
      ...overrides,
    });

    beforeEach(() => {
      vi.mocked(isSsoOnlyMode).mockReturnValue(false);
    });

    it('should pass through routes without excludeSsoOnly meta', () => {
      const to = makeRoute({ meta: {} });

      const result = handleSsoOnlyRoute(to);
      expect(result).toBeNull();
    });

    it('should pass through excludeSsoOnly routes when SSO-only mode is inactive', () => {
      vi.mocked(isSsoOnlyMode).mockReturnValue(false);

      const to = makeRoute({
        meta: { excludeSsoOnly: true },
        path: '/signup',
        name: 'Sign Up',
      });

      const result = handleSsoOnlyRoute(to);
      expect(result).toBeNull();
    });

    it('should redirect unauthenticated excludeSsoOnly routes to /signin when SSO-only mode is active', () => {
      vi.mocked(isSsoOnlyMode).mockReturnValue(true);
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as ReturnType<typeof useAuthStore>);

      const to = makeRoute({
        meta: { excludeSsoOnly: true },
        path: '/signup',
        name: 'Sign Up',
      });

      const result = handleSsoOnlyRoute(to);
      expect(result).toEqual({ path: '/signin' });
    });

    it('should NOT redirect /signin to itself (prevents infinite loop)', () => {
      vi.mocked(isSsoOnlyMode).mockReturnValue(true);

      const to = makeRoute({
        meta: { excludeSsoOnly: true },
        path: '/signin',
        name: 'Sign In',
      });

      const result = handleSsoOnlyRoute(to);
      expect(result).toBeNull();
    });

    it('should redirect /forgot when SSO-only mode is active (unauthenticated)', () => {
      vi.mocked(isSsoOnlyMode).mockReturnValue(true);
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as ReturnType<typeof useAuthStore>);

      const to = makeRoute({
        meta: { excludeSsoOnly: true },
        path: '/forgot',
        name: 'Forgot Password',
      });

      const result = handleSsoOnlyRoute(to);
      expect(result).toEqual({ path: '/signin' });
    });

    it('should redirect /reset-password when SSO-only mode is active (unauthenticated)', () => {
      vi.mocked(isSsoOnlyMode).mockReturnValue(true);
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as ReturnType<typeof useAuthStore>);

      const to = makeRoute({
        meta: { excludeSsoOnly: true },
        path: '/reset-password',
        name: 'Reset Password',
      });

      const result = handleSsoOnlyRoute(to);
      expect(result).toEqual({ path: '/signin' });
    });

    describe('redirect target based on auth store state', () => {
      // The redirect decision now depends on authStore.isFullyAuthenticated,
      // NOT on route metadata (requiresAuth). This prevents double-redirects
      // when an authenticated user hits a public excludeSsoOnly route.

      it('should redirect authenticated user on auth-required excluded route to /account', () => {
        vi.mocked(isSsoOnlyMode).mockReturnValue(true);
        vi.mocked(useAuthStore).mockReturnValue({
          isFullyAuthenticated: true,
        } as ReturnType<typeof useAuthStore>);

        const to = makeRoute({
          meta: { excludeSsoOnly: true, requiresAuth: true },
          path: '/account/region',
          name: 'Data Region',
        });

        const result = handleSsoOnlyRoute(to);
        expect(result).toEqual({ path: '/account' });
      });

      it('should redirect authenticated user on public excluded route to /account', () => {
        // This is the key behavioral change: previously this would wrongly
        // redirect to /signin because it checked requiresAuth (false here),
        // but now it checks isFullyAuthenticated from the auth store.
        vi.mocked(isSsoOnlyMode).mockReturnValue(true);
        vi.mocked(useAuthStore).mockReturnValue({
          isFullyAuthenticated: true,
        } as ReturnType<typeof useAuthStore>);

        const to = makeRoute({
          meta: { excludeSsoOnly: true, requiresAuth: false },
          path: '/signup',
          name: 'Sign Up',
        });

        const result = handleSsoOnlyRoute(to);
        expect(result).toEqual({ path: '/account' });
      });

      it('should redirect unauthenticated user on auth-required excluded route to /signin', () => {
        vi.mocked(isSsoOnlyMode).mockReturnValue(true);
        vi.mocked(useAuthStore).mockReturnValue({
          isFullyAuthenticated: false,
        } as ReturnType<typeof useAuthStore>);

        const to = makeRoute({
          meta: { excludeSsoOnly: true, requiresAuth: true },
          path: '/account/region',
          name: 'Data Region',
        });

        const result = handleSsoOnlyRoute(to);
        expect(result).toEqual({ path: '/signin' });
      });

      it('should redirect unauthenticated user on public excluded route to /signin', () => {
        vi.mocked(isSsoOnlyMode).mockReturnValue(true);
        vi.mocked(useAuthStore).mockReturnValue({
          isFullyAuthenticated: false,
        } as ReturnType<typeof useAuthStore>);

        const to = makeRoute({
          meta: { excludeSsoOnly: true },
          path: '/forgot',
          name: 'Forgot Password',
        });

        const result = handleSsoOnlyRoute(to);
        expect(result).toEqual({ path: '/signin' });
      });
    });

    describe('requiredInSsoOnly precedence', () => {
      // Precedence over excludeSsoOnly — see requiredInSsoOnly in
      // src/types/router.ts. No real route carries both flags (the sweep spec
      // forbids the combination), so the double-flag case uses a synthetic
      // route location.

      it('allows a requiredInSsoOnly route when SSO-only mode is active', () => {
        vi.mocked(isSsoOnlyMode).mockReturnValue(true);

        const to = makeRoute({
          meta: { requiredInSsoOnly: true },
          path: '/sso-link-confirm/abc123',
          name: 'SSO Link Confirm',
        });

        const result = handleSsoOnlyRoute(to);
        expect(result).toBeNull();
      });

      it('allows a synthetic double-flagged route (requiredInSsoOnly wins) and warns via loggingService', () => {
        vi.mocked(isSsoOnlyMode).mockReturnValue(true);
        vi.mocked(useAuthStore).mockReturnValue({
          isFullyAuthenticated: false,
        } as ReturnType<typeof useAuthStore>);
        const warnSpy = vi
          .spyOn(loggingService, 'warn')
          .mockImplementation(() => {});

        // Without the precedence early-return this would redirect to /signin.
        const to = makeRoute({
          meta: { requiredInSsoOnly: true, excludeSsoOnly: true },
          path: '/mfa-verify',
          name: 'MFA Verify',
        });

        const result = handleSsoOnlyRoute(to);
        expect(result).toBeNull();
        expect(warnSpy).toHaveBeenCalledWith(
          expect.stringContaining('requiredInSsoOnly'),
          { path: '/mfa-verify' }
        );

        warnSpy.mockRestore();
      });
    });
  });

  describe('org-role requirement guard (handleOrgRoleRequirement)', () => {
    // Direct unit tests for handleOrgRoleRequirement. The organization store is
    // mocked so each test controls cached orgs, list-fetched state, and fetch
    // outcomes without hitting the API.

    type OrgRecord = { extid: string; current_user_role: string | null };

    const makeStore = (overrides: Record<string, unknown> = {}) =>
      ({
        isListFetched: true,
        organizations: [] as OrgRecord[],
        currentOrganization: null as OrgRecord | null,
        getOrganizationByExtid: (_extid: string): OrgRecord | undefined => undefined,
        fetchOrganizations: vi.fn(async () => []),
        fetchOrganization: vi.fn(async () => {
          throw new Error('not found');
        }),
        ...overrides,
      }) as unknown as ReturnType<typeof useOrganizationStore>;

    const makeRoute = (
      overrides: Partial<RouteLocationNormalized> = {}
    ): RouteLocationNormalized => ({
      meta: {},
      path: '/test',
      name: 'Test',
      query: {},
      params: {},
      hash: '',
      fullPath: '/test',
      matched: [],
      redirectedFrom: undefined,
      ...overrides,
    });

    const useStore = (store: ReturnType<typeof useOrganizationStore>) =>
      vi.mocked(useOrganizationStore).mockReturnValue(store);

    it('allows routes without requiresOrgRole', async () => {
      useStore(makeStore());
      const result = await handleOrgRoleRequirement(makeRoute({ meta: {} }));
      expect(result).toBeNull();
    });

    it.each([
      [true, null],
      [false, 'web.organizations.invitations.permission_required'],
      [null, 'web.organizations.access_unconfirmed_notice'],
    ] as const)('checks the target organization for delegated invitation access (%s)', async (allowed, notice) => {
      useStore(makeStore({ getOrganizationByExtid: () => ({ extid: 'target', current_user_role: 'member' }) }));
      const record = { permissions: { can_manage_invitations: allowed }, membership: { role: 'member' } };
      const fetchOrganizationPermissions = vi.fn().mockResolvedValue(allowed === null ? null : record);
      vi.mocked(useOrganizationPermissionLookup).mockReturnValue(fetchOrganizationPermissions);
      const route = makeRoute({
        name: 'Organization Settings', params: { extid: 'target', tab: 'members' }, meta: { requiresOrgRole: 'admin' },
      });
      expect(await handleOrgRoleRequirement(route)).toEqual(notice ? { path: '/dashboard' } : null);
      expect(fetchOrganizationPermissions).toHaveBeenCalledWith('target');
      if (notice) expect(notificationEnqueue).toHaveBeenCalledWith(notice, 'info', 'top', 10000);

      route.params.tab = 'settings';
      expect(await handleOrgRoleRequirement(route)).toEqual({ path: '/dashboard' });
      expect(fetchOrganizationPermissions).toHaveBeenCalledTimes(1);
    });

    it('admits an admin to the Members tab when invitations and organization details are unavailable', async () => {
      const store = makeStore();
      useStore(store);
      const fetchOrganizationPermissions = vi.fn().mockResolvedValue({
        permissions: { can_manage_invitations: false }, membership: { role: 'admin' },
      });
      vi.mocked(useOrganizationPermissionLookup).mockReturnValue(fetchOrganizationPermissions);
      const route = makeRoute({
        name: 'Organization Settings', params: { extid: 'target', tab: 'members' }, meta: { requiresOrgRole: 'admin' },
      });
      expect(await handleOrgRoleRequirement(route)).toBeNull();
      expect(store.fetchOrganization).not.toHaveBeenCalled();
    });

    describe('delegated tenant SSO', () => {
      const roleStore = (role: string) => makeStore({
        getOrganizationByExtid: (extid: string) => ({ extid, current_user_role: role }),
      });
      const domainRoute = () => makeRoute({
        name: 'DomainSigninSso', params: { orgid: 'target', extid: 'domain' },
        meta: { requiresOrgRole: 'admin' },
      });

      it.each([
        [true, false, true], [false, false, false], [false, true, true],
        [undefined, undefined, false], [undefined, true, false],
      ] as const)('checks Incoming on the selected domain (allowed %s, feature required %s)', async (allowed, featureRequired, enters) => {
        useStore(roleStore('member'));
        const lookup = vi.fn().mockResolvedValue({
          permissions: { can_manage_incoming: allowed, incoming_feature_required: featureRequired }, membership: { role: 'member' },
        });
        vi.mocked(useDomainPermissionLookup).mockReturnValue(lookup);
        const route = domainRoute();
        route.name = 'DomainIncoming';
        expect(await handleOrgRoleRequirement(route)).toEqual(enters ? null : { path: '/dashboard' });
        expect(lookup).toHaveBeenCalledWith('target', 'domain');
      });

      it.each([
        [true, null],
        [false, 'web.domains.sso.access_denied'],
        [undefined, 'web.organizations.access_unconfirmed_notice'],
      ] as const)('checks the org and domain for the delegated SSO route (%s)', async (allowed, notice) => {
        useStore(roleStore('member'));
        const lookup = vi.fn().mockResolvedValue({ allowed, role: 'member' });
        vi.mocked(useDomainSsoPermissionLookup).mockReturnValue(lookup);
        const route = domainRoute();
        expect(await handleOrgRoleRequirement(route)).toEqual(notice ? { path: '/dashboard' } : null);
        expect(lookup).toHaveBeenCalledWith('target', 'domain');
        if (notice) expect(notificationEnqueue).toHaveBeenCalledWith(notice, 'info', 'top', 10000);
        route.name = 'DomainSignin';
        expect(await handleOrgRoleRequirement(route)).toEqual({ path: '/dashboard' });
        expect(lookup).toHaveBeenCalledTimes(1);
      });

      it.each(['domain', 'organization'])('admits a revoked owner from a cold %s SSO link without org details', async target => {
        const store = makeStore();
        useStore(store);
        const record = {
          extid: 'target', membership: { role: 'owner' }, domains: [{ permissions: { can_manage_sso: false } }],
        };
        const fetchAllPermissions = vi.fn().mockResolvedValue({ organizations: [record] });
        vi.mocked(useResourcePermissions, { partial: true }).mockReturnValue({ fetchAllPermissions });
        const lookup = vi.fn().mockResolvedValue({ allowed: false, role: 'owner' });
        vi.mocked(useDomainSsoPermissionLookup).mockReturnValue(lookup);
        const route = target === 'domain' ? domainRoute() : makeRoute({
          name: 'Organization Settings', params: { extid: 'target', tab: 'sso' }, meta: { requiresOrgRole: 'admin' },
        });
        expect(await handleOrgRoleRequirement(route)).toBeNull();
        expect(store.fetchOrganization).not.toHaveBeenCalled();
      });

      it('redirects old SSO links directly to the guarded SSO route', async () => {
        useStore(roleStore('member'));
        const route = domainRoute();
        route.name = 'DomainSignin';
        route.query = { modal: 'sso', lang: 'fr' };
        route.hash = '#credentials';
        expect(await handleOrgRoleRequirement(route)).toEqual({
          name: 'DomainSigninSso', params: route.params, query: { lang: 'fr' }, hash: '#credentials', replace: true,
        });
      });

      it('uses the org role fallback only when the permission record is unavailable', async () => {
        useStore(roleStore('owner'));
        const lookup = vi.fn()
          .mockResolvedValueOnce({ role: 'member', allowed: false })
          .mockResolvedValueOnce(undefined);
        vi.mocked(useDomainSsoPermissionLookup).mockReturnValue(lookup);
        expect(await handleOrgRoleRequirement(domainRoute())).toEqual({ path: '/dashboard' });
        expect(await handleOrgRoleRequirement(domainRoute())).toBeNull();
      });

      it.each([
        [[true], null],
        [[false], 'web.domains.sso.access_denied'],
        [[undefined], 'web.organizations.access_unconfirmed_notice'],
      ] as const)('checks only the target org for the SSO overview (%j)', async (actions, notice) => {
        useStore(roleStore('member'));
        const record = (extid: string, allowed: readonly (boolean | undefined)[]) => ({
          extid, membership: { role: 'member' }, domains: allowed.map(can_manage_sso => ({ permissions: { can_manage_sso } })),
        });
        const fetchAllPermissions = vi.fn().mockResolvedValue({
          organizations: [record('other', [true]), record('target', actions)],
        });
        vi.mocked(useResourcePermissions, { partial: true }).mockReturnValue({ fetchAllPermissions });
        const route = makeRoute({
          name: 'Organization Settings', params: { extid: 'target', tab: 'sso' }, meta: { requiresOrgRole: 'admin' },
        });
        expect(await handleOrgRoleRequirement(route)).toEqual(notice ? { path: '/dashboard' } : null);
        if (notice) expect(notificationEnqueue).toHaveBeenCalledWith(notice, 'info', 'top', 10000);
        route.params.tab = 'domains';
        expect(await handleOrgRoleRequirement(route)).toEqual({ path: '/dashboard' });
        expect(fetchAllPermissions).toHaveBeenCalledTimes(1);
      });
    });

    describe('list page (/orgs, no org in path)', () => {
      it('allows when the user owns at least one org', async () => {
        useStore(makeStore({ organizations: [{ extid: 'on1', current_user_role: 'member' }, { extid: 'on2', current_user_role: 'owner' }] }));
        const result = await handleOrgRoleRequirement(
          makeRoute({ path: '/orgs', meta: { requiresOrgRole: 'owner' } })
        );
        expect(result).toBeNull();
        expect(notificationEnqueue).not.toHaveBeenCalled();
      });

      it('redirects to /dashboard with an owner-required notice when the user owns no org', async () => {
        // #4566: the redirect alone was a silent bounce. The notice names the
        // role the page needs, so the user knows why they are on /dashboard.
        useStore(makeStore({ organizations: [{ extid: 'on1', current_user_role: 'admin' }, { extid: 'on2', current_user_role: 'member' }] }));
        const result = await handleOrgRoleRequirement(
          makeRoute({ path: '/orgs', meta: { requiresOrgRole: 'owner' } })
        );
        expect(result).toEqual({ path: '/dashboard' });
        expect(notificationEnqueue).toHaveBeenCalledTimes(1);
        expect(notificationEnqueue).toHaveBeenCalledWith(
          'web.organizations.owner_required_notice',
          'info',
          'top',
          10000
        );
      });

      it('fetches the list first when not yet loaded, then decides', async () => {
        const store = makeStore({
          isListFetched: false,
          organizations: [{ extid: 'on1', current_user_role: 'owner' }],
        });
        useStore(store);
        const result = await handleOrgRoleRequirement(
          makeRoute({ path: '/orgs', meta: { requiresOrgRole: 'owner' } })
        );
        expect(store.fetchOrganizations).toHaveBeenCalled();
        expect(result).toBeNull();
      });

      it('fails closed (redirect) when the list fetch rejects', async () => {
        useStore(
          makeStore({
            isListFetched: false,
            fetchOrganizations: vi.fn(async () => {
              throw new Error('network');
            }),
          })
        );
        const result = await handleOrgRoleRequirement(
          makeRoute({ path: '/orgs', meta: { requiresOrgRole: 'owner' } })
        );
        expect(result).toEqual({ path: '/dashboard' });
        // The check did not complete, so the notice reports unconfirmed
        // access instead of naming a role the guard never learned.
        expect(notificationEnqueue).toHaveBeenCalledWith(
          'web.organizations.access_unconfirmed_notice',
          'info',
          'top',
          10000
        );
      });

      it('queues behind a notice already on screen and still redirects', async () => {
        // App.vue's session-transition notice (shown by the page that loads
        // after the session was replaced elsewhere) must not be overwritten by
        // the role notice when that page's route is itself refused, and the
        // role notice must not be lost either. The guard hands the store
        // enqueue(), which shows it once the visible notice clears; the guard
        // itself never inspects isVisible.
        notificationState.isVisible = true;
        useStore(makeStore({ organizations: [{ extid: 'on1', current_user_role: 'member' }] }));
        const result = await handleOrgRoleRequirement(
          makeRoute({ path: '/orgs', meta: { requiresOrgRole: 'owner' } })
        );
        expect(result).toEqual({ path: '/dashboard' });
        expect(notificationShow).not.toHaveBeenCalled();
        expect(notificationEnqueue).toHaveBeenCalledTimes(1);
        expect(notificationEnqueue).toHaveBeenCalledWith(
          'web.organizations.owner_required_notice',
          'info',
          'top',
          10000
        );
      });
    });

    describe('single-org route (:extid / :orgid in path)', () => {
      it('allows an admin when admin is required', async () => {
        useStore(makeStore({ getOrganizationByExtid: () => ({ extid: 'on1', current_user_role: 'admin' }) }));
        const result = await handleOrgRoleRequirement(
          makeRoute({ params: { extid: 'on1' }, meta: { requiresOrgRole: 'admin' } })
        );
        expect(result).toBeNull();
      });

      it('redirects a member away from an admin-only route with an admin-required notice', async () => {
        useStore(makeStore({ getOrganizationByExtid: () => ({ extid: 'on1', current_user_role: 'member' }) }));
        const result = await handleOrgRoleRequirement(
          makeRoute({ params: { extid: 'on1' }, meta: { requiresOrgRole: 'admin' } })
        );
        expect(result).toEqual({ path: '/dashboard' });
        expect(notificationEnqueue).toHaveBeenCalledWith(
          'web.organizations.admin_required_notice',
          'info',
          'top',
          10000
        );
      });

      it('redirects an admin away from an owner-only route', async () => {
        useStore(makeStore({ getOrganizationByExtid: () => ({ extid: 'on1', current_user_role: 'admin' }) }));
        const result = await handleOrgRoleRequirement(
          makeRoute({ params: { extid: 'on1' }, meta: { requiresOrgRole: 'owner' } })
        );
        expect(result).toEqual({ path: '/dashboard' });
      });

      it('resolves the org from :orgid even when :extid (the domain id) is also present', async () => {
        // Domain routes are /org/:orgid/domains/:extid — both params exist and
        // :extid is the domain, not the org. The lookup must use :orgid. The
        // mock only knows 'on1', so a wrong key (e.g. the domain id) misses and
        // would fall through to a rejecting fetch → redirect.
        useStore(
          makeStore({
            getOrganizationByExtid: (key: string) =>
              key === 'on1' ? { extid: 'on1', current_user_role: 'owner' } : undefined,
          })
        );
        const result = await handleOrgRoleRequirement(
          makeRoute({ params: { orgid: 'on1', extid: 'dom5' }, meta: { requiresOrgRole: 'admin' } })
        );
        expect(result).toBeNull();
      });

      it('fetches the org when the role is unknown, then allows', async () => {
        const store = makeStore({
          getOrganizationByExtid: () => undefined,
          fetchOrganization: vi.fn(async () => ({ extid: 'on1', current_user_role: 'admin' })),
        });
        useStore(store);
        const result = await handleOrgRoleRequirement(
          makeRoute({ params: { extid: 'on1' }, meta: { requiresOrgRole: 'admin' } })
        );
        expect(store.fetchOrganization).toHaveBeenCalledWith('on1');
        expect(result).toBeNull();
      });

      it('fails closed (redirect) when the org fetch rejects (e.g. non-member 403)', async () => {
        useStore(
          makeStore({
            getOrganizationByExtid: () => undefined,
            fetchOrganization: vi.fn(async () => {
              throw new Error('forbidden');
            }),
          })
        );
        const result = await handleOrgRoleRequirement(
          makeRoute({ params: { extid: 'on1' }, meta: { requiresOrgRole: 'admin' } })
        );
        expect(result).toEqual({ path: '/dashboard' });
        // The fail-closed path says so too: whether the fetch was a 403, a
        // 404, or a network error, the guard never learned a role, so the
        // notice reports unconfirmed access instead of naming the requirement.
        expect(notificationEnqueue).toHaveBeenCalledWith(
          'web.organizations.access_unconfirmed_notice',
          'info',
          'top',
          10000
        );
      });
    });
  });

  describe('colonel requirement guard (handleColonelRequirement, M-10)', () => {
    // Direct unit tests. Non-colonels are hard-navigated out of the admin bundle
    // via window.location.assign('/') (the admin router has no /dashboard or
    // /signin to SPA-redirect to), and the guard returns false to abort the nav.

    const makeRoute = (
      overrides: Partial<RouteLocationNormalized> = {}
    ): RouteLocationNormalized => ({
      meta: {},
      path: '/colonel',
      name: 'AdminOverview',
      query: {},
      params: {},
      hash: '',
      fullPath: '/colonel',
      matched: [],
      redirectedFrom: undefined,
      ...overrides,
    });

    let originalLocation: Location;
    let assignMock: ReturnType<typeof vi.fn>;

    beforeEach(() => {
      originalLocation = window.location;
      assignMock = vi.fn();
      Object.defineProperty(window, 'location', {
        value: { assign: assignMock },
        writable: true,
        configurable: true,
      });
    });

    afterEach(() => {
      Object.defineProperty(window, 'location', {
        value: originalLocation,
        writable: true,
        configurable: true,
      });
    });

    it('allows routes without requiresColonel (no-op on the customer router)', () => {
      const result = handleColonelRequirement(makeRoute({ meta: {} }));
      expect(result).toBeNull();
      expect(assignMock).not.toHaveBeenCalled();
    });

    it('allows a colonel whose role is in force on a requiresColonel route', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ cust: { role: 'colonel' }, colonel_authority: true });

      const result = handleColonelRequirement(makeRoute({ meta: { requiresColonel: true } }));
      expect(result).toBeNull();
      expect(assignMock).not.toHaveBeenCalled();
    });

    // R3-06: the role alone is not the server's verdict. Every colonel
    // endpoint refuses a 'colonel' without colonel_authority, so the guard
    // must not open the admin shell on the role.
    it.each([
      ['the server reports the role as not in force', { colonel_authority: false }],
      ['the server sent no colonel_authority', {}],
    ])('hard-navigates a colonel out when %s', (_case, authority) => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ cust: { role: 'colonel' }, ...authority });

      const result = handleColonelRequirement(makeRoute({ meta: { requiresColonel: true } }));
      expect(assignMock).toHaveBeenCalledWith('/');
      expect(result).toBe(false);
    });

    it('hard-navigates when colonel_authority comes without the colonel role', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ cust: { role: 'customer' }, colonel_authority: true });

      const result = handleColonelRequirement(makeRoute({ meta: { requiresColonel: true } }));
      expect(assignMock).toHaveBeenCalledWith('/');
      expect(result).toBe(false);
    });

    it('hard-navigates a non-colonel out of the admin bundle and aborts the nav', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ cust: { role: 'customer' } });

      const result = handleColonelRequirement(makeRoute({ meta: { requiresColonel: true } }));
      expect(assignMock).toHaveBeenCalledWith('/');
      expect(result).toBe(false);
    });

    it('hard-navigates when no customer is present (fails closed)', () => {
      const bootstrapStore = useBootstrapStore();
      bootstrapStore.$patch({ cust: null });

      const result = handleColonelRequirement(makeRoute({ meta: { requiresColonel: true } }));
      expect(assignMock).toHaveBeenCalledWith('/');
      expect(result).toBe(false);
    });
  });

  // The main guard's locale step, through a real router: which locale each
  // navigation activates, that it is active before the navigation resolves,
  // and what a failed load does to the initial navigation and to a later one.
  describe('navigation locale (main guard, real router)', () => {
    const View = { render: () => null };
    const anonymous = {
      authStatus: 'anonymous',
      isAuthenticated: false,
      isFullyAuthenticated: false,
      awaitingMfa: false,
      refresh: vi.fn(),
    };
    const authenticated = {
      ...anonymous,
      authStatus: 'authenticated',
      isAuthenticated: true,
      isFullyAuthenticated: true,
    };

    let navigationErrors: unknown[];

    function makeRouter(): Router {
      const realRouter = createRouter({
        history: createMemoryHistory(),
        routes: [
          { path: '/', name: 'Home', component: View },
          { path: '/about', name: 'About', component: View },
          { path: '/dashboard', name: 'Dashboard', component: View, meta: { requiresAuth: true } },
          { path: '/signin', name: 'Sign In', component: View, meta: { isAuthRoute: true } },
          { path: '/:pathMatch(.*)*', name: 'NotFound', component: View },
        ],
      });
      setupRouterGuards(realRouter);
      // Registered so vue-router hands a failed navigation's error here
      // instead of printing it.
      realRouter.onError((error) => navigationErrors.push(error));
      return realRouter;
    }

    /** Runs the initial navigation; resolves with the isReady() outcome. */
    async function startAt(realRouter: Router, path: string): Promise<'ready' | Error> {
      realRouter.push(path).catch(() => undefined);
      return realRouter.isReady().then(
        () => 'ready' as const,
        (error: Error) => error
      );
    }

    const signInAs = (auth: typeof anonymous, accountLocale?: string) => {
      vi.mocked(useAuthStore).mockReturnValue(auth as unknown as ReturnType<typeof useAuthStore>);
      useBootstrapStore().$patch({
        cust: accountLocale ? { ...mockCustomer, locale: accountLocale } : null,
      });
    };

    beforeEach(() => {
      navigationErrors = [];
      // The initial navigation: nothing is active yet.
      languageState.currentLocale = null;
      signInAs(anonymous);
    });

    it('activates the preferred locale before the first navigation resolves', async () => {
      languageState.preferred = 'fr';
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/about')).toBe('ready');

      expect(languageState.activations).toEqual(['fr']);
      expect(languageState.currentLocale).toBe('fr');
    });

    // D1: the URL locale wins over the account locale, on a protected route too.
    it('activates the URL locale on a protected route, not the account locale', async () => {
      signInAs(authenticated, 'de');
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/dashboard?locale=bg')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/dashboard');
      expect(languageState.activations).toEqual(['bg']);
    });

    // The redirect to /signin drops the query, so the URL locale has to be
    // applied before it.
    it('activates the URL locale before redirecting an unauthenticated visitor to /signin', async () => {
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/dashboard?locale=bg')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/signin');
      expect(realRouter.currentRoute.value.query).toEqual({ redirect: '/dashboard?locale=bg' });
      expect(languageState.activations).toEqual(['bg']);
    });

    it('activates one locale across a redirect', async () => {
      languageState.preferred = 'fr';
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/dashboard')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/signin');
      expect(languageState.activations).toEqual(['fr']);
    });

    it('keeps the URL locale through the root redirect of a signed-in user', async () => {
      signInAs(authenticated, 'de');
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/?locale=bg')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/dashboard');
      expect(languageState.activations).toEqual(['bg']);
    });

    it('activates the account locale once for a signed-in user sent from / to /dashboard', async () => {
      signInAs(authenticated, 'de');
      // The store ranks the account locale first, so it is also the preferred one.
      languageState.preferred = 'de';
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/dashboard');
      expect(languageState.activations).toEqual(['de']);
    });

    it('passes over an unsupported URL locale', async () => {
      languageState.preferred = 'fr';
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/about?locale=sw')).toBe('ready');

      expect(languageState.activations).toEqual(['fr']);
    });

    // F22: a locale that does not load never blocks the visitor. The guard
    // logs the load error and hands the failure to the store, which keeps or
    // activates the locale shown and records the failure for the notice.
    it('continues the initial navigation in the fallback when the URL locale does not load', async () => {
      const logs = captureAppLogs();
      languageState.failing.add('bg');
      languageState.preferred = 'fr';
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/about?locale=bg')).toBe('ready');

      expect(languageState.recoveries).toEqual(['bg']);
      expect(languageState.currentLocale).toBe('en');
      // The URL decided the navigation's locale: the preferred one is not tried.
      expect(languageState.activations).toEqual(['bg']);
      expect(logs.error).toHaveBeenCalledTimes(1);
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ message: 'messages for bg did not load' })
      );
      expect(navigationErrors).toEqual([]);
    });

    it('continues in the fallback when the preferred locale does not load, through a redirect', async () => {
      const logs = captureAppLogs();
      languageState.failing.add('fr');
      languageState.preferred = 'fr';
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/dashboard')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/signin');
      expect(languageState.activations).toEqual(['fr']);
      expect(languageState.recoveries).toEqual(['fr']);
      expect(logs.error).toHaveBeenCalledTimes(1);
    });

    it('continues in the fallback when the account locale does not load', async () => {
      const logs = captureAppLogs();
      signInAs(authenticated, 'de');
      languageState.failing.add('de');
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/dashboard')).toBe('ready');

      expect(realRouter.currentRoute.value.path).toBe('/dashboard');
      expect(languageState.recoveries).toEqual(['de']);
      expect(logs.error).toHaveBeenCalledTimes(1);
    });

    // Only a locale failure with no fallback left (not even English) blocks.
    it('fails the initial navigation when the fallback cannot be activated either', async () => {
      const logs = captureAppLogs();
      const fallbackError = new Error('messages for en did not load');
      languageState.failing.add('bg');
      languageState.recoveryError = fallbackError;
      const realRouter = makeRouter();

      const outcome = await startAt(realRouter, '/about?locale=bg');

      expect(outcome).toBe(fallbackError);
      expect(navigationErrors).toEqual([fallbackError]);
      // The load error is logged; the fallback's rejects isReady().
      expect(logs.error).toHaveBeenCalledTimes(1);
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ message: 'messages for bg did not load' })
      );
    });

    it('logs a later failure, keeps the active locale and completes the navigation', async () => {
      const logs = captureAppLogs();
      languageState.preferred = 'fr';
      const realRouter = makeRouter();
      expect(await startAt(realRouter, '/about')).toBe('ready');
      languageState.failing.add('bg');

      await realRouter.push('/?locale=bg');

      expect(realRouter.currentRoute.value.fullPath).toBe('/?locale=bg');
      expect(languageState.currentLocale).toBe('fr');
      expect(languageState.activations).toEqual(['fr', 'bg']);
      expect(languageState.recoveries).toEqual(['bg']);
      expect(logs.error).toHaveBeenCalledTimes(1);
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ message: 'messages for bg did not load' })
      );
      expect(navigationErrors).toEqual([]);
    });

    it('logs a failed fallback on a later navigation and completes it', async () => {
      const logs = captureAppLogs();
      const realRouter = makeRouter();
      expect(await startAt(realRouter, '/about')).toBe('ready');
      languageState.failing.add('bg');
      languageState.recoveryError = new Error('recovery failed');

      await realRouter.push('/?locale=bg');

      expect(realRouter.currentRoute.value.fullPath).toBe('/?locale=bg');
      expect(logs.error).toHaveBeenCalledTimes(2);
      expect(logs.error).toHaveBeenLastCalledWith(
        expect.objectContaining({ message: 'recovery failed' })
      );
      expect(navigationErrors).toEqual([]);
    });

    // F23: only the locale may change the course of a navigation.
    it('logs a failed theme parameter on the initial navigation and continues', async () => {
      const logs = captureAppLogs();
      themeState.error = new Error('localStorage is blocked');
      const realRouter = makeRouter();

      expect(await startAt(realRouter, '/about?theme=dark')).toBe('ready');

      expect(logs.error).toHaveBeenCalledTimes(1);
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ message: 'localStorage is blocked' })
      );
      expect(languageState.activations).toEqual(['en']);
      expect(navigationErrors).toEqual([]);
    });

    // A locale the visitor or the account chose is kept for the session; one
    // the app picked for them is not, so a domain locale that changes later in
    // the session still applies.
    it('remembers the URL and account locales, not the preferred one', async () => {
      signInAs(authenticated, 'de');
      const realRouter = makeRouter();
      expect(await startAt(realRouter, '/about')).toBe('ready');
      await realRouter.push('/about?locale=bg');
      await realRouter.push('/dashboard');

      expect(languageState.remembered).toEqual([
        ['en', false], // preferred, on the initial public navigation
        ['bg', undefined], // URL locale: setCurrentLocale's default, true
        ['de', true], // account locale on a protected route
      ]);
    });

    // D2: without a URL locale, a later public navigation changes nothing; a
    // protected one applies the account locale when it differs.
    it('changes nothing on a later public navigation without a URL locale', async () => {
      const realRouter = makeRouter();
      expect(await startAt(realRouter, '/about?locale=bg')).toBe('ready');

      await realRouter.push('/');
      await realRouter.push('/about');

      expect(languageState.activations).toEqual(['bg']);
    });

    it('applies the account locale on a later protected navigation, once', async () => {
      signInAs(authenticated, 'de');
      const realRouter = makeRouter();
      expect(await startAt(realRouter, '/about?locale=bg')).toBe('ready');

      await realRouter.push('/dashboard');
      expect(languageState.activations).toEqual(['bg', 'de']);

      await realRouter.push('/about');
      await realRouter.push('/dashboard');
      expect(languageState.activations).toEqual(['bg', 'de']);
    });

    it('applies a URL locale on a later navigation', async () => {
      const realRouter = makeRouter();
      expect(await startAt(realRouter, '/about')).toBe('ready');

      await realRouter.push('/about?locale=de');

      expect(languageState.activations).toEqual(['en', 'de']);
      expect(languageState.currentLocale).toBe('de');
    });
  });
});

// src/tests/apps/session/views/LinkSso.spec.ts

import { mount, flushPromises, VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { defineComponent, ref } from 'vue';
import { createI18n } from 'vue-i18n';
import type { LinkSsoChallenge } from '@/schemas/api/auth/responses/auth';
import { _resetForTesting, updateBootstrapSnapshot } from '@/services/bootstrap.service';
import type { LinkSsoErrorCode } from '@/shared/composables/useLinkSso';

// Router: controllable route (params.token, query.redirect) + spyable push.
const mockPush = vi.fn();
const mockRoute: { params: Record<string, unknown>; query: Record<string, unknown> } = {
  params: {},
  query: {},
};
vi.mock('vue-router', () => ({
  useRoute: () => mockRoute,
  useRouter: () => ({ push: mockPush }),
}));

// AuthView: render named slots inline so slot content is testable.
vi.mock('@/apps/session/components/AuthView.vue', () => ({
  default: defineComponent({
    name: 'AuthView',
    template: `<div data-testid="auth-view"><slot name="form" /><slot name="footer" /></div>`,
    props: ['heading', 'headingId', 'withSubheading', 'showReturnHome', 'title', 'titleLogo'],
  }),
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon="name" />',
    props: ['collection', 'name', 'class'],
  },
}));

// Auth store: controllable auth state + spyable setAuthenticated.
// ADR-046#auth-completion-caller-contract: ensureAuthenticated / ensureMfaPending gate navigation
// on the RefreshOutcome AND on authStore.authStatus matching the destination. The
// mock returns 'applied' from both entry points and carries an authStatus
// the sibling `describe` blocks flip to 'mfa_pending' for MFA flows.
const mockSetAuthenticated = vi.fn(async () => 'applied');
// The MFA hand-off asks the refresh coordinator for the server's statement
// (#4458); it patches nothing locally.
const mockRefresh = vi.fn(async () => 'applied');
const mockAuthStore: {
  isFullyAuthenticated: boolean;
  authStatus: 'authenticated' | 'mfa_pending' | 'anonymous' | 'checking' | 'unavailable';
  setAuthenticated: typeof mockSetAuthenticated;
  refresh: typeof mockRefresh;
} = {
  isFullyAuthenticated: false,
  authStatus: 'authenticated',
  setAuthenticated: mockSetAuthenticated,
  refresh: mockRefresh,
};
vi.mock('@/shared/stores/authStore', () => ({
  useAuthStore: () => mockAuthStore,
}));

// Composable: controllable reactive state + spies.
const mockState = {
  challenge: ref<LinkSsoChallenge | null>(null),
  isLoading: ref(false),
  error: ref<string | null>(null),
  errorCode: ref<LinkSsoErrorCode>(null),
  fetchChallenge: vi.fn(),
  verifyLink: vi.fn(),
  clearError: vi.fn(),
};
vi.mock('@/shared/composables/useLinkSso', () => ({
  useLinkSso: () => mockState,
}));

import LinkSso from '@/apps/session/views/LinkSso.vue';

// Pass-through i18n (keys render as-is), EXCEPT the prompt is given a real
// interpolating message so the provider label + claimed email are observable in
// the rendered text (the pass-through `missing` handler drops interpolation).
const i18n = createI18n({
  legacy: false,
  locale: 'en',
  missingWarn: false,
  fallbackWarn: false,
  missing: (_: unknown, key: string) => key,
  messages: {
    en: {
      web: {
        link_sso: {
          prompt: 'You signed in with {provider}, matching {email}.',
        },
      },
    } as never,
  },
});

const makeChallenge = (overrides: Partial<LinkSsoChallenge> = {}): LinkSsoChallenge => ({
  provider: 'entra',
  email: 'user@example.com',
  ...overrides,
});

/**
 * LinkSso Component Tests (#3840 Phase 3 — sign-in interstitial)
 *
 * Verifies the password-proof interstitial an unauthenticated SSO sign-in is
 * redirected to when its IdP email matches an existing password account:
 * - fetches the challenge context on mount and names provider + claimed email
 * - collects the EXISTING password and completes sign-in on success
 * - dead-ends on a wrong password: the server spent the token on that attempt
 * - dead-ends (settings pointer) for a missing / expired / spent token and for
 *   a terminal conflict (link_conflict — retry can never succeed)
 * - keeps the form untouched (no clear/refocus) when rate limited — the token
 *   is still live; inviting an immediate retype would re-trip the throttle
 * - cancel routes to /signin carrying the Connected Identities destination
 */
describe('LinkSso', () => {
  let wrapper: VueWrapper;

  const mountComponent = () => mount(LinkSso, { global: { plugins: [i18n] } });

  beforeEach(() => {
    vi.clearAllMocks();
    mockRoute.params = { token: 'challenge-token-123' };
    mockRoute.query = {};
    mockState.challenge.value = null;
    mockState.isLoading.value = false;
    mockState.error.value = null;
    mockState.errorCode.value = null;
    mockState.fetchChallenge.mockResolvedValue(makeChallenge());
    mockState.verifyLink.mockResolvedValue({ success: 'ok' });
    mockAuthStore.isFullyAuthenticated = false;
    // ADR-046#auth-completion-caller-contract: default the coordinator verdict to authenticated.
    // MFA describe blocks below flip this to 'mfa_pending' so ensureMfaPending
    // sees the destination it gates on.
    mockAuthStore.authStatus = 'authenticated';
    mockSetAuthenticated.mockResolvedValue('applied');
    mockRefresh.mockResolvedValue('applied');
  });

  afterEach(() => {
    if (wrapper) wrapper.unmount();
    // Drop any bootstrap seeded by the provider-label regression test so it
    // cannot leak into sibling specs.
    _resetForTesting();
  });

  describe('Mount / challenge fetch', () => {
    it('fetches the challenge with the token from the route path param', async () => {
      wrapper = mountComponent();
      await flushPromises();
      expect(mockState.fetchChallenge).toHaveBeenCalledWith('challenge-token-123');
    });

    it('redirects a fully authenticated user home and does not fetch', async () => {
      mockAuthStore.isFullyAuthenticated = true;
      wrapper = mountComponent();
      await flushPromises();
      expect(mockPush).toHaveBeenCalledWith('/');
      expect(mockState.fetchChallenge).not.toHaveBeenCalled();
    });

    it('dead-ends without fetching when the token is missing', async () => {
      mockRoute.params = {};
      wrapper = mountComponent();
      await flushPromises();
      expect(mockState.fetchChallenge).not.toHaveBeenCalled();
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(true);
    });

    it('dead-ends when the challenge fetch fails (expired / spent token)', async () => {
      mockState.fetchChallenge.mockResolvedValue(null);
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="link-sso-password-input"]').exists()).toBe(false);
    });
  });

  // R7-10. A load that failed without saying why (a dropped connection, a
  // 5xx) says nothing about the token: GET /auth/link-sso/:token only reads
  // it. The panel then offers the load again. A failure that names the token
  // as gone, a missing token and every failure after the password was
  // submitted stay dead ends.
  describe('Retrying a challenge that could not be loaded', () => {
    const RETRY = '[data-testid="link-sso-retry"]';
    const PANEL = '[data-testid="link-sso-unavailable"]';
    const INPUT = '[data-testid="link-sso-password-input"]';

    const failUnclassified = async () => {
      mockState.challenge.value = null;
      mockState.errorCode.value = null;
      mockState.error.value = 'web.link_sso.errors.generic';
      return null;
    };
    const failExpired = async () => {
      mockState.challenge.value = null;
      mockState.errorCode.value = 'invalid_token';
      mockState.error.value = 'web.link_sso.errors.invalid_token';
      return null;
    };
    const succeed = async () => {
      mockState.errorCode.value = null;
      mockState.error.value = null;
      mockState.challenge.value = makeChallenge();
      return mockState.challenge.value;
    };
    const mountAttached = () =>
      mount(LinkSso, { global: { plugins: [i18n] }, attachTo: document.body });

    it('offers the load again after an unclassified failure', async () => {
      mockState.fetchChallenge.mockImplementationOnce(failUnclassified);
      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find(PANEL).exists()).toBe(true);
      expect(wrapper.get(RETRY).text()).toBe('web.link_sso.retry');
      expect(wrapper.get(RETRY).classes()).toContain('cursor-pointer');
      // The way out to sign-in stays.
      expect(wrapper.find('[data-testid="link-sso-unavailable-action"]').exists()).toBe(true);
    });

    it('loads the same token again and shows the form when that works', async () => {
      mockState.fetchChallenge
        .mockImplementationOnce(failUnclassified)
        .mockImplementationOnce(succeed);
      wrapper = mountAttached();
      await flushPromises();

      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(mockState.fetchChallenge).toHaveBeenCalledTimes(2);
      expect(mockState.fetchChallenge).toHaveBeenLastCalledWith('challenge-token-123');
      expect(wrapper.find(PANEL).exists()).toBe(false);
      expect(wrapper.find(INPUT).exists()).toBe(true);
      expect(mockPush).not.toHaveBeenCalled();
      // The button that held focus is gone; the field to fill in takes it.
      expect(document.activeElement).toBe(wrapper.get(INPUT).element);
    });

    it('keeps the offer, and says so again, when the load fails the same way', async () => {
      mockState.fetchChallenge
        .mockImplementationOnce(failUnclassified)
        .mockImplementationOnce(failUnclassified);
      wrapper = mountAttached();
      await flushPromises();

      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(mockState.fetchChallenge).toHaveBeenCalledTimes(2);
      expect(wrapper.find(PANEL).exists()).toBe(true);
      expect(wrapper.find(RETRY).exists()).toBe(true);
      expect(document.activeElement).toBe(wrapper.get('#link-sso-unavailable-title').element);
    });

    it('withdraws the offer when the retry finds the token gone', async () => {
      mockState.fetchChallenge
        .mockImplementationOnce(failUnclassified)
        .mockImplementationOnce(failExpired);
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(wrapper.find(PANEL).exists()).toBe(true);
      expect(wrapper.find(RETRY).exists()).toBe(false);
      expect(wrapper.get('#link-sso-unavailable-title').text()).toBe(
        'web.link_sso.unavailable_title'
      );
    });

    it('shows the loading state, not the panel, while the retry runs', async () => {
      let finish!: () => void;
      mockState.fetchChallenge.mockImplementationOnce(failUnclassified).mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            mockState.isLoading.value = true;
            finish = () => {
              mockState.isLoading.value = false;
              resolve(succeed());
            };
          })
      );
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(wrapper.find(PANEL).exists()).toBe(false);
      expect(wrapper.find('[data-testid="link-sso-loading"]').exists()).toBe(true);

      finish();
      await flushPromises();
      expect(wrapper.find(INPUT).exists()).toBe(true);
    });

    it('offers no retry for a token the server reports gone', async () => {
      mockState.fetchChallenge.mockImplementationOnce(failExpired);
      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find(PANEL).exists()).toBe(true);
      expect(wrapper.find(RETRY).exists()).toBe(false);
    });

    it('offers no retry when the link carries no token', async () => {
      mockRoute.params = {};
      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find(PANEL).exists()).toBe(true);
      expect(wrapper.find(RETRY).exists()).toBe(false);
    });

    it('offers no retry once the password was submitted', async () => {
      // The link went through and spent the token; only the session check
      // failed. Loading the challenge again could only report it gone.
      mockState.fetchChallenge.mockImplementationOnce(succeed);
      mockSetAuthenticated.mockResolvedValue('failed');
      mockRefresh.mockResolvedValue('failed');
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.get(INPUT).setValue('pw');
      await wrapper.find('form').trigger('submit');
      await vi.waitFor(() => expect(wrapper.find(PANEL).exists()).toBe(true), { timeout: 3000 });

      expect(mockState.errorCode.value).toBeNull();
      expect(wrapper.find(RETRY).exists()).toBe(false);
    });
  });

  describe('Challenge display', () => {
    beforeEach(() => {
      mockState.challenge.value = makeChallenge();
    });

    it('names the provider (friendly label) and the claimed email', async () => {
      wrapper = mountComponent();
      await flushPromises();
      const prompt = wrapper.find('[data-testid="link-sso-prompt"]');
      expect(prompt.exists()).toBe(true);
      // i18n is pass-through; interpolated params are substituted into the key text.
      expect(prompt.text()).toContain('Microsoft Entra');
      expect(prompt.text()).toContain('user@example.com');
    });

    it('renders the password form', async () => {
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.find('[data-testid="link-sso-password-input"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="link-sso-submit"]').exists()).toBe(true);
    });

    it('falls back to a capitalized provider name for unknown providers', async () => {
      mockState.challenge.value = makeChallenge({ provider: 'okta' });
      wrapper = mountComponent();
      await flushPromises();
      expect(wrapper.find('[data-testid="link-sso-prompt"]').text()).toContain('Okta');
    });

    /**
     * Regression guard: the prompt must stay canonical even when bootstrap DOES
     * carry providers. Every stock deployment ships a generic display_name
     * ('SSO' for oidc, 'Microsoft' for entra — lib/onetime/auth_config.rb's
     * `sso_display_name || 'SSO'` default), so a display_name-first label helper
     * renders "You signed in with SSO" in production while the default empty
     * bootstrap keeps the other assertions green.
     */
    it('ignores the generic bootstrap display_name and names the provider canonically', async () => {
      updateBootstrapSnapshot({
        features: {
          sso: {
            enabled: true,
            providers: [
              { route_name: 'entra', display_name: 'Microsoft' },
              { route_name: 'oidc', display_name: 'SSO' },
            ],
          },
        },
      } as unknown as Parameters<typeof updateBootstrapSnapshot>[0]);

      mockState.challenge.value = makeChallenge({ provider: 'entra' });
      wrapper = mountComponent();
      await flushPromises();

      const prompt = wrapper.find('[data-testid="link-sso-prompt"]').text();
      expect(prompt).toContain('Microsoft Entra');
      expect(prompt).not.toContain('with Microsoft,');
    });
  });

  describe('Verify success', () => {
    beforeEach(() => {
      mockState.challenge.value = makeChallenge();
    });

    it('completes sign-in and navigates to the dashboard by default', async () => {
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('correct horse');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockState.verifyLink).toHaveBeenCalledWith('challenge-token-123', 'correct horse');
      expect(mockSetAuthenticated).toHaveBeenCalledWith(true);
      expect(mockPush).toHaveBeenCalledWith('/');
    });

    it('prefers the redirect target returned by the backend when it is internal', async () => {
      mockState.verifyLink.mockResolvedValue({ success: 'ok', redirect: '/dashboard' });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockPush).toHaveBeenCalledWith('/dashboard');
    });

    it('falls back to the ?redirect query param when the response carries none', async () => {
      mockRoute.query = { redirect: '/account/settings' };
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockPush).toHaveBeenCalledWith('/account/settings');
    });

    it('ignores an external redirect target from the backend', async () => {
      mockState.verifyLink.mockResolvedValue({ success: 'ok', redirect: 'https://evil.example/' });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockPush).toHaveBeenCalledWith('/');
    });

    it('does not submit an empty password', async () => {
      wrapper = mountComponent();
      await flushPromises();
      await wrapper.find('form').trigger('submit');
      await flushPromises();
      expect(mockState.verifyLink).not.toHaveBeenCalled();
    });
  });

  describe('Verify success — MFA required', () => {
    beforeEach(() => {
      mockState.challenge.value = makeChallenge();
      // ADR-046#auth-completion-caller-contract: ensureMfaPending only navigates when authStatus is
      // 'mfa_pending' after the refresh coordinator lands.
      mockAuthStore.authStatus = 'mfa_pending';
    });

    it('does NOT mark fully authenticated and hands off to /mfa-verify', async () => {
      // MFA account: password proven but a second factor is still required.
      mockState.verifyLink.mockResolvedValue({ success: 'ok', mfa_required: true });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('correct pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      // Not fully authenticated — the OTP challenge is not skipped.
      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      // Marked awaiting MFA so the route guard permits /mfa-verify (mirrors Login).
      expect(mockRefresh).toHaveBeenCalledWith({ kind: 'auth-mutation', reason: 'login' });
      // The /mfa-verify guard admits `mfa_pending` only: ask first, then go.
      expect(mockRefresh.mock.invocationCallOrder[0]).toBeLessThan(
        mockPush.mock.invocationCallOrder[0]
      );
      expect(mockPush).toHaveBeenCalledWith({ path: '/mfa-verify', query: undefined });
    });

    it('preserves the ?redirect query when handing off to /mfa-verify', async () => {
      mockRoute.query = { redirect: '/account/settings' };
      mockState.verifyLink.mockResolvedValue({ success: 'ok', mfa_required: true });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockPush).toHaveBeenCalledWith({
        path: '/mfa-verify',
        query: { redirect: '/account/settings' },
      });
    });
  });

  describe('Verify failure', () => {
    beforeEach(() => {
      mockState.challenge.value = makeChallenge();
    });

    // R7-02: POST /auth/link-sso deletes the challenge token before it checks
    // the password, so the token is gone after a wrong password. A second
    // submit from this page can only come back as link_expired.
    it('dead-ends on a wrong password instead of offering another try', async () => {
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = 'invalid_password';
        mockState.error.value = 'web.link_sso.errors.invalid_password';
        return null;
      });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('wrong');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockState.verifyLink).toHaveBeenCalledTimes(1);
      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      expect(mockPush).not.toHaveBeenCalled();
      // No form left to submit the spent token with.
      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.find('[data-testid="link-sso-password-input"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="link-sso-cancel"]').exists()).toBe(false);
      // The panel names the reason and offers the way to start over.
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(true);
      expect(wrapper.get('#link-sso-unavailable-title').text()).toBe('web.COMMON.error');
      expect(wrapper.get('#link-sso-unavailable-message').text()).toBe(
        'web.link_sso.errors.invalid_password'
      );

      await wrapper.get('[data-testid="link-sso-unavailable-action"]').trigger('click');
      expect(mockPush).toHaveBeenCalledWith({
        path: '/signin',
        query: {
          auth_error: 'link_sso_failed',
          redirect: '/account/settings/security/connections',
        },
      });
    });

    it('shows a generic failure without treating the password as invalid', async () => {
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = null;
        mockState.error.value = 'web.link_sso.errors.generic';
        return null;
      });
      wrapper = mountComponent();
      await flushPromises();

      const input = wrapper.get<HTMLInputElement>('[data-testid="link-sso-password-input"]');
      await input.setValue('typed pw');
      const focus = vi.spyOn(input.element, 'focus');
      await wrapper.get('form').trigger('submit');
      await flushPromises();

      expect(wrapper.get('[data-testid="link-sso-error"]').text()).toBe(
        'web.link_sso.errors.generic'
      );
      expect(input.element.value).toBe('typed pw');
      expect(input.attributes('aria-invalid')).toBeUndefined();
      expect(focus).not.toHaveBeenCalled();
      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      expect(mockPush).not.toHaveBeenCalled();
    });

    it('dead-ends to the settings pointer when the token expired mid-flow', async () => {
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = 'invalid_token';
        mockState.error.value = 'web.link_sso.errors.invalid_token';
        return null;
      });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(true);
      expect(wrapper.get('#link-sso-unavailable-title').text()).toBe(
        'web.link_sso.unavailable_title'
      );
    });

    // #3889: link_conflict (account re-emailed since mint, or identity bound to
    // another account) is unrecoverable by retry. It must dead-end like a spent
    // token — never re-offer the password form as if the password were wrong.
    it('dead-ends with the specific reason on a terminal conflict (link_conflict)', async () => {
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = 'link_conflict';
        mockState.error.value = 'web.link_sso.errors.link_conflict';
        return null;
      });
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="link-sso-password-input"]').exists()).toBe(false);
      // The panel names the actual reason, not the generic expired copy.
      expect(wrapper.get('#link-sso-unavailable-title').text()).toBe('web.COMMON.error');
      expect(wrapper.find('#link-sso-unavailable-message').text()).toBe(
        'web.link_sso.errors.link_conflict'
      );
    });

    // #3889: link_rate_limited fires BEFORE the token is consumed, so the
    // challenge is still live — but clearing + refocusing the password invites
    // an immediate retype that re-trips the throttle. Keep the form (with the
    // typed password) and surface the "wait" copy inline.
    it('keeps the form without clearing the password when rate limited', async () => {
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = 'link_rate_limited';
        mockState.error.value = 'web.link_sso.errors.link_rate_limited';
        return null;
      });
      wrapper = mountComponent();
      await flushPromises();

      const input = wrapper.find<HTMLInputElement>('[data-testid="link-sso-password-input"]');
      await input.setValue('correct horse');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      expect(mockPush).not.toHaveBeenCalled();
      // Not a dead-end: still on the form, error inline, password preserved.
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="link-sso-error"]').text()).toBe(
        'web.link_sso.errors.link_rate_limited'
      );
      expect(input.element.value).toBe('correct horse');
      expect(input.attributes('aria-invalid')).toBeUndefined();
    });

    // invalid_request (400) means the submit was malformed — not a password
    // verdict. The view's guards should make it unreachable, but if the backend
    // disagrees the form must not clear/refocus as if the password were wrong.
    it('keeps the form without clearing the password on invalid_request', async () => {
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = 'invalid_request';
        mockState.error.value = 'web.link_sso.errors.invalid_request';
        return null;
      });
      wrapper = mountComponent();
      await flushPromises();

      const input = wrapper.find<HTMLInputElement>('[data-testid="link-sso-password-input"]');
      await input.setValue('typed pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      expect(mockSetAuthenticated).not.toHaveBeenCalled();
      expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="link-sso-error"]').text()).toBe(
        'web.link_sso.errors.invalid_request'
      );
      expect(input.element.value).toBe('typed pw');
      expect(input.attributes('aria-invalid')).toBeUndefined();
    });
  });

  describe('Cancel / dead-end navigation', () => {
    it('cancel routes to /signin carrying the connections destination + pointer', async () => {
      mockState.challenge.value = makeChallenge();
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-cancel"]').trigger('click');

      expect(mockPush).toHaveBeenCalledWith({
        path: '/signin',
        query: {
          auth_error: 'link_sso_failed',
          redirect: '/account/settings/security/connections',
        },
      });
    });

    it('the dead-end panel action routes to /signin with the same pointer', async () => {
      mockState.fetchChallenge.mockResolvedValue(null);
      wrapper = mountComponent();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-unavailable-action"]').trigger('click');

      expect(mockPush).toHaveBeenCalledWith({
        path: '/signin',
        query: {
          auth_error: 'link_sso_failed',
          redirect: '/account/settings/security/connections',
        },
      });
    });
  });

  describe('Accessibility', () => {
    // Focus assertions need a real document connection.
    const mountAttached = () =>
      mount(LinkSso, { global: { plugins: [i18n] }, attachTo: document.body });

    it('moves focus to the dead-end panel heading when the token expires mid-flow', async () => {
      mockState.challenge.value = makeChallenge();
      mockState.verifyLink.mockImplementation(async () => {
        mockState.errorCode.value = 'invalid_token';
        mockState.error.value = 'web.link_sso.errors.invalid_token';
        return null;
      });
      wrapper = mountAttached();
      await flushPromises();

      await wrapper.find('[data-testid="link-sso-password-input"]').setValue('pw');
      await wrapper.find('form').trigger('submit');
      await flushPromises();

      // The form that held focus is unmounted; without this, focus falls to
      // <body> and the refusal is never announced.
      const heading = wrapper.find('#link-sso-unavailable-title');
      expect(heading.exists()).toBe(true);
      expect(document.activeElement).toBe(heading.element);
    });

    it('keeps a single live region mounted so status changes are announced', async () => {
      mockState.challenge.value = makeChallenge();
      wrapper = mountComponent();
      await flushPromises();

      // Present (and empty) BEFORE the status changes — a region inserted with
      // its text already in place is not reliably announced.
      const region = wrapper.find('[data-testid="link-sso-status"]');
      expect(region.exists()).toBe(true);
      expect(region.attributes('aria-live')).toBe('polite');
      expect(region.text()).toBe('');

      mockState.isLoading.value = true;
      await wrapper.vm.$nextTick();

      expect(wrapper.find('[data-testid="link-sso-status"]').text()).toBe(
        'web.COMMON.form_processing'
      );
    });

    it('gives every action a pointer cursor (Tailwind v4 drops the button default)', async () => {
      mockState.challenge.value = makeChallenge();
      wrapper = mountComponent();
      await flushPromises();

      for (const testid of ['link-sso-submit', 'link-sso-cancel']) {
        expect(wrapper.find(`[data-testid="${testid}"]`).classes()).toContain('cursor-pointer');
      }

      wrapper.unmount();
      mockState.challenge.value = null;
      mockState.fetchChallenge.mockResolvedValue(null);
      wrapper = mountComponent();
      await flushPromises();

      expect(wrapper.find('[data-testid="link-sso-unavailable-action"]').classes()).toContain(
        'cursor-pointer'
      );
    });
  });
});

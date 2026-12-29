// src/tests/apps/session/components/AuthMethodSelector.spec.ts

import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { mount, VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { computed, defineComponent, ref } from 'vue';

// Mock vue-router
vi.mock('vue-router', () => ({
  useRoute: vi.fn(() => ({ path: '/signin', query: {}, params: {} })),
  useRouter: vi.fn(() => ({ push: vi.fn(), replace: vi.fn() })),
  RouterLink: {
    name: 'RouterLink',
    template: '<a :href="to"><slot /></a>',
    props: ['to'],
  },
}));

// Mock feature flags
const mockFeatures = {
  magicLinksEnabled: ref(false),
  webauthnEnabled: ref(false),
  ssoEnabled: ref(false),
  ssoOnlyMode: ref(false),
};

// Mock providers list for getSsoProviders()
const mockProviders = ref<Array<{ route_name: string; display_name: string }>>([]);

// Mock enforce_sso_only flag from domain SSO config
const mockEnforceSsoOnly = ref(false);

// Mock single-method restriction (features.restrict_to)
const mockRestrictTo = ref<'password' | 'email_auth' | 'webauthn' | 'sso' | null>(null);
const mockEffectiveRestrictTo = ref<
  | {
      state: 'unrestricted' | 'restricted' | 'unavailable';
      restrict_to: 'password' | 'email_auth' | 'webauthn' | 'sso' | null;
      source: 'domain' | 'global' | 'conflict';
    }
  | undefined
>(undefined);

vi.mock('@/services/bootstrap.service', () => ({
  getBootstrapValue: (key: string) =>
    key === 'features' ? { effective_restrict_to: mockEffectiveRestrictTo.value } : undefined,
}));

vi.mock('@/utils/features', () => ({
  isMagicLinksEnabled: () => mockFeatures.magicLinksEnabled.value,
  isWebAuthnEnabled: () => mockFeatures.webauthnEnabled.value,
  isSsoEnabled: () => mockFeatures.ssoEnabled.value,
  isSsoOnlyMode: () => mockFeatures.ssoOnlyMode.value,
  getSsoProviders: () => mockProviders.value,
  isSsoEnforcedForDomain: () => mockEnforceSsoOnly.value,
  getRestrictTo: () => mockRestrictTo.value,
}));

// Mock useProductIdentity store — the component uses storeToRefs(useProductIdentity()),
// so isCustom must be a ref for storeToRefs to extract it properly.
const mockIsCustomRef = ref(false);

vi.mock('@/shared/stores/identityStore', () => ({
  useProductIdentity: () => ({
    isCustom: mockIsCustomRef,
  }),
}));

// Mock child components
vi.mock('@/apps/session/components/PasswordlessFirstSignIn.vue', () => ({
  default: {
    name: 'PasswordlessFirstSignIn',
    props: ['locale', 'magicLinksEnabled', 'webauthnEnabled', 'passwordEnabled', 'initialMode'],
    emits: ['mode-change', 'link-sent'],
    template:
      '<div class="mock-passwordless-signin" data-testid="passwordless-signin"><slot /></div>',
  },
}));

vi.mock('@/apps/session/components/SignInForm.vue', () => ({
  default: {
    name: 'SignInForm',
    props: ['locale'],
    template: '<div class="mock-signin-form" data-testid="signin-form"><slot /></div>',
  },
}));

vi.mock('@/apps/session/components/SsoButton.vue', () => ({
  default: {
    name: 'SsoButton',
    template: '<button class="mock-sso-button" data-testid="sso-button">Sign in with SSO</button>',
  },
}));

const i18n = createTestI18n();

/**
 * AuthMethodSelector Component Tests
 *
 * Tests the auth method selector that:
 * - Shows passwordless-first UI when any passwordless method is enabled
 * - Shows password-only form when no passwordless methods enabled
 * - Conditionally renders SSO section when SSO is enabled
 * - Displays proper divider text between methods
 * - Emits mode changes to parent component
 * - Supports SSO-only mode where only SSO buttons are shown
 */
describe('AuthMethodSelector', () => {
  let wrapper: VueWrapper;

  // AuthMethodSelector stub representing the component interface
  const AuthMethodSelectorStub = defineComponent({
    name: 'AuthMethodSelector',
    props: {
      locale: { type: String, default: 'en' },
    },
    emits: ['mode-change'],
    setup(props, { emit }) {
      const magicLinksEnabled = mockFeatures.magicLinksEnabled.value;
      const webauthnEnabled = mockFeatures.webauthnEnabled.value;
      const ssoEnabled = mockFeatures.ssoEnabled.value;
      const ssoOnly = mockFeatures.ssoOnlyMode.value;

      const ssoProviders = computed(() => mockProviders.value);
      const showSsoOnly = computed(() => ssoOnly && ssoEnabled && ssoProviders.value.length > 0);
      const hasPasswordlessMethods = computed(() => magicLinksEnabled || webauthnEnabled);

      type AuthMode = 'passwordless' | 'passkey' | 'password';
      const currentMode = ref<AuthMode>('passwordless');

      const handleModeChange = (mode: AuthMode) => {
        currentMode.value = mode;
        emit('mode-change', mode);
      };

      return {
        magicLinksEnabled,
        webauthnEnabled,
        ssoEnabled,
        ssoOnly,
        ssoProviders,
        showSsoOnly,
        hasPasswordlessMethods,
        currentMode,
        handleModeChange,
      };
    },
    template: `
      <div class="space-y-6">
        <!-- SSO-only mode -->
        <template v-if="showSsoOnly">
          <div class="space-y-3">
            <button
              v-for="provider in ssoProviders"
              :key="provider.route_name"
              class="mock-sso-button"
              data-testid="sso-button">
              Sign in with {{ provider.display_name }}
            </button>
          </div>
        </template>

        <!-- Standard auth mode -->
        <template v-else>
          <!-- Passwordless-first mode when any passwordless method is enabled -->
          <div
            v-if="hasPasswordlessMethods"
            class="mock-passwordless-signin"
            data-testid="passwordless-signin"
            @mode-change="handleModeChange">
            Passwordless Sign In
          </div>

          <!-- Password-only mode when no passwordless methods enabled -->
          <div
            v-else
            class="mock-signin-form"
            data-testid="signin-form">
            Password Sign In Form
          </div>

          <!-- SSO section when SSO is enabled -->
          <template v-if="ssoEnabled">
            <!-- Divider -->
            <div class="sso-divider relative">
              <div class="absolute inset-0 flex items-center" aria-hidden="true">
                <div class="w-full border-t border-gray-300 dark:border-gray-600"></div>
              </div>
              <div class="relative flex justify-center text-sm">
                <span class="divider-text bg-white px-2 text-gray-500 dark:bg-gray-800 dark:text-gray-400">
                  Or continue with
                </span>
              </div>
            </div>

            <!-- SSO Button -->
            <button class="mock-sso-button" data-testid="sso-button">Sign in with SSO</button>
          </template>
        </template>
      </div>
    `,
  });

  beforeEach(() => {
    vi.clearAllMocks();
    // Reset feature flags
    mockFeatures.magicLinksEnabled.value = false;
    mockFeatures.webauthnEnabled.value = false;
    mockFeatures.ssoEnabled.value = false;
    mockFeatures.ssoOnlyMode.value = false;
    mockProviders.value = [];
    mockIsCustomRef.value = false;
    mockEnforceSsoOnly.value = false;
    mockRestrictTo.value = null;
    mockEffectiveRestrictTo.value = undefined;
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
  });

  const mountComponent = (props: Record<string, unknown> = {}) =>
    mount(AuthMethodSelectorStub, {
      props,
      global: {
        plugins: [
          i18n,
          createTestingPinia({
            createSpy: vi.fn,
          }),
        ],
      },
    });

  describe('Basic Rendering', () => {
    it('renders the component container', () => {
      wrapper = mountComponent();

      expect(wrapper.find('.space-y-6').exists()).toBe(true);
    });

    it('accepts locale prop', () => {
      wrapper = mountComponent({ locale: 'fr' });

      // Component should render without errors
      expect(wrapper.exists()).toBe(true);
    });
  });

  describe('Password-Only Mode (No Passwordless Methods)', () => {
    it('shows SignInForm when no passwordless methods enabled', () => {
      mockFeatures.magicLinksEnabled.value = false;
      mockFeatures.webauthnEnabled.value = false;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
    });

    it('does not show passwordless UI when both methods are disabled', () => {
      mockFeatures.magicLinksEnabled.value = false;
      mockFeatures.webauthnEnabled.value = false;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
    });
  });

  describe('Passwordless-First Mode', () => {
    it('shows PasswordlessFirstSignIn when magic links enabled', () => {
      mockFeatures.magicLinksEnabled.value = true;
      mockFeatures.webauthnEnabled.value = false;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });

    it('shows PasswordlessFirstSignIn when WebAuthn enabled', () => {
      mockFeatures.magicLinksEnabled.value = false;
      mockFeatures.webauthnEnabled.value = true;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });

    it('shows PasswordlessFirstSignIn when both passwordless methods enabled', () => {
      mockFeatures.magicLinksEnabled.value = true;
      mockFeatures.webauthnEnabled.value = true;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });
  });

  describe('SSO Section (SSO Enabled)', () => {
    it('shows SSO button when SSO is enabled', () => {
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
    });

    it('hides SSO button when SSO is disabled', () => {
      mockFeatures.ssoEnabled.value = false;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
    });

    it('shows divider when SSO is enabled', () => {
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      const divider = wrapper.find('.sso-divider');
      expect(divider.exists()).toBe(true);
    });

    it('hides divider when SSO is disabled', () => {
      mockFeatures.ssoEnabled.value = false;

      wrapper = mountComponent();

      expect(wrapper.find('.sso-divider').exists()).toBe(false);
    });

    it('displays correct divider text', () => {
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      const dividerText = wrapper.find('.divider-text');
      expect(dividerText.exists()).toBe(true);
      expect(dividerText.text()).toBe('Or continue with');
    });

    it('divider has proper accessibility (decorative line hidden)', () => {
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      const decorativeLine = wrapper.find('.sso-divider [aria-hidden="true"]');
      expect(decorativeLine.exists()).toBe(true);
    });
  });

  describe('SSO with Different Auth Modes', () => {
    it('shows SSO alongside password-only form', () => {
      mockFeatures.magicLinksEnabled.value = false;
      mockFeatures.webauthnEnabled.value = false;
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
    });

    it('shows SSO alongside passwordless UI', () => {
      mockFeatures.magicLinksEnabled.value = true;
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
    });

    it('shows all three options when everything enabled', () => {
      mockFeatures.magicLinksEnabled.value = true;
      mockFeatures.webauthnEnabled.value = true;
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('.sso-divider').exists()).toBe(true);
    });
  });

  describe('SSO-Only Mode', () => {
    it('shows only SSO buttons when sso_only and sso are both active with providers', () => {
      mockFeatures.ssoEnabled.value = true;
      mockFeatures.ssoOnlyMode.value = true;
      mockProviders.value = [{ route_name: 'entra', display_name: 'Microsoft' }];

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
      expect(wrapper.find('.sso-divider').exists()).toBe(false);
    });

    it('renders multiple SSO buttons in sso-only mode', () => {
      mockFeatures.ssoEnabled.value = true;
      mockFeatures.ssoOnlyMode.value = true;
      mockProviders.value = [
        { route_name: 'entra', display_name: 'Microsoft' },
        { route_name: 'google', display_name: 'Google' },
      ];

      wrapper = mountComponent();

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(2);
    });

    it('falls through to default when sso_only is true but sso is disabled', () => {
      mockFeatures.ssoEnabled.value = false;
      mockFeatures.ssoOnlyMode.value = true;

      wrapper = mountComponent();

      // Should show the default password form since SSO is not enabled
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
    });

    it('falls through to default when sso_only is true but no providers configured', () => {
      mockFeatures.ssoEnabled.value = true;
      mockFeatures.ssoOnlyMode.value = true;
      mockProviders.value = [];

      wrapper = mountComponent();

      // Should show the default form since there are no providers
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
    });

    it('does not show divider in sso-only mode', () => {
      mockFeatures.ssoEnabled.value = true;
      mockFeatures.ssoOnlyMode.value = true;
      mockProviders.value = [{ route_name: 'entra', display_name: 'Microsoft' }];

      wrapper = mountComponent();

      expect(wrapper.find('.sso-divider').exists()).toBe(false);
    });

    it('shows passwordless alongside SSO when sso_only is false', () => {
      mockFeatures.magicLinksEnabled.value = true;
      mockFeatures.ssoEnabled.value = true;
      mockFeatures.ssoOnlyMode.value = false;
      mockProviders.value = [{ route_name: 'entra', display_name: 'Microsoft' }];

      wrapper = mountComponent();

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
    });
  });

  describe('Mode Change Events', () => {
    it('has handleModeChange method defined', () => {
      mockFeatures.magicLinksEnabled.value = true;
      wrapper = mountComponent();

      // The stub exposes handleModeChange which emits mode-change
      const vm = wrapper.vm as unknown as { handleModeChange: (mode: string) => void };
      expect(vm.handleModeChange).toBeDefined();
    });

    it('emits mode-change when handleModeChange is called', async () => {
      mockFeatures.magicLinksEnabled.value = true;
      wrapper = mountComponent();

      // Directly call the handler to verify emit works
      const vm = wrapper.vm as unknown as { handleModeChange: (mode: string) => void };
      vm.handleModeChange('password');
      await wrapper.vm.$nextTick();

      const emitted = wrapper.emitted('mode-change');
      expect(emitted).toBeTruthy();
      expect(emitted![0]).toEqual(['password']);
    });

    it('passes correct mode in event payload for passkey', async () => {
      mockFeatures.magicLinksEnabled.value = true;
      wrapper = mountComponent();

      const vm = wrapper.vm as unknown as { handleModeChange: (mode: string) => void };
      vm.handleModeChange('passkey');
      await wrapper.vm.$nextTick();

      const emitted = wrapper.emitted('mode-change');
      expect(emitted).toBeTruthy();
      expect(emitted![0]).toEqual(['passkey']);
    });
  });

  describe('Dark Mode Styling', () => {
    it('divider has dark mode classes', () => {
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      const borderLine = wrapper.find('.sso-divider .border-gray-300');
      expect(borderLine.exists()).toBe(true);
      expect(borderLine.classes()).toContain('dark:border-gray-600');
    });

    it('divider text has dark mode classes', () => {
      mockFeatures.ssoEnabled.value = true;

      wrapper = mountComponent();

      const dividerText = wrapper.find('.divider-text');
      expect(dividerText.classes()).toContain('dark:bg-gray-800');
      expect(dividerText.classes()).toContain('dark:text-gray-400');
    });
  });

  describe('Multi-Provider SSO Rendering', () => {
    /**
     * Tests that use the REAL AuthMethodSelector component (not the stub)
     * to verify multi-provider rendering with v-for over ssoProviders.
     */

    // Mount the real component with mocked providers for multi-provider tests
    const mountRealComponent = async (
      bootstrapFeatures: Record<string, unknown>,
      featureFlags: { magic?: boolean; webauthn?: boolean; sso?: boolean; ssoOnly?: boolean } = {}
    ) => {
      mockFeatures.magicLinksEnabled.value = featureFlags.magic ?? false;
      mockFeatures.webauthnEnabled.value = featureFlags.webauthn ?? false;
      mockFeatures.ssoEnabled.value = featureFlags.sso ?? true;
      mockFeatures.ssoOnlyMode.value = featureFlags.ssoOnly ?? false;

      // Set mock providers from the bootstrap features (mirrors getSsoProviders logic)
      const sso = bootstrapFeatures.sso as Record<string, unknown> | undefined;
      if (sso && sso.enabled && Array.isArray(sso.providers)) {
        mockProviders.value = sso.providers as Array<{ route_name: string; display_name: string }>;
      } else {
        mockProviders.value = [];
      }

      // Use dynamic import for the real component
      const { default: AuthMethodSelector } =
        await import('@/apps/session/components/AuthMethodSelector.vue');

      const pinia = createTestingPinia({
        createSpy: vi.fn,
      });

      const w = mount(AuthMethodSelector, {
        props: { locale: 'en' },
        global: {
          plugins: [i18n, pinia],
        },
      });

      // Allow computed properties to update
      await w.vm.$nextTick();
      return w;
    };

    it.each(['inline', 'panel'])('forwards the %s link confirmation to Login', async (layout) => {
      wrapper = await mountRealComponent({}, { magic: true });
      wrapper.getComponent({ name: 'PasswordlessFirstSignIn' }).vm.$emit('link-sent', layout);
      expect(wrapper.emitted('link-sent')).toEqual([[layout]]);
    });

    it('renders one SsoButton per provider when multiple providers configured', async () => {
      wrapper = await mountRealComponent({
        sso: {
          enabled: true,
          providers: [
            { route_name: 'entra', display_name: 'Microsoft' },
            { route_name: 'google', display_name: 'Google' },
            { route_name: 'github', display_name: 'GitHub' },
          ],
        },
      });

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(3);
    });

    it('renders single SsoButton for single provider', async () => {
      wrapper = await mountRealComponent({
        sso: {
          enabled: true,
          providers: [{ route_name: 'oidc', display_name: 'Okta' }],
        },
      });

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(1);
    });

    it('renders no SsoButtons when providers array is empty', async () => {
      wrapper = await mountRealComponent({
        sso: {
          enabled: true,
          providers: [],
        },
      });

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(0);
    });

    it('renders no SsoButtons when providers array absent (no legacy fallback)', async () => {
      wrapper = await mountRealComponent({
        sso: {
          enabled: true,
          route_name: 'oidc',
          display_name: 'Corporate SSO',
        },
      });

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(0);
    });

    it('shows divider and SSO section when SSO enabled with providers', async () => {
      wrapper = await mountRealComponent({
        sso: {
          enabled: true,
          providers: [
            { route_name: 'entra', display_name: 'Microsoft' },
            { route_name: 'google', display_name: 'Google' },
          ],
        },
      });

      expect(wrapper.text()).toContain('web.login.or_continue_with');
      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(2);
    });

    it('renders only SSO buttons in sso-only mode with real component', async () => {
      wrapper = await mountRealComponent(
        {
          sso: {
            enabled: true,
            providers: [
              { route_name: 'entra', display_name: 'Microsoft' },
              { route_name: 'google', display_name: 'Google' },
            ],
          },
        },
        { sso: true, ssoOnly: true }
      );

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(2);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
    });
  });

  describe('Feature Flag Combinations', () => {
    const testCases = [
      {
        name: 'all disabled',
        flags: { magic: false, webauthn: false, sso: false },
        expected: { passwordless: false, password: true, sso: false },
      },
      {
        name: 'only magic links',
        flags: { magic: true, webauthn: false, sso: false },
        expected: { passwordless: true, password: false, sso: false },
      },
      {
        name: 'only webauthn',
        flags: { magic: false, webauthn: true, sso: false },
        expected: { passwordless: true, password: false, sso: false },
      },
      {
        name: 'only sso',
        flags: { magic: false, webauthn: false, sso: true },
        expected: { passwordless: false, password: true, sso: true },
      },
      {
        name: 'magic + webauthn',
        flags: { magic: true, webauthn: true, sso: false },
        expected: { passwordless: true, password: false, sso: false },
      },
      {
        name: 'magic + sso',
        flags: { magic: true, webauthn: false, sso: true },
        expected: { passwordless: true, password: false, sso: true },
      },
      {
        name: 'webauthn + sso',
        flags: { magic: false, webauthn: true, sso: true },
        expected: { passwordless: true, password: false, sso: true },
      },
      {
        name: 'all enabled',
        flags: { magic: true, webauthn: true, sso: true },
        expected: { passwordless: true, password: false, sso: true },
      },
    ];

    testCases.forEach(({ name, flags, expected }) => {
      it(`correctly renders with ${name}`, () => {
        mockFeatures.magicLinksEnabled.value = flags.magic;
        mockFeatures.webauthnEnabled.value = flags.webauthn;
        mockFeatures.ssoEnabled.value = flags.sso;

        wrapper = mountComponent();

        expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(
          expected.passwordless
        );
        expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(expected.password);
        expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(expected.sso);
      });
    });
  });

  describe('Custom Domain Authentication with enforce_sso_only (#3057)', () => {
    /**
     * Tests for custom domain authentication behavior using the REAL component.
     *
     * Custom domains now use the `enforce_sso_only` flag to control whether
     * SSO is required. This fixes the previous behavior where custom domains
     * always enforced SSO-only auth regardless of admin preference.
     *
     * Behavior with enforce_sso_only:
     * - enforce_sso_only=true + providers: show SSO-only section
     * - enforce_sso_only=true + no providers: show "SSO required" message
     * - enforce_sso_only=false + providers: show password form + SSO buttons
     * - enforce_sso_only=false + no providers: show password form only
     *
     * The stub does not replicate isCustom logic, so these tests use the
     * real component via dynamic import (same pattern as Multi-Provider tests).
     */

    const mountRealForCustomDomain = async (opts: {
      isCustom: boolean;
      ssoEnabled?: boolean;
      ssoOnlyMode?: boolean;
      enforceOnly?: boolean;
      providers?: Array<{ route_name: string; display_name: string }>;
      magic?: boolean;
      webauthn?: boolean;
    }) => {
      mockIsCustomRef.value = opts.isCustom;
      mockFeatures.ssoEnabled.value = opts.ssoEnabled ?? false;
      mockFeatures.ssoOnlyMode.value = opts.ssoOnlyMode ?? false;
      mockEnforceSsoOnly.value = opts.enforceOnly ?? false;
      mockFeatures.magicLinksEnabled.value = opts.magic ?? false;
      mockFeatures.webauthnEnabled.value = opts.webauthn ?? false;
      mockProviders.value = opts.providers ?? [];

      const { default: AuthMethodSelector } =
        await import('@/apps/session/components/AuthMethodSelector.vue');

      const pinia = createTestingPinia({
        createSpy: vi.fn,
      });

      const w = mount(AuthMethodSelector, {
        props: { locale: 'en' },
        global: {
          plugins: [i18n, pinia],
        },
      });

      await w.vm.$nextTick();
      return w;
    };

    it('shows no-sso message on custom domain when enforce_sso_only=true but SSO not configured', async () => {
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: false,
        enforceOnly: true,
        providers: [],
      });

      const noSsoMessage = wrapper.find('[data-testid="auth-custom-domain-no-sso"]');
      expect(noSsoMessage.exists()).toBe(true);
      expect(noSsoMessage.attributes('role')).toBe('note');

      // Should NOT show password form, passwordless form, or SSO buttons
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
    });

    it('shows no-sso message on custom domain when enforce_sso_only=true and SSO enabled but no providers', async () => {
      // SSO enabled in config but providers array is empty — showSsoOnly is false
      // because it requires providers.length > 0, so showCustomDomainNoSso is true
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [],
      });

      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });

    it('shows SSO-only section on custom domain when enforce_sso_only=true with providers', async () => {
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
      });

      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
    });

    it('shows multiple SSO buttons on custom domain with multiple providers and enforce_sso_only=true', async () => {
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [
          { route_name: 'entra', display_name: 'Microsoft' },
          { route_name: 'google', display_name: 'Google' },
        ],
      });

      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(2);
    });

    it('shows password form on custom domain when enforce_sso_only=false (no SSO)', async () => {
      // Custom domain without SSO enforcement should show password form
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: false,
        enforceOnly: false,
        providers: [],
      });

      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(false);
    });

    it('shows password form + SSO on custom domain when enforce_sso_only=false with providers', async () => {
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: false,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
      });

      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
    });

    it('never shows no-sso message on canonical domain regardless of SSO state', async () => {
      // Canonical domain (isCustom=false) without SSO should show standard auth forms
      wrapper = await mountRealForCustomDomain({
        isCustom: false,
        ssoEnabled: false,
        enforceOnly: false,
        providers: [],
      });

      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(false);
      // Should fall through to standard auth forms
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
    });

    it('never shows no-sso message on canonical domain even with no providers', async () => {
      wrapper = await mountRealForCustomDomain({
        isCustom: false,
        ssoEnabled: true,
        enforceOnly: false,
        providers: [],
      });

      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(false);
    });

    it('shows no-sso message when custom domain has sso_only but no providers', async () => {
      // Edge case: sso_only mode is on at platform level, custom domain is active,
      // but no providers are configured — showSsoOnly is false (needs providers),
      // so showCustomDomainNoSso is true
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        ssoOnlyMode: true,
        enforceOnly: true,
        providers: [],
      });

      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
    });

    it('no-sso message contains expected text content', async () => {
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [],
      });

      const noSsoMessage = wrapper.find('[data-testid="auth-custom-domain-no-sso"]');
      expect(noSsoMessage.text()).toContain('web.login.custom_domain_sso_title');
      expect(noSsoMessage.text()).toContain('web.login.custom_domain_sso_description');
    });

    it('custom domain with enforce_sso_only=true ignores passwordless flags (SSO takes precedence)', async () => {
      // When enforce_sso_only=true, even if magic links and webauthn are enabled,
      // custom domain forces SSO-only
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
        magic: true,
        webauthn: true,
      });

      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });

    it('custom domain with enforce_sso_only=false shows passwordless + SSO', async () => {
      // When enforce_sso_only=false, custom domain shows all enabled auth methods
      wrapper = await mountRealForCustomDomain({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: false,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
        magic: true,
        webauthn: true,
      });

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
    });
  });

  describe('enforce_sso_only Field Behavior', () => {
    /**
     * Tests for the enforce_sso_only domain setting (#3057).
     *
     * This field controls whether password auth is disabled for a custom domain
     * when SSO is configured. The previous behavior always enforced SSO-only on
     * custom domains, which was incorrect — admins should be able to allow both
     * SSO and password auth on their custom domains.
     *
     * Test matrix: (isCustom x ssoEnabled x enforce_sso_only x hasProviders)
     * Focus on the behavioral distinction between enforce_sso_only=true/false.
     */

    const mountRealWithEnforceSsoOnly = async (opts: {
      isCustom: boolean;
      ssoEnabled?: boolean;
      enforceOnly?: boolean;
      providers?: Array<{ route_name: string; display_name: string }>;
      magic?: boolean;
      webauthn?: boolean;
    }) => {
      mockIsCustomRef.value = opts.isCustom;
      mockFeatures.ssoEnabled.value = opts.ssoEnabled ?? false;
      mockEnforceSsoOnly.value = opts.enforceOnly ?? false;
      mockFeatures.magicLinksEnabled.value = opts.magic ?? false;
      mockFeatures.webauthnEnabled.value = opts.webauthn ?? false;
      mockProviders.value = opts.providers ?? [];

      const { default: AuthMethodSelector } =
        await import('@/apps/session/components/AuthMethodSelector.vue');

      const pinia = createTestingPinia({
        createSpy: vi.fn,
      });

      const w = mount(AuthMethodSelector, {
        props: { locale: 'en' },
        global: {
          plugins: [i18n, pinia],
        },
      });

      await w.vm.$nextTick();
      return w;
    };

    // ─────────────────────────────────────────────────────────────────────────
    // enforce_sso_only=true with providers → show SSO only
    // ─────────────────────────────────────────────────────────────────────────

    it('shows SSO only when enforce_sso_only=true with providers', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
      });

      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
    });

    it('shows multiple SSO buttons when enforce_sso_only=true with multiple providers', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [
          { route_name: 'entra', display_name: 'Microsoft' },
          { route_name: 'google', display_name: 'Google' },
        ],
      });

      const ssoButtons = wrapper.findAll('[data-testid="sso-button"]');
      expect(ssoButtons.length).toBe(2);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });

    // ─────────────────────────────────────────────────────────────────────────
    // enforce_sso_only=false with providers → show all auth methods
    // ─────────────────────────────────────────────────────────────────────────

    it('shows all auth methods when enforce_sso_only=false with providers', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: false,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
      });

      // Should show password form AND SSO buttons
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
    });

    it('shows passwordless + SSO when enforce_sso_only=false and magic links enabled', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: false,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
        magic: true,
      });

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
    });

    it('shows divider between password form and SSO when enforce_sso_only=false', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: false,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
      });

      expect(wrapper.find('[data-testid="auth-sso-divider"]').exists()).toBe(true);
    });

    // ─────────────────────────────────────────────────────────────────────────
    // enforce_sso_only=true without providers → edge case (show error/fallback)
    // ─────────────────────────────────────────────────────────────────────────

    it('shows no-sso message when enforce_sso_only=true but no providers configured', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [],
      });

      // Should show the "SSO required" message since enforce_sso_only is true
      // but there are no providers configured (misconfiguration state)
      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
    });

    it('shows no-sso message when enforce_sso_only=true and SSO disabled', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: true,
        ssoEnabled: false,
        enforceOnly: true,
        providers: [],
      });

      // SSO required but not enabled — show the "contact admin" message
      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(true);
    });

    // ─────────────────────────────────────────────────────────────────────────
    // enforce_sso_only behavior on canonical domain (should be ignored)
    // ─────────────────────────────────────────────────────────────────────────

    it('ignores enforce_sso_only on canonical domain (isCustom=false)', async () => {
      wrapper = await mountRealWithEnforceSsoOnly({
        isCustom: false,
        ssoEnabled: true,
        enforceOnly: true,
        providers: [{ route_name: 'entra', display_name: 'Microsoft' }],
      });

      // enforce_sso_only is a domain-level setting that only applies to custom domains
      // On canonical domain, standard auth behavior should apply
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
    });

    // ─────────────────────────────────────────────────────────────────────────
    // Full test matrix (16 cases)
    // ─────────────────────────────────────────────────────────────────────────

    describe('Full Test Matrix (isCustom x ssoEnabled x enforceOnly x hasProviders)', () => {
      /**
       * Test matrix for enforce_sso_only behavior.
       *
       * Key behavior:
       * - On canonical domain (isCustom=false): enforce_sso_only is ignored, show standard forms
       * - On custom domain (isCustom=true):
       *   - enforce_sso_only=false: show standard forms (password/passwordless + SSO if configured)
       *   - enforce_sso_only=true + providers: show SSO-only section
       *   - enforce_sso_only=true + no providers: show "SSO required" error message
       *
       * The "noSso" message appears ONLY when:
       *   isCustom=true AND enforce_sso_only=true AND (no providers OR sso disabled)
       */
      // prettier-ignore
      const testMatrix = [
        // isCustom=false: canonical domain — enforce_sso_only ignored, standard behavior
        { isCustom: false, ssoEnabled: false, enforceOnly: false, hasProviders: false,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: false, ssoEnabled: false, enforceOnly: false, hasProviders: true,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: false, ssoEnabled: false, enforceOnly: true, hasProviders: false,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: false, ssoEnabled: false, enforceOnly: true, hasProviders: true,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: false, ssoEnabled: true, enforceOnly: false, hasProviders: false,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: false, ssoEnabled: true, enforceOnly: false, hasProviders: true,
          expected: { form: true, ssoOnly: false, noSso: false, ssoBtn: true } },
        { isCustom: false, ssoEnabled: true, enforceOnly: true, hasProviders: false,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: false, ssoEnabled: true, enforceOnly: true, hasProviders: true,
          expected: { form: true, ssoOnly: false, noSso: false, ssoBtn: true } },

        // isCustom=true, enforceOnly=false: custom domain with optional SSO — standard forms
        { isCustom: true, ssoEnabled: false, enforceOnly: false, hasProviders: false,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: true, ssoEnabled: false, enforceOnly: false, hasProviders: true,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: true, ssoEnabled: true, enforceOnly: false, hasProviders: false,
          expected: { form: true, ssoOnly: false, noSso: false } },
        { isCustom: true, ssoEnabled: true, enforceOnly: false, hasProviders: true,
          expected: { form: true, ssoOnly: false, noSso: false, ssoBtn: true } },

        // isCustom=true, enforceOnly=true: custom domain with SSO required
        { isCustom: true, ssoEnabled: false, enforceOnly: true, hasProviders: false,
          expected: { form: false, ssoOnly: false, noSso: true } },
        { isCustom: true, ssoEnabled: false, enforceOnly: true, hasProviders: true,
          expected: { form: false, ssoOnly: false, noSso: true } },
        { isCustom: true, ssoEnabled: true, enforceOnly: true, hasProviders: false,
          expected: { form: false, ssoOnly: false, noSso: true } },
        { isCustom: true, ssoEnabled: true, enforceOnly: true, hasProviders: true,
          expected: { form: false, ssoOnly: true, noSso: false, ssoBtn: true } },
      ];

      testMatrix.forEach(({ isCustom, ssoEnabled, enforceOnly, hasProviders, expected }) => {
        const desc = `isCustom=${isCustom}, ssoEnabled=${ssoEnabled}, enforceOnly=${enforceOnly}, hasProviders=${hasProviders}`;

        it(`renders correctly for ${desc}`, async () => {
          wrapper = await mountRealWithEnforceSsoOnly({
            isCustom,
            ssoEnabled,
            enforceOnly,
            providers: hasProviders ? [{ route_name: 'entra', display_name: 'Microsoft' }] : [],
          });

          expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(expected.form);
          expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(
            expected.ssoOnly
          );
          expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(
            expected.noSso
          );

          if (expected.ssoBtn !== undefined) {
            expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(expected.ssoBtn);
          }
        });
      });
    });
  });

  describe('showSsoOnly Decomposition (#3064)', () => {
    /**
     * showSsoOnly is composed of two named intermediaries:
     *   ssoRequired   = ssoOnly || (isCustom && enforceSsoForDomain)
     *   ssoConfigured = ssoEnabled && ssoProviders.length > 0
     *   showSsoOnly   = ssoRequired && ssoConfigured
     *
     * These tests isolate one sub-condition at a time so a regression points
     * at the responsible intermediary instead of the combined expression.
     */

    const PROVIDERS = [{ route_name: 'entra', display_name: 'Microsoft' }];

    const mountReal = async (opts: {
      isCustom?: boolean;
      ssoEnabled?: boolean;
      ssoOnlyMode?: boolean;
      enforceOnly?: boolean;
      providers?: Array<{ route_name: string; display_name: string }>;
    }) => {
      mockIsCustomRef.value = opts.isCustom ?? false;
      mockFeatures.ssoEnabled.value = opts.ssoEnabled ?? false;
      mockFeatures.ssoOnlyMode.value = opts.ssoOnlyMode ?? false;
      mockEnforceSsoOnly.value = opts.enforceOnly ?? false;
      mockProviders.value = opts.providers ?? [];

      const { default: AuthMethodSelector } =
        await import('@/apps/session/components/AuthMethodSelector.vue');

      const w = mount(AuthMethodSelector, {
        props: { locale: 'en' },
        global: {
          plugins: [i18n, createTestingPinia({ createSpy: vi.fn })],
        },
      });
      await w.vm.$nextTick();
      return w;
    };

    describe('ssoRequired', () => {
      it('is satisfied by global sso_only flag on canonical domain', async () => {
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: true,
          ssoOnlyMode: true,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      });

      it('is satisfied by enforce_sso_only on custom domain (without global sso_only)', async () => {
        wrapper = await mountReal({
          isCustom: true,
          ssoEnabled: true,
          ssoOnlyMode: false,
          enforceOnly: true,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      });

      it('is NOT satisfied by enforce_sso_only on canonical domain', async () => {
        // isCustom=false short-circuits the per-domain branch
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: true,
          enforceOnly: true,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      });

      it('is NOT satisfied when both sso_only and enforce_sso_only are false', async () => {
        wrapper = await mountReal({
          isCustom: true,
          ssoEnabled: true,
          ssoOnlyMode: false,
          enforceOnly: false,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      });

      it('is satisfied by global sso_only even on a custom domain without enforce_sso_only', async () => {
        wrapper = await mountReal({
          isCustom: true,
          ssoEnabled: true,
          ssoOnlyMode: true,
          enforceOnly: false,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      });
    });

    describe('ssoConfigured', () => {
      it('is NOT satisfied when ssoEnabled is false (even with providers and ssoRequired)', async () => {
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: false,
          ssoOnlyMode: true,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      });

      it('is NOT satisfied when providers array is empty (even with ssoEnabled and ssoRequired)', async () => {
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: true,
          ssoOnlyMode: true,
          providers: [],
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      });

      it('is satisfied with ssoEnabled and at least one provider', async () => {
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: true,
          ssoOnlyMode: true,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      });
    });

    describe('composition', () => {
      it('renders SSO-only section when both ssoRequired AND ssoConfigured are true', async () => {
        wrapper = await mountReal({
          isCustom: true,
          ssoEnabled: true,
          enforceOnly: true,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(true);
      });

      it('does not render SSO-only section when ssoRequired is true but ssoConfigured is false', async () => {
        // ssoRequired via global flag, but no providers → ssoConfigured false
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: true,
          ssoOnlyMode: true,
          providers: [],
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      });

      it('does not render SSO-only section when ssoConfigured is true but ssoRequired is false', async () => {
        wrapper = await mountReal({
          isCustom: false,
          ssoEnabled: true,
          ssoOnlyMode: false,
          enforceOnly: false,
          providers: PROVIDERS,
        });
        expect(wrapper.find('[data-testid="auth-sso-only-section"]').exists()).toBe(false);
      });
    });
  });

  describe('Single-Method Restriction (restrict_to)', () => {
    /**
     * features.restrict_to narrows the sign-in page to ONE method. The value
     * arrives domain-aware from the backend serializer (an enabled domain
     * SigninConfig overrides the global). 'sso' flows through the existing
     * SSO-only path; 'password' / 'email_auth' / 'webauthn' are rendered here.
     * A restriction naming a method that is not enabled falls back to
     * standard mode, mirroring AuthConfig#restrict_to on the backend.
     *
     * Uses the real component (dynamic import) — the stub does not replicate
     * restriction logic.
     */

    const PROVIDERS = [{ route_name: 'entra', display_name: 'Microsoft' }];

    const mountRealRestricted = async (opts: {
      restrictTo?: 'password' | 'email_auth' | 'webauthn' | 'sso' | null;
      unavailable?: boolean;
      magic?: boolean;
      webauthn?: boolean;
      sso?: boolean;
      ssoOnlyMode?: boolean;
      isCustom?: boolean;
      providers?: Array<{ route_name: string; display_name: string }>;
    }) => {
      mockRestrictTo.value = opts.restrictTo ?? null;
      mockEffectiveRestrictTo.value = opts.unavailable
        ? { state: 'unavailable', restrict_to: opts.restrictTo ?? null, source: 'domain' }
        : undefined;
      mockFeatures.magicLinksEnabled.value = opts.magic ?? false;
      mockFeatures.webauthnEnabled.value = opts.webauthn ?? false;
      mockFeatures.ssoEnabled.value = opts.sso ?? false;
      mockFeatures.ssoOnlyMode.value = opts.ssoOnlyMode ?? false;
      mockIsCustomRef.value = opts.isCustom ?? false;
      mockProviders.value = opts.providers ?? [];

      const { default: AuthMethodSelector } =
        await import('@/apps/session/components/AuthMethodSelector.vue');

      const w = mount(AuthMethodSelector, {
        props: { locale: 'en' },
        global: {
          plugins: [i18n, createTestingPinia({ createSpy: vi.fn })],
        },
      });
      await w.vm.$nextTick();
      return w;
    };

    const passwordlessProps = (w: VueWrapper) =>
      w.findComponent({ name: 'PasswordlessFirstSignIn' }).props();

    it('renders sign-in unavailable instead of any auth form when the resolver fails closed', async () => {
      wrapper = await mountRealRestricted({
        restrictTo: null,
        unavailable: true,
        magic: true,
        webauthn: true,
        sso: true,
        ssoOnlyMode: true,
        isCustom: true,
        providers: PROVIDERS,
      });

      const notice = wrapper.find('[data-testid="auth-signin-unavailable"]');
      expect(notice.exists()).toBe(true);
      expect(notice.attributes('role')).toBe('alert');
      expect(notice.text()).toContain('web.organizations.invitations.signin_unavailable_title');
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(false);
    });

    it('password restriction renders only the password form (no SSO, no tabs)', async () => {
      wrapper = await mountRealRestricted({
        restrictTo: 'password',
        magic: true,
        webauthn: true,
        sso: true,
        providers: PROVIDERS,
      });

      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="auth-sso-divider"]').exists()).toBe(false);
    });

    it('email_auth restriction renders the passwordless UI limited to magic links', async () => {
      wrapper = await mountRealRestricted({
        restrictTo: 'email_auth',
        magic: true,
        webauthn: true,
        sso: true,
        providers: PROVIDERS,
      });

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
      expect(passwordlessProps(wrapper)).toMatchObject({
        magicLinksEnabled: true,
        webauthnEnabled: false,
        passwordEnabled: false,
      });
    });

    it('webauthn restriction renders the passwordless UI limited to passkeys', async () => {
      wrapper = await mountRealRestricted({
        restrictTo: 'webauthn',
        magic: true,
        webauthn: true,
        sso: true,
        providers: PROVIDERS,
      });

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(false);
      expect(passwordlessProps(wrapper)).toMatchObject({
        magicLinksEnabled: false,
        webauthnEnabled: true,
        passwordEnabled: false,
      });
    });

    it('falls back to standard mode when email_auth restriction has no backing method', async () => {
      wrapper = await mountRealRestricted({
        restrictTo: 'email_auth',
        magic: false,
        webauthn: false,
        sso: true,
        providers: PROVIDERS,
      });

      // Magic links are globally off — the restriction is dropped, standard
      // mode renders (password form + SSO), never a blank page.
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="sso-button"]').exists()).toBe(true);
    });

    it('falls back to standard mode when webauthn restriction has no backing method', async () => {
      wrapper = await mountRealRestricted({
        restrictTo: 'webauthn',
        magic: true,
        webauthn: false,
      });

      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(true);
      const props = passwordlessProps(wrapper);
      expect(props).toMatchObject({ magicLinksEnabled: true, webauthnEnabled: false });
      // Standard mode leaves passwordEnabled unset — the child's default (true)
      // applies, so the password tab stays offered.
      expect(props.passwordEnabled).not.toBe(false);
    });

    it('sso restriction on a custom domain with no working provider shows the SSO-required notice', async () => {
      // restrict_to='sso' arrives via isSsoOnlyMode (features.restrict_to).
      // With the domain's SSO credentials dormant (no providers resolved), the
      // page must not fall through to password/email forms the owner chose to
      // hide — it shows the "SSO required" notice instead (#4107 follow-on).
      wrapper = await mountRealRestricted({
        restrictTo: 'sso',
        ssoOnlyMode: true,
        isCustom: true,
        magic: true,
        sso: false,
        providers: [],
      });

      expect(wrapper.find('[data-testid="auth-custom-domain-no-sso"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="signin-form"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="passwordless-signin"]').exists()).toBe(false);
    });
  });
});

// src/tests/apps/session/components/SignUpForm.spec.ts
//
// The signup consent links resolve from site.legal config (#4278). With a
// URL configured the document name is a link (external -> new-tab anchor,
// relative -> router-link); with it unset the name renders as plain text so
// the consent sentence still reads correctly — the agreement still binds.

import SignUpForm from '@/apps/session/components/SignUpForm.vue';
import { useAuthStore } from '@/shared/stores/authStore';
import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount, RouterLinkStub } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';
import { createTestI18n } from '@tests/setup';

const mockSignup = vi.hoisted(() => vi.fn());

vi.mock('@/shared/composables/useAuth', () => ({
  useAuth: () => ({
    signup: mockSignup,
    isLoading: ref(false),
    error: ref(null),
    fieldError: ref(null),
    clearErrors: vi.fn(),
  }),
}));

vi.mock('vue-router', async (importOriginal) => {
  const actual = await importOriginal<typeof import('vue-router')>();
  return {
    ...actual,
    useRoute: () => ({ query: {} }),
  };
});

const i18n = createTestI18n();

interface LegalState {
  terms_url?: string | null;
  privacy_url?: string | null;
}

const mountComponent = (
  legal: LegalState = {},
  setPasswordOnVerify = false,
  verifyWithPasskey = false
) =>
  mount(SignUpForm, {
    global: {
      plugins: [
        i18n,
        createTestingPinia({
          createSpy: vi.fn,
          initialState: {
            bootstrap: {
              authentication: {
                set_password_on_verify: setPasswordOnVerify,
                verify_with_passkey: verifyWithPasskey,
              },
              legal: {
                terms_url: legal.terms_url ?? null,
                privacy_url: legal.privacy_url ?? null,
                dpa_url: null,
                cookie_url: null,
                aup_url: null,
                security_url: null,
              },
            },
          },
        }),
      ],
      stubs: { OIcon: true, RouterLink: RouterLinkStub },
    },
  });

describe('SignUpForm — leaving during submission', () => {
  it('does not start signup when the form closes during the refresh', async () => {
    mockSignup.mockClear();
    const wrapper = mountComponent({}, true);
    let finish!: (value: 'applied') => void;
    const refresh = vi.mocked(useAuthStore().refresh);
    refresh.mockReturnValueOnce(
      new Promise((resolve) => {
        finish = resolve;
      })
    );

    await wrapper.get('[data-testid="signup-email-input"]').setValue('first@example.com');
    await wrapper.get('[data-testid="signup-terms-checkbox"]').setValue(true);
    await wrapper.get('form').trigger('submit');
    expect(refresh).toHaveBeenCalledWith({ kind: 'ordinary', reason: 'csrf' });

    wrapper.unmount();
    finish('applied');
    await flushPromises();

    expect(mockSignup).not.toHaveBeenCalled();
  });
});

describe('SignUpForm — consent links (#4278)', () => {
  it('asks for the email and consent before password selection at verification', () => {
    const wrapper = mountComponent({}, true);
    expect(wrapper.find('[data-testid="signup-email-input"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="signup-password-input"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="signup-terms-checkbox"]').exists()).toBe(true);
  });

  it('does not ask for or submit a password when verification registers a passkey', async () => {
    mockSignup.mockClear();
    const wrapper = mountComponent({}, false, true);
    expect(wrapper.find('[data-testid="signup-password-input"]').exists()).toBe(false);
    await wrapper.find('[data-testid="signup-email-input"]').setValue('passkey@example.com');
    await wrapper.find('[data-testid="signup-terms-checkbox"]').setValue(true);
    await wrapper.find('[data-testid="signup-form"]').trigger('submit');
    await flushPromises();
    expect(mockSignup).toHaveBeenCalledWith('passkey@example.com', '', true);
  });

  it('links the terms and privacy names when URLs are configured (external)', () => {
    const wrapper = mountComponent({
      terms_url: 'https://example.com/terms',
      privacy_url: 'https://example.com/privacy',
    });

    const terms = wrapper.find('[data-testid="signup-terms-link"]');
    expect(terms.element.tagName).toBe('A');
    expect(terms.attributes('href')).toBe('https://example.com/terms');
    expect(terms.attributes('target')).toBe('_blank');
    expect(terms.attributes('rel')).toBe('noopener noreferrer');

    const privacy = wrapper.find('[data-testid="signup-privacy-link"]');
    expect(privacy.element.tagName).toBe('A');
    expect(privacy.attributes('href')).toBe('https://example.com/privacy');
  });

  it('uses router-links for relative URLs', () => {
    const wrapper = mountComponent({ terms_url: '/terms', privacy_url: '/privacy' });

    const links = wrapper.findAllComponents(RouterLinkStub);
    expect(links.map((l) => l.props('to'))).toEqual(['/terms', '/privacy']);
  });

  it('renders the names as plain text when URLs are unset — sentence stays grammatical', () => {
    const wrapper = mountComponent({});

    const terms = wrapper.find('[data-testid="signup-terms-link"]');
    const privacy = wrapper.find('[data-testid="signup-privacy-link"]');
    expect(terms.element.tagName).toBe('SPAN');
    expect(privacy.element.tagName).toBe('SPAN');
    expect(wrapper.findAllComponents(RouterLinkStub)).toHaveLength(0);

    // Full consent sentence still reads in order (pass-through i18n keys).
    const label = wrapper.find('label[for="terms-agreement"]');
    expect(label.text().replace(/\s+/g, ' ')).toBe(
      'web.auth.terms.agree_prefix web.layout.terms_of_service web.COMMON.and web.layout.privacy_policy'
    );
  });

  it('links one document and leaves the other as text when only one URL is set', () => {
    const wrapper = mountComponent({ privacy_url: 'https://example.com/privacy' });

    expect(wrapper.find('[data-testid="signup-terms-link"]').element.tagName).toBe('SPAN');
    expect(wrapper.find('[data-testid="signup-privacy-link"]').element.tagName).toBe('A');
  });
});

// With verify_with_passkey the emailed link ends in a passkey prompt. A
// browser without WebAuthn can sign up but cannot finish there, so the form
// says so before the email is sent. jsdom has no PublicKeyCredential.
describe('SignUpForm — passkey verification in a browser without passkeys', () => {
  const NOTICE = '[data-testid="signup-passkey-unsupported"]';

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('says the verification link needs a browser with passkeys', () => {
    const wrapper = mountComponent({}, false, true);

    const notice = wrapper.find(NOTICE);
    expect(notice.text()).toBe('web.signup.passkey_unsupported');
    expect(notice.attributes('role')).toBe('status');
  });

  it('still accepts the sign-up: the link can be opened in another browser', async () => {
    mockSignup.mockClear();
    const wrapper = mountComponent({}, false, true);

    expect(wrapper.find('[data-testid="signup-submit"]').attributes('disabled')).toBeUndefined();
    await wrapper.find('[data-testid="signup-email-input"]').setValue('passkey@example.com');
    await wrapper.find('[data-testid="signup-terms-checkbox"]').setValue(true);
    await wrapper.find('[data-testid="signup-form"]').trigger('submit');
    await flushPromises();
    expect(mockSignup).toHaveBeenCalledWith('passkey@example.com', '', true);
  });

  it('shows nothing when the browser supports passkeys', () => {
    vi.stubGlobal('PublicKeyCredential', function PublicKeyCredential() {});
    const wrapper = mountComponent({}, false, true);

    expect(wrapper.find(NOTICE).exists()).toBe(false);
  });

  it('shows nothing when verification does not register a passkey', () => {
    expect(mountComponent({}).find(NOTICE).exists()).toBe(false);
    expect(mountComponent({}, true).find(NOTICE).exists()).toBe(false);
  });
});

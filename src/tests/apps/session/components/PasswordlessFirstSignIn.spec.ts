// src/tests/apps/session/components/PasswordlessFirstSignIn.spec.ts

/**
 * PasswordlessFirstSignIn — initial tab selection.
 *
 * The `initialMode` prop is a contextual default (e.g. "password" right after
 * email verification): it preselects a tab on first render, takes precedence
 * over the remembered localStorage preference, and is never persisted. Absent
 * the prop, the first available tab (Magic Link) is selected.
 */

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { ref } from 'vue';

import PasswordlessFirstSignIn from '@/apps/session/components/PasswordlessFirstSignIn.vue';

vi.mock('@/shared/composables/useAuthRegions', () => ({
  useAuthRegions: () => ref(null),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: (key: string, params?: { email: string }) => params?.email ?? key }),
}));

vi.mock('vue-router', () => ({
  useRoute: () => ({ query: {} }),
}));

vi.mock('@/shared/composables/useAuth', () => ({
  useAuth: () => ({
    login: vi.fn(),
    isLoading: ref(false),
    error: ref(null),
    lockoutStatus: ref(null),
    clearErrors: vi.fn(),
  }),
}));

// Exercise the real request state, including a reply after clearState on tab change.
const post = vi.hoisted(() => vi.fn());
vi.mock('@/shared/composables/useApi', () => ({ useApi: () => ({ post }) }));
vi.mock('@/shared/stores/authStore', () => ({ useAuthStore: () => ({}) }));
vi.mock('@/shared/stores/csrfStore', () => ({ useCsrfStore: () => ({}) }));
vi.mock('@/shared/composables/usePostAuthRedirect', () => ({ usePostAuthRedirect: () => ({}) }));

vi.mock('@/shared/composables/useWebAuthn', () => ({
  useWebAuthn: () => ({
    supported: ref(true),
    isLoading: ref(false),
    error: ref(null),
    authenticateWebAuthn: vi.fn(),
    clearError: vi.fn(),
  }),
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span />', props: ['collection', 'name', 'size'] },
}));

describe('PasswordlessFirstSignIn initial tab', () => {
  let wrapper: VueWrapper;

  beforeEach(() => {
    localStorage.clear();
  });

  afterEach(() => {
    wrapper?.unmount();
  });

  const mountWith = (props: Record<string, unknown> = {}) =>
    mount(PasswordlessFirstSignIn, {
      props: { magicLinksEnabled: true, webauthnEnabled: false, ...props },
    });

  it('selects the password tab when initialMode="password"', () => {
    wrapper = mountWith({ initialMode: 'password' });

    expect(wrapper.find('[data-testid="tab-password"]').attributes('aria-selected')).toBe('true');
    // Only the selected panel is rendered by HeadlessUI.
    expect(wrapper.find('[data-testid="password-panel"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="magic-link-panel"]').exists()).toBe(false);
  });

  it('defaults to the magic link tab when no initialMode is given', () => {
    wrapper = mountWith();

    expect(wrapper.find('[data-testid="tab-passwordless"]').attributes('aria-selected')).toBe(
      'true'
    );
    expect(wrapper.find('[data-testid="magic-link-panel"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="password-panel"]').exists()).toBe(false);
  });

  it('emits mode-change for a non-default initial mode', () => {
    wrapper = mountWith({ initialMode: 'password' });

    const events = wrapper.emitted('mode-change');
    expect(events).toBeTruthy();
    expect(events![0]).toEqual(['password']);
  });
});

describe('PasswordlessFirstSignIn passwordEnabled (single-method restriction)', () => {
  let wrapper: VueWrapper;

  beforeEach(() => {
    localStorage.clear();
  });

  afterEach(() => {
    wrapper?.unmount();
  });

  const mountWith = (props: Record<string, unknown> = {}) =>
    mount(PasswordlessFirstSignIn, {
      props: { magicLinksEnabled: true, webauthnEnabled: false, ...props },
    });

  it('offers the password tab by default', () => {
    wrapper = mountWith();
    expect(wrapper.find('[data-testid="tab-password"]').exists()).toBe(true);
  });

  it('withholds the password tab when passwordEnabled=false (magic links only)', () => {
    wrapper = mountWith({ passwordEnabled: false });

    expect(wrapper.find('[data-testid="tab-password"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="tab-passwordless"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="magic-link-panel"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="password-panel"]').exists()).toBe(false);
  });

  it('withholds the password tab when passwordEnabled=false (passkeys only)', () => {
    wrapper = mountWith({
      magicLinksEnabled: false,
      webauthnEnabled: true,
      passwordEnabled: false,
    });

    expect(wrapper.find('[data-testid="tab-password"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="tab-passkey"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="passkey-panel"]').exists()).toBe(true);
  });

  it('falls back to the password tab when every method prop is off (never zero tabs)', () => {
    wrapper = mountWith({
      magicLinksEnabled: false,
      webauthnEnabled: false,
      passwordEnabled: false,
    });

    expect(wrapper.find('[data-testid="tab-password"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="password-panel"]').exists()).toBe(true);
  });

  it('ignores a remembered preference for a withheld tab', () => {
    localStorage.setItem(
      'onetimeSigninMode',
      JSON.stringify({ mode: 'password', expiresAt: Date.now() + 60_000 })
    );
    wrapper = mountWith({ passwordEnabled: false });

    expect(wrapper.find('[data-testid="tab-passwordless"]').attributes('aria-selected')).toBe(
      'true'
    );
    expect(wrapper.find('[data-testid="password-panel"]').exists()).toBe(false);
  });
});

// Login uses the confirmation layout to decide which notices still apply.
describe('PasswordlessFirstSignIn link-sent', () => {
  let wrapper: VueWrapper;
  const email = 'reader@example.invalid';
  const tab = (name: string) => wrapper.get<HTMLButtonElement>(`[data-testid="tab-${name}"]`);

  beforeEach(() => {
    localStorage.clear();
    post.mockReset();
  });

  afterEach(() => {
    wrapper?.unmount();
  });

  async function submitMagicLink() {
    let resolve!: (reply: { data: { success: string } | { error: string } }) => void;
    post.mockReturnValueOnce(
      new Promise((done) => {
        resolve = done;
      })
    );
    wrapper = mount(PasswordlessFirstSignIn, {
      attachTo: document.body,
      props: { initialMode: 'passwordless', webauthnEnabled: true },
    });
    await wrapper.get('[data-testid="magic-link-email-input"]').setValue(email);
    await wrapper.get('[data-testid="magic-link-panel"]').trigger('submit');
    expect(post).toHaveBeenCalledTimes(1);
    return async (success = true) => {
      resolve({ data: success ? { success: 'OK' } : { error: 'Unavailable' } });
      await flushPromises();
    };
  }

  it('shows the full confirmation and emits link-sent on success', async () => {
    const finish = await submitMagicLink();
    await finish();
    expect(wrapper.get('[data-testid="magic-link-sent"]').text()).toContain(email);
    expect(wrapper.emitted('link-sent')).toEqual([['panel']]);
  });

  it('keeps the form open on failure', async () => {
    const finish = await submitMagicLink();
    await finish(false);
    expect(wrapper.get('[role="alert"]').text()).toContain('Unavailable');
    expect(wrapper.emitted('link-sent')).toBeUndefined();
  });

  it.each(['password', 'passkey'])(
    'keeps %s selected when a link request succeeds late',
    async (mode) => {
      const finish = await submitMagicLink();
      await tab(mode).trigger('click');
      tab(mode).element.focus();
      const status = wrapper.find('[data-testid="auth-tabs"] [role="status"]');
      await finish();

      expect(wrapper.find('[data-testid="magic-link-sent"]').exists()).toBe(false);
      expect(tab(mode).attributes('aria-selected')).toBe('true');
      expect(document.activeElement).toBe(tab(mode).element);
      const input = wrapper.get<HTMLInputElement>('input[type="email"]');
      expect(input.element.disabled).toBe(false);
      expect(input.element.value).toBe(email);
      expect(status.text()).toContain(email);
      expect(wrapper.emitted('link-sent')).toEqual([['inline']]);

      await tab('passwordless').trigger('click');
      expect(wrapper.get<HTMLInputElement>('#signin-email').element.value).toBe(email);
      expect(status.text()).toContain(email);
      await wrapper.get('#signin-email').setValue('corrected@example.invalid');
      expect(status.text()).toBe('');
    }
  );

  it('retires the inline confirmation when requesting another link', async () => {
    const finish = await submitMagicLink();
    await tab('password').trigger('click');
    await finish();
    await tab('passwordless').trigger('click');
    post.mockResolvedValueOnce({ data: { error: 'Unavailable' } });
    await wrapper.get('[data-testid="magic-link-panel"]').trigger('submit');
    await flushPromises();
    expect(wrapper.get('[role="alert"]').text()).toContain('Unavailable');
    expect(wrapper.get('[role="status"]').text()).toBe('');
    expect(wrapper.emitted('link-sent')).toEqual([['inline']]);
  });

  it('shows the full confirmation if back on Magic Link before the reply', async () => {
    const finish = await submitMagicLink();
    await tab('password').trigger('click');
    await tab('passwordless').trigger('click');
    await finish();
    expect(wrapper.get('[data-testid="magic-link-sent"]').text()).toContain(email);
    expect(wrapper.emitted('link-sent')).toEqual([['panel']]);
  });

  it('keeps a rejected link request out of Password', async () => {
    const finish = await submitMagicLink();
    await tab('password').trigger('click');
    await finish(false);
    expect(wrapper.get<HTMLInputElement>('#signin-email-password').element.value).toBe(email);
    expect(wrapper.find('[role="alert"]').exists()).toBe(false);
    expect(wrapper.emitted('link-sent')).toBeUndefined();
  });
});

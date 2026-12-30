// src/tests/apps/session/views/EmailLogin.spec.ts

import EmailLogin from '@/apps/session/views/EmailLogin.vue';
import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

const mockRoute: { query: Record<string, unknown> } = { query: {} };
vi.mock('vue-router', () => ({ useRoute: () => mockRoute }));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string, params?: Record<string, string>) =>
      params ? `${key} ${Object.values(params).join(' ')}` : key,
  }),
}));

const magicLink = {
  verifyMagicLink: vi.fn<(key: string, confirmed?: boolean) => Promise<boolean>>(),
  isLoading: ref(false),
  error: ref<string | null>(null),
  confirmEmail: ref<string | null>(null),
};
vi.mock('@/shared/composables/useMagicLink', () => ({ useMagicLink: () => magicLink }));

const CONFIRM = '[data-testid="email-login-confirm"]';
const SUBMIT = '[data-testid="email-login-confirm-submit"]';

describe('EmailLogin', () => {
  let wrapper: VueWrapper;

  const mountView = async () => {
    wrapper = mount(EmailLogin, {
      attachTo: document.body,
      global: { stubs: { 'router-link': { template: '<a><slot /></a>' } } },
    });
    await flushPromises();
  };

  beforeEach(() => {
    mockRoute.query = { key: 'key-123' };
    magicLink.verifyMagicLink.mockReset().mockResolvedValue(true);
    magicLink.error.value = null;
    magicLink.confirmEmail.value = null;
  });

  afterEach(() => wrapper.unmount());

  it('signs in without a confirm step when the server accepts the key', async () => {
    await mountView();

    expect(magicLink.verifyMagicLink).toHaveBeenCalledExactlyOnceWith('key-123', false);
    expect(wrapper.find(CONFIRM).exists()).toBe(false);
  });

  it('names the account and waits for the person when the server asks', async () => {
    magicLink.verifyMagicLink.mockImplementationOnce(async () => {
      magicLink.confirmEmail.value = 'someone@example.com';
      return false;
    });
    await mountView();

    expect(wrapper.find(CONFIRM).text()).toContain('someone@example.com');
    expect(document.activeElement?.tagName).toBe('H2');
    expect(magicLink.verifyMagicLink).toHaveBeenCalledTimes(1);

    await wrapper.find(SUBMIT).trigger('click');
    expect(magicLink.verifyMagicLink).toHaveBeenLastCalledWith('key-123', true);
  });

  it('shows the error for a refused key', async () => {
    magicLink.verifyMagicLink.mockImplementationOnce(async () => {
      magicLink.error.value = 'Login link has expired or is invalid';
      return false;
    });
    await mountView();

    expect(wrapper.find(CONFIRM).exists()).toBe(false);
    expect(wrapper.text()).toContain('Login link has expired or is invalid');
  });

  it('shows an error and sends nothing without a key', async () => {
    mockRoute.query = {};
    await mountView();

    expect(magicLink.verifyMagicLink).not.toHaveBeenCalled();
    expect(wrapper.text()).toContain('web.auth.magicLink.invalidLink');
  });
});

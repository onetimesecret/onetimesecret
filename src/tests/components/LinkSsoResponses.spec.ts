// Copy into src/tests/apps/session/views/ in a disposable test checkout.
// Exercise the real composable and view together, with no network calls.
import { flushPromises, mount } from '@vue/test-utils';
import { createPinia } from 'pinia';
import { expect, it, vi } from 'vitest';
import { createI18n } from 'vue-i18n';
import LinkSso from '@/apps/session/views/LinkSso.vue';
import { captureAppLogs } from '@/tests/utils/appLogs';

const { get, post, push } = vi.hoisted(() => ({ get: vi.fn(), post: vi.fn(), push: vi.fn() }));
vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  useRoute: () => ({ params: { token: 'synthetic' }, query: {} }),
  useRouter: () => ({ push }),
}));
vi.mock('@/shared/stores/authStore', () => ({
  useAuthStore: () => ({ isFullyAuthenticated: false }),
  readCoordinatorDisposition: () => null,
}));
vi.mock('@/shared/stores/csrfStore', () => ({
  useCsrfStore: () => ({ shrimp: 'test-only' }),
}));
vi.mock('@/shared/composables/useApi', () => ({
  useApi: () => ({ get, post }),
}));
vi.mock('@/apps/session/components/AuthView.vue', () => ({
  default: { template: '<div><slot name="form" /></div>' },
}));
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { template: '<span />' },
}));

function mountChallenge() {
  vi.clearAllMocks();
  captureAppLogs();
  const i18n = createI18n({
    legacy: false,
    locale: 'en',
    missing: (_: unknown, key: string) => key,
    missingWarn: false,
    fallbackWarn: false,
  });
  return mount(LinkSso, {
    attachTo: document.body,
    global: { plugins: [createPinia(), i18n] },
  });
}

it.each([
  [401, 'generic'],
  [403, 'generic'],
  [422, 'generic'],
  [500, 'generic'],
  [404, 'invalid_token'],
  [410, 'invalid_token'],
] as const)('D003 · GET %i → %s', async (status, expected) => {
  get.mockRejectedValueOnce({ response: { status, data: {} } });
  const wrapper = mountChallenge();
  try {
    await flushPromises();
    expect(wrapper.get('#link-sso-unavailable-title').text()).toBe(
      expected === 'invalid_token' ? 'web.link_sso.unavailable_title' : 'web.COMMON.error'
    );
    expect(wrapper.get('#link-sso-unavailable-message').text()).toBe(
      `web.link_sso.errors.${expected}`
    );
    expect(wrapper.find('form').exists()).toBe(false);
    // R7-10: only a failure that does not name the token as gone can be
    // tried again.
    expect(wrapper.find('[data-testid="link-sso-retry"]').exists()).toBe(expected === 'generic');
    expect(post).not.toHaveBeenCalled();
    expect(push).not.toHaveBeenCalled();
  } finally {
    wrapper.unmount();
  }
});

// R7-10: the generic text ends in "Please try again." The page now has the
// means: the same GET, which reads the token and does not spend it.
it.each([
  ['a 500', { response: { status: 500, data: { error: 'Failed to load linking request' } } }],
  ['no response at all', new Error('Network Error')],
] as const)('R7-10 · GET that fails with %s can be retried into the form', async (_, failure) => {
  get.mockRejectedValueOnce(failure);
  const wrapper = mountChallenge();
  get.mockResolvedValueOnce({ data: { provider: 'entra', email: 'test@example.com' } });
  try {
    await flushPromises();
    expect(wrapper.get('#link-sso-unavailable-message').text()).toBe('web.link_sso.errors.generic');

    await wrapper.get('[data-testid="link-sso-retry"]').trigger('click');
    await flushPromises();

    expect(get).toHaveBeenCalledTimes(2);
    expect(get).toHaveBeenLastCalledWith('/auth/link-sso/synthetic');
    expect(wrapper.find('[data-testid="link-sso-unavailable"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="link-sso-error"]').exists()).toBe(false);
    expect(document.activeElement).toBe(
      wrapper.get('[data-testid="link-sso-password-input"]').element
    );
    expect(post).not.toHaveBeenCalled();
    expect(push).not.toHaveBeenCalled();
  } finally {
    wrapper.unmount();
  }
});

it('R7-10 · a retry that finds the token gone ends as the expired dead end', async () => {
  get.mockRejectedValueOnce({ response: { status: 500, data: {} } });
  const wrapper = mountChallenge();
  get.mockRejectedValueOnce({ response: { status: 404, data: { error_code: 'link_expired' } } });
  try {
    await flushPromises();
    await wrapper.get('[data-testid="link-sso-retry"]').trigger('click');
    await flushPromises();

    expect(wrapper.get('#link-sso-unavailable-title').text()).toBe('web.link_sso.unavailable_title');
    expect(wrapper.get('#link-sso-unavailable-message').text()).toBe(
      'web.link_sso.errors.invalid_token'
    );
    expect(wrapper.find('[data-testid="link-sso-retry"]').exists()).toBe(false);
    expect(document.activeElement).toBe(wrapper.get('#link-sso-unavailable-title').element);
  } finally {
    wrapper.unmount();
  }
});

it.each([
  [401, {}, 'generic'],
  [403, '<html>Forbidden</html>', 'generic'],
  [422, { error: 'Request could not be processed' }, 'generic'],
  [500, {}, 'generic'],
  [400, { error_code: 'invalid_request' }, 'invalid_request'],
  [429, { error_code: 'link_rate_limited' }, 'link_rate_limited'],
] as const)('D003 · POST %i with %j → %s', async (status, data, expected) => {
  get.mockResolvedValueOnce({ data: { provider: 'entra', email: 'test@example.com' } });
  post.mockRejectedValueOnce({ response: { status, data } });
  const wrapper = mountChallenge();
  try {
    await flushPromises();
    const input = wrapper.get<HTMLInputElement>('[data-testid="link-sso-password-input"]');
    await input.setValue('test-only');
    const focus = vi.spyOn(input.element, 'focus');
    await wrapper.get('form').trigger('submit');
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(push).not.toHaveBeenCalled();
    // None of these says the password was wrong or the token is spent: the
    // form stays as typed.
    expect({
      message: wrapper.get('[data-testid="link-sso-error"]').text(),
      cleared: input.element.value === '',
      refocused: focus.mock.calls.length > 0,
      invalid: input.attributes('aria-invalid') === 'true',
    }).toEqual({
      message: `web.link_sso.errors.${expected}`,
      cleared: false,
      refocused: false,
      invalid: false,
    });
  } finally {
    wrapper.unmount();
    vi.restoreAllMocks();
  }
});

// R7-02: the server deletes the token before it checks the password, so a
// wrong password ends this challenge. The page shows the reason and the way
// to start over, with no form to submit the spent token again.
it.each([401, 403] as const)('R7-02 · POST %i invalid_password ends the challenge', async (status) => {
  get.mockResolvedValueOnce({ data: { provider: 'entra', email: 'test@example.com' } });
  post.mockRejectedValueOnce({ response: { status, data: { error_code: 'invalid_password' } } });
  const wrapper = mountChallenge();
  try {
    await flushPromises();
    await wrapper.get('[data-testid="link-sso-password-input"]').setValue('test-only');
    await wrapper.get('form').trigger('submit');
    await flushPromises();

    expect(post).toHaveBeenCalledTimes(1);
    expect(push).not.toHaveBeenCalled();
    expect(wrapper.find('form').exists()).toBe(false);
    expect(wrapper.get('#link-sso-unavailable-title').text()).toBe('web.COMMON.error');
    expect(wrapper.get('#link-sso-unavailable-message').text()).toBe(
      'web.link_sso.errors.invalid_password'
    );
    expect(document.activeElement).toBe(wrapper.get('#link-sso-unavailable-title').element);
  } finally {
    wrapper.unmount();
    vi.restoreAllMocks();
  }
});

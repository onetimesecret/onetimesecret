// src/tests/apps/session/views/VerifyAccount.spec.ts

/**
 * VerifyAccount View Tests — escape-link redirect preservation, and the
 * verification forms.
 *
 * The happy path (a good key) navigates away via useAuth.verifyAccount, which
 * owns the redirect and is covered by useAuth.verifyAccount.spec.ts. What this
 * file pins is the OTHER two states, where the user is stranded on the page and
 * the hardcoded escape links were the last place `?redirect=` got dropped:
 *
 *  - verification FAILED (unknown / already-used key) → "Sign in" + "Create a
 *    new account" buttons,
 *  - NO key in the URL at all → the missing-key "Sign in" link.
 *
 * In both cases the user is going to recover through signin/signup, so the
 * destination they were originally headed for has to travel with them. The
 * param is re-validated locally because a query string is user-controlled.
 *
 * A second group covers the password and passkey forms: when they submit,
 * that one submission runs at a time, and what the page shows for each way
 * the server refuses the request.
 *
 * Harness note: vue-router-mock stubs <router-link> as an empty
 * <router-link-stub>, so link labels are unassertable — assert on the `to`
 * prop via findComponent + data-testid (same pattern as CheckEmail.spec.ts).
 */

// Import order matters here: vi.mock factories are hoisted above the imports
// and run on first import of the module they replace. The factories below
// close over `defineComponent`/`ref` from 'vue', so 'vue' (and the rest) must
// be imported BEFORE VerifyAccount.vue, whose own import triggers them.
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { defineComponent, ref } from 'vue';
import {
  createMemoryHistory,
  createRouter,
  createWebHistory,
  Router,
  RouterLink,
  type RouterHistory,
} from 'vue-router';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useRealRouter } from '@/tests/utils/routerSetup';
import VerifyAccount from '@/apps/session/views/VerifyAccount.vue';
import { useAuthStore } from '@/shared/stores/authStore';

// Mounts with a real router; see useRealRouter.
useRealRouter();

// useAuth is mocked wholesale: this file is about what the view renders when
// verification does NOT navigate away, so the composable is reduced to a
// controllable verifyAccount plus the REAL refs the template reads (they must
// be refs, not plain objects — the template unwraps them, and `v-if="isLoading"`
// on a bare object is always truthy). Declaring them at module scope alongside
// a lazily-dereferencing vi.mock factory is safe despite hoisting.
const mockVerifyAccount = vi.fn();
const mockVerifyAccountWithPasskey = vi.fn();
const mockIsLoading = ref(false);
const mockError = ref<string | null>(null);
const mockErrorReason = ref<string | null>(null);
const mockFieldError = ref<[string, string] | null>(null);

vi.mock('@/shared/composables/useAuth', () => ({
  useAuth: () => ({
    verifyAccount: mockVerifyAccount,
    verifyAccountWithPasskey: mockVerifyAccountWithPasskey,
    isLoading: mockIsLoading,
    error: mockError,
    errorReason: mockErrorReason,
    fieldError: mockFieldError,
  }),
}));

// What useAuth exposes after POST /auth/verify-account fails. The server sends
// one message for every failure on that route; only a key that matches no
// pending account also carries `reason`. The bodies are asserted against the
// server in apps/web/auth/spec/integration/full/
// verify_account_autologin_session_rotation_spec.rb ('failure responses'), and
// useAuth.verifyAccount.spec.ts covers how they become these refs.
const SERVER_ERROR = 'Unable to verify account';

/** 401 { error, reason }: an unknown, used or removed key. */
function refuseKeyAsInvalid() {
  mockError.value = SERVER_ERROR;
  mockErrorReason.value = 'invalid_verify_account_key';
}

/** The same message with no reason: the key was fine, something else was not. */
function refuseForAnotherCause() {
  mockError.value = SERVER_ERROR;
  mockErrorReason.value = null;
}

const PASSWORD_RULE = 'invalid password, does not meet requirements (minimum 8 characters)';

/** 422 { error, field-error }: the key was fine, the chosen password was not. */
function refusePasswordForRule() {
  mockError.value = SERVER_ERROR;
  mockErrorReason.value = null;
  mockFieldError.value = ['password', PASSWORD_RULE];
}

vi.mock('@/apps/session/components/ResendVerificationForm.vue', () => ({
  default: defineComponent({
    name: 'ResendVerificationForm',
    props: ['email', 'compact'],
    template: '<div data-testid="resend-stub" />',
  }),
}));

const i18n = createTestI18n();

let router: Router;
let wrapper: VueWrapper;

const createWrapper = async (
  query: Record<string, string> = {},
  setPasswordOnVerify = false,
  verifyWithPasskey = false,
  history: RouterHistory = createMemoryHistory()
) => {
  router = createRouter({
    history,
    routes: [
      { path: '/verify-account', name: 'verify-account', component: VerifyAccount },
      { path: '/signin', name: 'signin', component: { template: '<div />' } },
      { path: '/signup', name: 'signup', component: { template: '<div />' } },
      { path: '/', name: 'home', component: { template: '<div />' } },
    ],
  });
  await router.push({ path: '/verify-account', query });
  await router.isReady();

  const mounted = mount(VerifyAccount, {
    global: {
      stubs: { OIcon: true },
      plugins: [
        router,
        i18n,
        createTestingPinia({
          createSpy: vi.fn,
          stubActions: true,
          initialState: {
            bootstrap: {
              authentication: {
                enabled: true,
                signin: true,
                signup: true,
                set_password_on_verify: setPasswordOnVerify,
                verify_with_passkey: verifyWithPasskey,
              },
            },
          },
        }),
      ],
    },
  });
  await flushPromises();
  return mounted;
};

/** The `to` a router-link was given, without depending on its rendered label. */
const linkTarget = (testid: string) =>
  wrapper.findComponent<typeof RouterLink>(`[data-testid="${testid}"]`).props('to');

beforeEach(() => {
  mockIsLoading.value = false;
  mockError.value = null;
  mockErrorReason.value = null;
  mockFieldError.value = null;
  // Default: the key is rejected, which is the state that renders the
  // failure-path escape links.
  mockVerifyAccount.mockReset();
  mockVerifyAccount.mockResolvedValue(false);
  mockVerifyAccountWithPasskey.mockReset();
  mockVerifyAccountWithPasskey.mockResolvedValue(false);
});

afterEach(() => {
  wrapper?.unmount();
});

describe('VerifyAccount.vue escape links', () => {
  describe('after a failed verification (unknown / already-used key)', () => {
    it('appends a validated redirect to both escape links', async () => {
      refuseKeyAsInvalid();
      wrapper = await createWrapper({ key: 'stale-key', redirect: '/workspace/domains' });

      expect(linkTarget('verify-signin-link')).toEqual({
        path: '/signin',
        query: { redirect: '/workspace/domains' },
      });
      expect(linkTarget('verify-signup-link')).toEqual({
        path: '/signup',
        query: { redirect: '/workspace/domains' },
      });
    });

    it('preserves the query string and hash of the redirect', async () => {
      refuseKeyAsInvalid();
      wrapper = await createWrapper({
        key: 'stale-key',
        redirect: '/secret/abc?view=raw#content',
      });

      expect(linkTarget('verify-signin-link')).toEqual({
        path: '/signin',
        query: { redirect: '/secret/abc?view=raw#content' },
      });
    });

    it('leaves the links bare when there is no redirect param', async () => {
      refuseKeyAsInvalid();
      wrapper = await createWrapper({ key: 'stale-key' });

      expect(linkTarget('verify-signin-link')).toBe('/signin');
      expect(linkTarget('verify-signup-link')).toBe('/signup');
    });

    it.each([
      ['protocol-relative', '//evil.example/phish'],
      ['absolute URL', 'https://evil.example/phish'],
      ['backslash authority', '/\\evil.example'],
      ['encoded traversal', '/%2e%2e/admin'],
      ['CRLF injection', '/x%0D%0ASet-Cookie:%20a=b'],
    ])('drops a %s redirect rather than forwarding it', async (_label, value) => {
      refuseKeyAsInvalid();
      wrapper = await createWrapper({ key: 'stale-key', redirect: value });

      expect(linkTarget('verify-signin-link')).toBe('/signin');
      expect(linkTarget('verify-signup-link')).toBe('/signup');
    });
  });

  describe('when the URL carries no verification key', () => {
    it('appends a validated redirect to the sign-in link', async () => {
      wrapper = await createWrapper({ redirect: '/workspace/domains' });

      expect(mockVerifyAccount).not.toHaveBeenCalled();
      expect(linkTarget('verify-missing-key-signin-link')).toEqual({
        path: '/signin',
        query: { redirect: '/workspace/domains' },
      });
    });

    it('leaves the sign-in link bare when there is no redirect param', async () => {
      wrapper = await createWrapper({});

      expect(linkTarget('verify-missing-key-signin-link')).toBe('/signin');
    });
  });

  describe('when the key verifies', () => {
    it('delegates navigation to useAuth (no escape links rendered)', async () => {
      // verifyAccount owns the redirect on the happy path; the view must not
      // second-guess it. See useAuth.verifyAccount.spec.ts.
      mockVerifyAccount.mockResolvedValue(true);
      wrapper = await createWrapper({ key: 'good-key', redirect: '/dashboard' });

      expect(mockVerifyAccount).toHaveBeenCalledWith('good-key');
      expect(wrapper.findComponent('[data-testid="verify-signin-link"]').exists()).toBe(false);
    });
  });
});

describe('VerifyAccount.vue verification forms', () => {
  it('waits for the mailbox holder to choose a password before verification', async () => {
    wrapper = await createWrapper({ key: 'good-key' }, true);
    expect(mockVerifyAccount).not.toHaveBeenCalled();
    expect(wrapper.find('[data-testid="verify-password-form"]').exists()).toBe(true);
    await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');
    await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
    await flushPromises();
    expect(mockVerifyAccount).toHaveBeenCalledWith('good-key', 'NewPassword123!');
  });

  it('waits for a click before starting passkey verification', async () => {
    wrapper = await createWrapper({ key: 'passkey-key' }, false, true);
    expect(mockVerifyAccount).not.toHaveBeenCalled();
    expect(mockVerifyAccountWithPasskey).not.toHaveBeenCalled();
    expect(wrapper.find('[data-testid="verify-passkey-form"]').exists()).toBe(true);
    await wrapper.find('[data-testid="verify-passkey-form"]').trigger('submit');
    await flushPromises();
    expect(mockVerifyAccountWithPasskey).toHaveBeenCalledWith('passkey-key');
  });

  // submitVerification awaits a CSRF refresh before useAuth sets isLoading.
  // These hold that refresh open, which is the window a second submit used to
  // get through.
  describe('while a submission is in flight', () => {
    /** Makes the stubbed authStore.refresh pend until the returned function runs. */
    function holdRefresh(): () => void {
      let release: () => void = () => {};
      vi.mocked(useAuthStore().refresh).mockReturnValue(
        new Promise((resolve) => {
          release = () => resolve(undefined as never);
        })
      );
      return release;
    }

    it('sends one verification for a double submit of the password form', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      const release = holdRefresh();
      await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');

      const form = wrapper.find('[data-testid="verify-password-form"]');
      await form.trigger('submit');
      expect(
        wrapper.find('[data-testid="verify-password-submit"]').attributes('disabled')
      ).toBeDefined();
      await form.trigger('submit');
      release();
      await flushPromises();

      expect(useAuthStore().refresh).toHaveBeenCalledTimes(1);
      expect(mockVerifyAccount).toHaveBeenCalledTimes(1);
    });

    it('starts one passkey ceremony for a double click', async () => {
      wrapper = await createWrapper({ key: 'passkey-key' }, false, true);
      const release = holdRefresh();

      const form = wrapper.find('[data-testid="verify-passkey-form"]');
      await form.trigger('submit');
      expect(
        wrapper.find('[data-testid="verify-passkey-submit"]').attributes('disabled')
      ).toBeDefined();
      await form.trigger('submit');
      release();
      await flushPromises();

      expect(mockVerifyAccountWithPasskey).toHaveBeenCalledTimes(1);
    });

    it('accepts another attempt once the first one has failed', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      mockVerifyAccount.mockImplementation(async () => {
        refuseForAnotherCause();
        return false;
      });
      await wrapper.find('[data-testid="verify-password-input"]').setValue('short');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(
        wrapper.find('[data-testid="verify-password-submit"]').attributes('disabled')
      ).toBeUndefined();
      await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(mockVerifyAccount).toHaveBeenCalledTimes(2);
      expect(mockVerifyAccount).toHaveBeenLastCalledWith('good-key', 'NewPassword123!');
    });
  });

  describe('the password field', () => {
    it('is described by the password requirements', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);

      const input = wrapper.find('[data-testid="verify-password-input"]');
      const describedBy = input.attributes('aria-describedby');
      expect(describedBy).toBe('verify-password-requirements');
      expect(wrapper.find(`#${describedBy}`).text()).toBe('web.COMMON.password_requirements');
    });

    it('is described by the failed rule first, then the requirements', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      mockVerifyAccount.mockImplementation(async () => {
        refusePasswordForRule();
        return false;
      });
      await wrapper.find('[data-testid="verify-password-input"]').setValue('short');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(
        wrapper.find('[data-testid="verify-password-input"]').attributes('aria-describedby')
      ).toBe('verify-password-error verify-password-requirements');
    });

    it('shows and hides the password with the toggle, without submitting', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      const input = wrapper.find('[data-testid="verify-password-input"]');
      const toggle = wrapper.find('[data-testid="verify-toggle-password"]');
      await input.setValue('NewPassword123!');

      expect(input.attributes('type')).toBe('password');
      expect(toggle.attributes('type')).toBe('button');
      expect(toggle.attributes('aria-label')).toBe('web.COMMON.show_password');

      await toggle.trigger('click');
      expect(input.attributes('type')).toBe('text');
      expect(toggle.attributes('aria-label')).toBe('web.COMMON.hide_password');

      await toggle.trigger('click');
      expect(input.attributes('type')).toBe('password');
      expect((input.element as HTMLInputElement).value).toBe('NewPassword123!');
      expect(mockVerifyAccount).not.toHaveBeenCalled();
    });
  });

  // Until it is used the key is what sets the account's password or passkey,
  // so the page keeps it in memory and takes it out of the address bar. That
  // is done on the history entry in place, with no router navigation: App.vue
  // keys <router-view> by $route.fullPath, and a navigation would remount the
  // view and lose the key it just read. These specs use memory history, so the
  // address bar is seeded by hand.
  describe('the key in the address bar', () => {
    const seedAddressBar = (search: string) =>
      window.history.replaceState(window.history.state, '', `/verify-account${search}`);

    afterEach(() => {
      window.history.replaceState(null, '', '/');
    });

    it('removes the key once the page has read it, and keeps the rest', async () => {
      seedAddressBar('?key=mailbox-key&redirect=%2Forg%2Fabc');
      wrapper = await createWrapper({ key: 'mailbox-key', redirect: '/org/abc' }, true);

      const params = new URLSearchParams(window.location.search);
      expect(window.location.pathname).toBe('/verify-account');
      expect(params.has('key')).toBe(false);
      expect(params.get('redirect')).toBe('/org/abc');
      // Not a router navigation: the mounted view keeps its route.
      expect(router.currentRoute.value.query.key).toBe('mailbox-key');
    });

    it('still submits the key it read', async () => {
      seedAddressBar('?key=mailbox-key');
      wrapper = await createWrapper({ key: 'mailbox-key' }, true);
      await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(window.location.search).toBe('');
      expect(mockVerifyAccount).toHaveBeenCalledWith('mailbox-key', 'NewPassword123!');
    });

    it('removes the key before an automatic verification is sent', async () => {
      seedAddressBar('?key=mailbox-key');
      let searchAtRequest: string | null = null;
      mockVerifyAccount.mockImplementation(async () => {
        searchAtRequest = window.location.search;
        return true;
      });
      wrapper = await createWrapper({ key: 'mailbox-key' });

      expect(mockVerifyAccount).toHaveBeenCalledWith('mailbox-key');
      expect(searchAtRequest).toBe('');
    });
  });

  // G06-V2-1. On a push the router writes the path it came from into the new
  // entry's history state. While the key is unused (the page is waiting for a
  // password or a passkey) that path must not carry it. These cases run on web
  // history, where the router owns the address bar.
  describe('the key in the browser history', () => {
    let history: RouterHistory;

    afterEach(() => {
      wrapper?.unmount();
      history.destroy();
      window.history.replaceState(null, '', '/');
    });

    it('is not handed to the next page as the path to go back to', async () => {
      history = createWebHistory();
      wrapper = await createWrapper(
        { key: 'mailbox-key', redirect: '/org/abc' },
        true,
        false,
        history
      );
      expect(window.location.search).toBe('?redirect=%2Forg%2Fabc');
      expect(JSON.stringify(window.history.state)).not.toContain('mailbox-key');

      await router.push('/signin');

      expect(window.history.state.back).toBe('/verify-account?redirect=%2Forg%2Fabc');
      expect(JSON.stringify(window.history.state)).not.toContain('mailbox-key');
    });

    it('keeps the view and the key it read', async () => {
      history = createWebHistory();
      wrapper = await createWrapper({ key: 'mailbox-key' }, true, false, history);

      // No router navigation happened: the route still has the key, so the
      // view was not remounted, and the form submits what it read.
      expect(router.currentRoute.value.query.key).toBe('mailbox-key');
      await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(mockVerifyAccount).toHaveBeenCalledWith('mailbox-key', 'NewPassword123!');
    });
  });

  describe('when the server refuses the submitted key as invalid', () => {
    it('replaces the password form with the recovery actions', async () => {
      wrapper = await createWrapper({ key: 'used-key' }, true);
      mockVerifyAccount.mockImplementation(async () => {
        refuseKeyAsInvalid();
        return false;
      });
      await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="verify-password-form"]').exists()).toBe(false);
      expect(wrapper.findComponent('[data-testid="verify-signin-link"]').exists()).toBe(true);
      expect(wrapper.findComponent('[data-testid="verify-signup-link"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="resend-stub"]').exists()).toBe(true);
      // The link is the problem, so the message says so.
      expect(wrapper.text()).toContain('web.auth.verify.error');
      expect(wrapper.text()).not.toContain('web.auth.verify.unable_to_verify');
    });

    it('replaces the passkey form with the recovery actions', async () => {
      wrapper = await createWrapper({ key: 'used-key' }, false, true);
      mockVerifyAccountWithPasskey.mockImplementation(async () => {
        refuseKeyAsInvalid();
        return false;
      });
      await wrapper.find('[data-testid="verify-passkey-form"]').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="verify-passkey-form"]').exists()).toBe(false);
      expect(wrapper.findComponent('[data-testid="verify-signin-link"]').exists()).toBe(true);
      expect(wrapper.text()).toContain('web.auth.verify.error');
    });
  });

  describe('when the server refuses the request but not the key', () => {
    it('keeps the password form, so another password can be tried', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      mockVerifyAccount.mockImplementation(async () => {
        refuseForAnotherCause();
        return false;
      });
      await wrapper.find('[data-testid="verify-password-input"]').setValue('short');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="verify-password-form"]').exists()).toBe(true);
      expect(wrapper.findComponent('[data-testid="verify-signin-link"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="verify-password-form"] [role="alert"]').text()).toBe(
        'web.auth.verify.unable_to_verify'
      );
    });

    it('shows the password rule that failed next to the field', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      mockVerifyAccount.mockImplementation(async () => {
        refusePasswordForRule();
        return false;
      });
      await wrapper.find('[data-testid="verify-password-input"]').setValue('short');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      const input = wrapper.find('[data-testid="verify-password-input"]');
      const rule = wrapper.find('[data-testid="verify-password-error"]');
      expect(rule.text()).toBe(PASSWORD_RULE);
      expect(rule.attributes('role')).toBe('alert');
      expect(input.attributes('aria-invalid')).toBe('true');
      expect(input.attributes('aria-describedby')?.split(' ')).toContain(rule.attributes('id'));
      // The rule is the message: the generic one says nothing about the password.
      expect(wrapper.text()).not.toContain('web.auth.verify.unable_to_verify');
      expect(wrapper.findComponent('[data-testid="verify-signin-link"]').exists()).toBe(false);
    });

    it('shows no field error for a failure that is not about the password', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, true);
      mockVerifyAccount.mockImplementation(async () => {
        refuseForAnotherCause();
        return false;
      });
      await wrapper.find('[data-testid="verify-password-input"]').setValue('NewPassword123!');
      await wrapper.find('[data-testid="verify-password-form"]').trigger('submit');
      await flushPromises();

      const input = wrapper.find('[data-testid="verify-password-input"]');
      expect(wrapper.find('[data-testid="verify-password-error"]').exists()).toBe(false);
      expect(input.attributes('aria-invalid')).toBeUndefined();
    });

    it('keeps the passkey form, so the ceremony can be started again', async () => {
      wrapper = await createWrapper({ key: 'good-key' }, false, true);
      mockVerifyAccountWithPasskey.mockImplementation(async () => {
        mockError.value = 'web.auth.webauthn.cancelled';
        return false;
      });
      await wrapper.find('[data-testid="verify-passkey-form"]').trigger('submit');
      await flushPromises();

      expect(wrapper.find('[data-testid="verify-passkey-form"]').exists()).toBe(true);
      expect(wrapper.findComponent('[data-testid="verify-signin-link"]').exists()).toBe(false);
    });
  });
});

// src/tests/apps/session/components/InviteSignUpForm.spec.ts
//
// What the inline invite signup form tells its parent about a submit.
//
// The parent (AcceptInvite) owns the page state, so the form reports the
// result with one of three events: success, error (with the message), or
// signin-required. signin-required is the signup_unavailable answer: the
// server gives it for every cause with one text and does not confirm that
// the invited address has an account (#3856). The event carries no payload,
// so the text of the answer does not reach the page that replaces the form.

import InviteSignUpForm from '@/apps/session/components/InviteSignUpForm.vue';
import { useAuthStore } from '@/shared/stores/authStore';
import { createTestI18n } from '@tests/setup';
import { flushPromises, mount, RouterLinkStub } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createSharedApiInstance, getGlobalAxiosMock } from '../../../setup-stores';

const i18n = createTestI18n();

const SIGNUP_URL = '/api/invite/tok-form/signup';
const SERVER_MESSAGE =
  'Unable to complete signup for this invitation. If you already have an ' +
  'account, sign in and then open your invitation link again.';

describe('InviteSignUpForm', () => {
  let pinia: ReturnType<typeof createPinia>;
  let authStore: ReturnType<typeof useAuthStore>;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    authStore = useAuthStore();

    getGlobalAxiosMock().reset();

    // The composable refreshes CSRF through the auth store before it posts,
    // and syncs auth state after a success. Unstubbed, the refresh is a real
    // GET /bootstrap/me whose failure leaves a retry timer behind.
    vi.spyOn(authStore, 'refresh').mockResolvedValue('applied');
    vi.spyOn(authStore, 'setAuthenticated').mockResolvedValue('applied');
  });

  afterEach(() => {
    getGlobalAxiosMock().reset();
  });

  const mountForm = () =>
    mount(InviteSignUpForm, {
      props: {
        invitedEmail: 'invitee@example.com',
        inviteToken: 'tok-form',
        orgName: 'Acme Corp',
      },
      global: {
        plugins: [i18n, pinia],
        provide: { api: createSharedApiInstance() },
        stubs: { OIcon: true, RouterLink: RouterLinkStub },
      },
    });

  const fillAndSubmit = async (
    wrapper: ReturnType<typeof mountForm>,
    entries: { password?: string; confirm?: string } = {}
  ) => {
    const password = entries.password ?? 'pw12345678';
    const confirm = entries.confirm ?? password;
    await wrapper.find('[data-testid="invite-signup-password-input"]').setValue(password);
    await wrapper.find('[data-testid="invite-signup-confirm-password-input"]').setValue(confirm);
    await wrapper.find('[data-testid="invite-signup-terms-checkbox"]').setValue(true);
    await wrapper.find('[data-testid="invite-signup-form"]').trigger('submit');
    await flushPromises();
  };

  const signupPosts = () =>
    getGlobalAxiosMock().history.post.filter((req) => req.url === SIGNUP_URL);

  it('emits success when the server accepts the signup', async () => {
    getGlobalAxiosMock().onPost(SIGNUP_URL).reply(200, {});
    const wrapper = mountForm();

    await fillAndSubmit(wrapper);

    expect(wrapper.emitted('success')).toHaveLength(1);
    expect(wrapper.emitted('signin-required')).toBeUndefined();
    expect(wrapper.emitted('error')).toBeUndefined();
  });

  describe('signup_unavailable answer', () => {
    it.each([
      ['a 422 FormError', 422],
      ['an error body on a 2xx', 200],
    ])('emits signin-required and no error for %s', async (_label, status) => {
      getGlobalAxiosMock()
        .onPost(SIGNUP_URL)
        .reply(status, { error: SERVER_MESSAGE, error_type: 'signup_unavailable' });
      const wrapper = mountForm();

      await fillAndSubmit(wrapper);

      expect(wrapper.emitted('signin-required')).toHaveLength(1);
      expect(wrapper.emitted('error')).toBeUndefined();
      expect(wrapper.emitted('success')).toBeUndefined();
    });

    it('sends no payload with signin-required', async () => {
      // One event for every cause: the parent gets the fact of the refusal
      // and not the text of the answer.
      getGlobalAxiosMock()
        .onPost(SIGNUP_URL)
        .reply(422, { error: SERVER_MESSAGE, error_type: 'signup_unavailable' });
      const wrapper = mountForm();

      await fillAndSubmit(wrapper);

      expect(wrapper.emitted('signin-required')).toEqual([[]]);
    });

    it('can be submitted again after the answer', async () => {
      // The form stays usable, so a second attempt is not blocked client-side.
      getGlobalAxiosMock()
        .onPost(SIGNUP_URL)
        .replyOnce(422, { error: SERVER_MESSAGE, error_type: 'signup_unavailable' })
        .onPost(SIGNUP_URL)
        .replyOnce(200, {});
      const wrapper = mountForm();

      await fillAndSubmit(wrapper);
      const submit = wrapper.find('[data-testid="invite-signup-submit"]');
      expect(submit.attributes('disabled')).toBeUndefined();

      await fillAndSubmit(wrapper);

      expect(signupPosts()).toHaveLength(2);
      expect(wrapper.emitted('signin-required')).toHaveLength(1);
      expect(wrapper.emitted('success')).toHaveLength(1);
      expect(wrapper.find('[data-testid="invite-signup-error"]').exists()).toBe(false);
    });
  });

  describe('other failures', () => {
    it('emits error and stays in place for an error that names a field', async () => {
      getGlobalAxiosMock().onPost(SIGNUP_URL).reply(422, {
        error: 'Password must be at least 8 characters',
        error_type: 'password_too_short',
        field: 'password',
      });
      const wrapper = mountForm();

      await fillAndSubmit(wrapper, { password: 'short' });

      expect(wrapper.emitted('error')).toEqual([['Password must be at least 8 characters']]);
      expect(wrapper.emitted('signin-required')).toBeUndefined();
      expect(wrapper.find('[data-testid="invite-signup-error"]').exists()).toBe(true);
    });

    it('does not emit signin-required on message text alone', async () => {
      // Regression (#3856): the signal is error_type, never the message.
      getGlobalAxiosMock()
        .onPost(SIGNUP_URL)
        .reply(422, { error: 'An account already exists with this email' });
      const wrapper = mountForm();

      await fillAndSubmit(wrapper);

      expect(wrapper.emitted('signin-required')).toBeUndefined();
      expect(wrapper.emitted('error')).toHaveLength(1);
    });
  });

  it('does not post when the password confirmation differs', async () => {
    const wrapper = mountForm();

    await fillAndSubmit(wrapper, { password: 'pw12345678', confirm: 'pw1234567x' });

    expect(signupPosts()).toHaveLength(0);
    expect(wrapper.emitted()).not.toHaveProperty('signin-required');
    expect(wrapper.emitted()).not.toHaveProperty('success');
  });
});

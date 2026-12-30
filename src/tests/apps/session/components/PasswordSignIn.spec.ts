// src/tests/apps/session/components/PasswordSignIn.spec.ts
import PasswordlessFirstSignIn from '@/apps/session/components/PasswordlessFirstSignIn.vue';
import SignInForm from '@/apps/session/components/SignInForm.vue';
import { useJurisdictionStore } from '@/shared/stores/jurisdictionStore';
import { useAuthStore } from '@/shared/stores/authStore';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { dropFocus } from '@tests/utils/dropFocus';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { AxiosError, type InternalAxiosRequestConfig } from 'axios';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

enableAutoUnmount(afterEach);

const REJECTED = {
  error: 'Check your email and password.',
  code: 'invalid_credentials',
  code_scope: 'credential',
};

/** Offer a second region, as a multi-region site does. */
function enableRegions() {
  const sites = ['US', 'EU'].map((identifier) => ({
    identifier,
    display_name_i18n_key: identifier,
    domain: identifier.toLowerCase() + '.example.com',
  }));
  const store = useJurisdictionStore();
  store.enabled = true;
  store.currentJurisdiction = sites[0];
  store.jurisdictions = sites;
  return store;
}

describe.each(['standalone', 'tabbed'])('%s password sign-in', (variant) => {
  beforeEach(() => {
    // jsdom has no viewport. Playwright checks the actual scroll positions.
    HTMLElement.prototype.scrollIntoView = vi.fn();
  });

  afterEach(() => {
    delete (HTMLElement.prototype as Partial<HTMLElement>).scrollIntoView;
    vi.restoreAllMocks();
  });

  async function submit(loseFocus = true) {
    captureAppLogs();
    const { pinia, api, axiosMock } = await setupTestPinia({ mountApp: false });
    vi.spyOn(useAuthStore(), 'refresh').mockResolvedValue('applied');
    let rejectSignIn!: (status?: number, data?: object) => void;
    axiosMock!.onPost('/auth/login').reply(
      (requestConfig) =>
        new Promise((_resolve, reject) => {
          const config = requestConfig as InternalAxiosRequestConfig;
          // The class the error classifier checks for. The adapter's own
          // error comes from another copy of axios, which loses the body.
          rejectSignIn = (status = 401, data = REJECTED) =>
            reject(
              new AxiosError('Refused', AxiosError.ERR_BAD_REQUEST, config, undefined, {
                status,
                statusText: '',
                headers: {},
                config,
                data,
              })
            );
        })
    );

    const global = { plugins: [pinia, createTestI18n()], provide: { api } };
    const wrapper =
      variant === 'standalone'
        ? mount(SignInForm, { global, attachTo: document.body })
        : mount(PasswordlessFirstSignIn, {
            global,
            attachTo: document.body,
            props: { initialMode: 'password' },
          });
    const form = wrapper.get('form');
    const email = form.get<HTMLInputElement>('input[name="email"]');
    await email.setValue('reader@example.invalid');
    const status = form.find('[aria-live="polite"]');
    form.get<HTMLButtonElement>('button[type="submit"]').element.focus();
    await form.trigger('submit');
    await flushPromises();
    if (loseFocus) dropFocus();
    return { form, email, rejectSignIn, status };
  }

  it('returns to the first field described by the error once controls are enabled', async () => {
    const { form, email, rejectSignIn } = await submit();
    rejectSignIn();
    await flushPromises();
    expect(form.get('#signin-error').attributes('role')).toBe('alert');
    expect(email.attributes('aria-describedby')).toBe('signin-error');
    expect(email.element.value).toBe('reader@example.invalid');
    expect(document.activeElement).toBe(email.element);
  });

  it('offers another site after rejected credentials only when regional navigation is available', async () => {
    const { form, rejectSignIn } = await submit();
    const store = enableRegions();
    const hint = () => form.find('[data-testid="signin-region-hint"]');
    expect(hint().exists()).toBe(false);
    rejectSignIn();
    await flushPromises();
    expect(hint().get('details p').text()).toBe('web.login.current_region');
    expect(hint().get('a').text()).toContain('eu.example.com');
    expect(hint().get('a').attributes('href')).toBe('https://eu.example.com/signin');
    store.enabled = false;
    await flushPromises();
    expect(hint().exists()).toBe(false);
  });

  it.each([
    ['an outage', 503, { error: 'Try again shortly.' }],
    ['a rate limit', 429, { error: 'Too many attempts.' }],
    [
      'an unverified account',
      403,
      { error: 'Verify your account.', code: 'account_unverified', code_scope: 'credential' },
    ],
    [
      'an unverified account that gets no email',
      401,
      { error: 'Not verified.', code: 'account_unverified', code_scope: 'credential' },
    ],
    [
      'a suspended account',
      401,
      { error: 'Suspended.', code: 'suspended_credentials', code_scope: 'credential' },
    ],
  ])('does not suggest another site after %s', async (_label, status, body) => {
    const { form, rejectSignIn } = await submit();
    enableRegions();
    rejectSignIn(status, body);
    await flushPromises();
    expect(form.get('#signin-error').text()).toBe(body.error);
    expect(form.find('[data-testid="signin-region-hint"]').exists()).toBe(false);
  });

  it('also returns to email if a fast response leaves the submit button focused', async () => {
    const { form, email, rejectSignIn } = await submit(false);
    expect(document.activeElement).toBe(form.get('button[type="submit"]').element);
    rejectSignIn();
    await flushPromises();
    expect(document.activeElement).toBe(email.element);
  });

  it('updates the same live region during and after submission', async () => {
    const { form, status, rejectSignIn } = await submit();
    const processing = form.get('[aria-live="polite"]');
    expect(processing.text()).not.toBe('');
    rejectSignIn();
    await flushPromises();
    expect(status.exists()).toBe(true);
    expect(processing.element).toBe(status.element);
    expect(form.get('[aria-live="polite"]').element).toBe(status.element);
    expect(status.text()).toBe('');
  });

  it('leaves focus on a control chosen while the request was pending', async () => {
    const { rejectSignIn } = await submit();
    const other = document.body.appendChild(document.createElement('button'));
    try {
      other.focus();
      rejectSignIn();
      await flushPromises();
      expect(document.activeElement).toBe(other);
    } finally {
      other.remove();
    }
  });
});

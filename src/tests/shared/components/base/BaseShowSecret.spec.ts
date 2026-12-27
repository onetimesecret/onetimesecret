// src/tests/shared/components/base/BaseShowSecret.spec.ts
//
// The skeleton is for the secret fetch, not the reveal. It used to replace the
// whole page whenever a request was in flight, so every reveal unmounted the
// confirmation form: the form's is-submitting state (disabled button,
// "Submitting...") could never render, and each failed reveal handed back a
// freshly mounted form.
//
// The secret store is a singleton, so a visitor who opens a second secret link
// in the same tab mounts this component with the first secret's record still
// in the store. The fetch has to put that record out of sight, or the previous
// secret shows under the new URL: until the response arrives, and for good
// when the response is a 404.

import SecretRevealLayout from '@/apps/secret/layouts/SecretRevealLayout.vue';
import BaseShowSecret from '@/shared/components/base/BaseShowSecret.vue';
import { useSecretStore } from '@/shared/stores/secretStore';
import { hasUnrecoverableContent } from '@/utils/unrecoverableContent';
import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount } from '@vue/test-utils';
import axios from 'axios';
import { defineComponent, h, onMounted } from 'vue';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { captureAppLogs } from '@/tests/utils/appLogs';

vi.mock('vue-i18n', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-i18n')>()),
  useI18n: () => ({ t: (key: string) => key }),
}));

vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  onBeforeRouteUpdate: vi.fn(),
}));

const record = { identifier: 'abc123', has_passphrase: false, verification: true };
const details = { show_secret: false, is_owner: false };

let formMounts = 0;

// Stands in for SecretConfirmationForm: counts its mounts and exposes the
// slot props the real form binds to.
const FormProbe = defineComponent({
  props: { isLoading: Boolean, error: { type: String, default: '' } },
  emits: ['confirm'],
  setup(props, { emit }) {
    onMounted(() => formMounts++);
    return () =>
      h('div', [
        h('button', {
          'data-testid': 'probe-submit',
          disabled: props.isLoading,
          onClick: () => emit('confirm'),
        }),
        props.error ? h('p', { 'data-testid': 'probe-error' }, props.error) : null,
      ]);
  },
});

const skeletonStub = { SecretSkeleton: { template: '<div data-testid="skeleton" />' } };

const slots = {
  confirmation: ({ isLoading, error, onConfirm }: Record<string, any>) =>
    h(FormProbe, { isLoading, error, onConfirm: () => onConfirm('') }),
  reveal: ({ record }: Record<string, any>) =>
    h('p', { 'data-testid': 'revealed' }, record.identifier),
  unknown: () => h('h1', { 'data-testid': 'unknown', tabindex: -1 }),
};

function deferred<T = never>() {
  let resolve!: (value: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

// The 404 the API answers for a consumed, expired or unknown secret.
function notFound() {
  return new axios.AxiosError('Not Found', '404', undefined, undefined, {
    status: 404,
    statusText: 'Not Found',
    data: { error: 'Not Found' },
    headers: {},
    config: {} as any,
  });
}

async function mountLoaded(attachTo?: HTMLElement) {
  const wrapper = mount(BaseShowSecret, {
    attachTo,
    props: { secretIdentifier: 'abc123', siteHost: 'example.com' },
    global: {
      plugins: [createTestingPinia({ createSpy: vi.fn, stubActions: true })],
      stubs: skeletonStub,
    },
    slots,
  });
  const store = useSecretStore();
  // The fetch on mount has already started against the stubbed action; settle
  // it, then load the record the way the real fetch would.
  await flushPromises();
  store.record = record as never;
  store.details = details as never;
  await flushPromises();
  return { wrapper, store };
}

// Mounts the view for `secretIdentifier` with a previous, revealed secret
// still in the store and its fetch pending. Real store actions, so the fetch
// can clear what the last page left behind; only the request is replaced.
async function mountAfterPrevious(secretIdentifier: string) {
  const pinia = createTestingPinia({ createSpy: vi.fn, stubActions: false });
  const store = useSecretStore(pinia);
  store.record = { ...record, identifier: 'previous' } as never;
  store.details = { show_secret: true, is_owner: false } as never;
  // Typed like the other overrides: a Promise<never> fits any return type.
  // Completion is signalled with resolve(undefined as never) after the test
  // has put the record in the store by hand.
  const fetching = deferred();
  store.fetch = vi.fn(() => fetching.promise);

  const wrapper = mount(BaseShowSecret, {
    props: { secretIdentifier, siteHost: 'example.com' },
    global: { plugins: [pinia], stubs: skeletonStub },
    slots,
  });
  await flushPromises();
  expect(store.fetch).toHaveBeenCalledWith(secretIdentifier);
  return { wrapper, store, fetching };
}

describe('BaseShowSecret while the secret is loading', () => {
  beforeEach(() => {
    formMounts = 0;
    captureAppLogs();
  });

  it('keeps one named main landmark around the confirmation and revealed content', async () => {
    const wrapper = mount(SecretRevealLayout, {
      global: {
        plugins: [createTestingPinia({ createSpy: vi.fn, stubActions: true })],
        stubs: { ...skeletonStub, BrandedHeader: true, BrandedFooter: true },
      },
      slots: {
        default: () =>
          h(BaseShowSecret, { secretIdentifier: 'abc123', siteHost: 'example.com' }, slots),
      },
    });
    const store = useSecretStore();
    const expectMain = (testId: string) => {
      const landmarks = wrapper.findAll('main, [role="main"]');
      expect(landmarks).toHaveLength(1);
      expect(landmarks[0].attributes('aria-label')).toBe('web.secrets.secret_viewing_page');
      expect(landmarks[0].find(`[data-testid="${testId}"]`).exists()).toBe(true);
    };

    try {
      expectMain('skeleton');
      await flushPromises();
      store.record = record as never;
      store.details = details as never;
      await flushPromises();
      expectMain('probe-submit');

      store.record = { ...record, secret_value: 'example' } as never;
      store.details = { ...details, show_secret: true } as never;
      await flushPromises();
      expectMain('revealed');
    } finally {
      wrapper.unmount();
    }
  });

  it('shows the skeleton while the secret itself is loading', () => {
    // Asserted before the stubbed fetch settles: loading, and no record yet.
    const wrapper = mount(BaseShowSecret, {
      props: { secretIdentifier: 'abc123', siteHost: 'example.com' },
      global: {
        plugins: [createTestingPinia({ createSpy: vi.fn, stubActions: true })],
        stubs: skeletonStub,
      },
    });

    expect(wrapper.find('[data-testid="skeleton"]').exists()).toBe(true);
  });

  it('shows the skeleton, not the previous secret, while another secret loads', async () => {
    const { wrapper, store, fetching } = await mountAfterPrevious('next');

    expect(wrapper.find('[data-testid="revealed"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="probe-submit"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="skeleton"]').exists()).toBe(true);

    store.record = { ...record, identifier: 'next' } as never;
    store.details = details as never;
    fetching.resolve(undefined as never);
    await flushPromises();

    expect(wrapper.find('[data-testid="skeleton"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="revealed"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="probe-submit"]').exists()).toBe(true);
  });

  it('shows the unknown view, not the previous secret, when the other secret is gone', async () => {
    const { wrapper, fetching } = await mountAfterPrevious('gone');

    fetching.reject(notFound());
    await flushPromises();

    expect(wrapper.find('[data-testid="revealed"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="unknown"]').exists()).toBe(true);
  });
});

describe('BaseShowSecret while a reveal is in flight', () => {
  beforeEach(() => {
    formMounts = 0;
    captureAppLogs();
  });

  it.each([false, true])('replaces a stale preview on a reveal 404 (moved focus: %s)', async (moved) => {
    const { wrapper, store } = await mountLoaded(document.body);
    const elsewhere = document.body.appendChild(document.createElement('button'));
    try {
      const pending = deferred();
      store.reveal = vi.fn(() => pending.promise);
      const submit = wrapper.get<HTMLButtonElement>('[data-testid="probe-submit"]');
      submit.element.focus();
      await submit.trigger('click');
      if (moved) elsewhere.focus();
      pending.reject(notFound());
      await flushPromises();

      expect(wrapper.find('[data-testid="probe-submit"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="probe-error"]').exists()).toBe(false);
      const heading = wrapper.get('[data-testid="unknown"]');
      expect(document.activeElement).toBe(moved ? elsewhere : heading.element);
      expect(store.fetch).toHaveBeenCalledTimes(1);
      expect(store.reveal).toHaveBeenCalledTimes(1);
    } finally {
      wrapper.unmount();
      elsewhere.remove();
    }
  });

  it('keeps a successful reveal visible if a late 404 arrives', async () => {
    const { wrapper, store } = await mountLoaded();
    try {
      const pending = deferred();
      store.reveal = vi.fn(() => pending.promise);
      await wrapper.get('[data-testid="probe-submit"]').trigger('click');
      store.record = { ...record, secret_value: 'example' } as never;
      store.details = { ...details, show_secret: true } as never;
      pending.reject(notFound());
      await flushPromises();

      expect(wrapper.find('[data-testid="revealed"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="unknown"]').exists()).toBe(false);
    } finally {
      wrapper.unmount();
    }
  });

  it('keeps the form mounted and disabled during the reveal, and shows the error on it', async () => {
    const { wrapper, store } = await mountLoaded();
    expect(formMounts).toBe(1);

    const pending = deferred();
    store.reveal = vi.fn(() => pending.promise);
    await wrapper.find('[data-testid="probe-submit"]').trigger('click');

    expect(store.reveal).toHaveBeenCalledTimes(1);
    expect(wrapper.find('[data-testid="skeleton"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="probe-submit"]').attributes('disabled')).toBeDefined();

    pending.reject(new Error('Cannot verify when logged in'));
    await flushPromises();

    expect(formMounts).toBe(1);
    expect(wrapper.find('[data-testid="probe-submit"]').attributes('disabled')).toBeUndefined();
    expect(wrapper.find('[data-testid="probe-error"]').exists()).toBe(true);
  });
});

describe('BaseShowSecret while the revealed value is on screen', () => {
  beforeEach(() => {
    formMounts = 0;
    captureAppLogs();
  });

  // The reveal destroys the secret server-side, so an automatic reload of this
  // page (src/utils/preloadError.ts on a failed lazy chunk) would show "viewed
  // or expired" and lose the only copy. The page marks itself for as long as
  // the value is on screen.
  it('refuses automatic reloads from the reveal until the page unmounts', async () => {
    const { wrapper, store } = await mountLoaded();
    expect(hasUnrecoverableContent()).toBe(false);

    store.record = { ...record, secret_value: 'the plaintext' } as never;
    store.details = { ...details, show_secret: true } as never;
    await flushPromises();

    expect(wrapper.find('[data-testid="revealed"]').exists()).toBe(true);
    expect(hasUnrecoverableContent()).toBe(true);

    wrapper.unmount();
    expect(hasUnrecoverableContent()).toBe(false);
  });

  // The server destroys the secret when it receives the reveal request, so the
  // mark has to be up for the whole round trip, not only once the value is on
  // screen: a chunk that fails during the request would otherwise reload the
  // page onto "viewed or expired" with the plaintext still in flight.
  it('marks from the moment the reveal request goes out, before the value arrives', async () => {
    const { wrapper, store } = await mountLoaded();

    const pending = deferred();
    store.reveal = vi.fn(() => pending.promise);
    await wrapper.find('[data-testid="probe-submit"]').trigger('click');
    expect(hasUnrecoverableContent()).toBe(true);

    // Settled without a value (wrong passphrase): nothing to protect.
    pending.reject(new Error('Cannot verify when logged in'));
    await flushPromises();
    expect(hasUnrecoverableContent()).toBe(false);

    // Settled with a value: the mark carries over from the request to the screen.
    const again = deferred();
    store.reveal = vi.fn(() => again.promise);
    await wrapper.find('[data-testid="probe-submit"]').trigger('click');
    expect(hasUnrecoverableContent()).toBe(true);
    store.record = { ...record, secret_value: 'the plaintext' } as never;
    again.resolve(undefined as never);
    await flushPromises();
    expect(hasUnrecoverableContent()).toBe(true);

    wrapper.unmount();
    expect(hasUnrecoverableContent()).toBe(false);
  });
});

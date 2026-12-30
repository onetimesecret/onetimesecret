import ShowSecret from '@/apps/secret/reveal/canonical/ShowSecret.vue';
import { mockSecretResponse, mockSecretRevealed } from '@tests/fixtures/receipt.fixture';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { AxiosError, type InternalAxiosRequestConfig } from 'axios';
import { afterEach, expect, it, vi } from 'vitest';

vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  onBeforeRouteUpdate: vi.fn(),
}));

enableAutoUnmount(afterEach);
afterEach(() => {
  vi.unstubAllGlobals();
});

it.each([200, 404, 503])('keeps Help open through a delayed Reveal (%i)', async (status) => {
  captureAppLogs();
  // Headless UI observes the dialog panel even in jsdom.
  vi.stubGlobal('ResizeObserver', class {
    observe() {}
    unobserve() {}
    disconnect() {}
  });
  const { api, axiosMock, pinia } = await setupTestPinia();
  const requests = axiosMock!;
  const secretIdentifier = mockSecretResponse.record.identifier;
  const endpoint = `/api/v3/guest/secret/${secretIdentifier}`;
  requests.onGet(endpoint).replyOnce(200, {
    ...mockSecretResponse,
    record: { ...mockSecretResponse.record, verification: false, secret_value: undefined },
  });
  let finish!: () => void;
  const pending = new Promise<void>((resolve) => {
    finish = resolve;
  });
  requests.onPost(`${endpoint}/reveal`).replyOnce(async (request) => {
    await pending;
    if (status === 200) {
      return [
        status,
        {
          ...mockSecretRevealed,
          record: { ...mockSecretRevealed.record, verification: false },
        },
      ] as [number, typeof mockSecretRevealed];
    }
    const config = request as InternalAxiosRequestConfig;
    throw new AxiosError('Unavailable', String(status), config, null, {
      status,
      statusText: 'Unavailable',
      headers: {},
      config,
      data: {},
    });
  });
  const wrapper = mount(ShowSecret, {
    attachTo: document.body,
    props: { secretIdentifier, siteHost: 'example.test' },
    global: {
      plugins: [pinia, createTestI18n()],
      provide: { api },
      stubs: {
        FooterAttribution: true,
        OIcon: true,
        RouterLink: true,
        SecretSkeleton: true,
        transition: false,
      },
    },
  });
  await flushPromises();
  await wrapper.get('form').trigger('submit');
  const help = wrapper.get<HTMLButtonElement>('[data-testid="secret-help-modal-trigger"]').element;
  help.focus();
  help.click();
  const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]');
  await vi.waitFor(() => expect(dialog()?.contains(document.activeElement)).toBe(true));
  const original = dialog()!;
  const close = original.querySelectorAll('button')[1];
  close.focus();

  finish();
  await flushPromises();
  expect(dialog() === original).toBe(true);
  expect(document.activeElement === close).toBe(true);
  expect(wrapper.find('[data-testid="secret-content"]').exists()).toBe(false);
  if (status !== 503) {
    expect(wrapper.get<HTMLButtonElement>('[type="submit"]').element.disabled).toBe(true);
  }
  close.click();
  await vi.waitFor(() => expect(dialog()).toBeNull());
  await flushPromises();

  if (status === 503) {
    expect(document.activeElement).toBe(help);
    expect(wrapper.get('[role="alert"]').text()).toBeTruthy();
  } else {
    expect(wrapper.find('form').exists()).toBe(false);
    expect(wrapper.find('[data-testid="secret-content"]').exists()).toBe(status === 200);
    expect(document.activeElement).toBe(wrapper.get('h1').element);
  }
  expect(requests.history.post).toHaveLength(1);
});

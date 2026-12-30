import Branded from '@/apps/secret/reveal/branded/ShowSecret.vue';
import Canonical from '@/apps/secret/reveal/canonical/ShowSecret.vue';
import { mockSecretResponse } from '@tests/fixtures/receipt.fixture';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { AxiosError, type InternalAxiosRequestConfig } from 'axios';
import { afterEach, describe, expect, it, vi } from 'vitest';

vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  onBeforeRouteUpdate: vi.fn(),
}));

enableAutoUnmount(afterEach);

const preview = {
  ...mockSecretResponse,
  record: { ...mockSecretResponse.record, verification: false, secret_value: undefined },
};
const secretIdentifier = preview.record.identifier;
const endpoint = `/api/v3/guest/secret/${secretIdentifier}`;
const retry = '[data-testid="secret-load-retry"]';
const reveal = '[data-testid="secret-reveal-submit"]';

describe.each([
  ['canonical', Canonical, 'h1'],
  ['branded', Branded, 'h2'],
] as const)('%s preview retry', (_, Screen, heading) => {
  async function visit() {
    captureAppLogs();
    const { api, axiosMock, pinia } = await setupTestPinia();
    const requests = axiosMock!;
    requests.onGet(endpoint).networkErrorOnce();
    const wrapper = mount(Screen, {
      attachTo: document.body,
      props: {
        secretIdentifier,
        siteHost: 'example.test',
        displayDomain: 'example.test',
        domainId: 'example',
      },
      global: {
        plugins: [pinia, createTestI18n()],
        provide: { api },
        stubs: {
          BrandedHero: true,
          FooterAttribution: true,
          NeedHelpModal: true,
          OIcon: true,
          RouterLink: true,
          SecretSkeleton: true,
        },
      },
    });
    await flushPromises();
    expect(wrapper.find(reveal).exists()).toBe(false);
    expect(wrapper.get('[role="alert"]').text()).toBeTruthy();
    wrapper.get<HTMLButtonElement>(retry).element.focus();
    return { wrapper, requests };
  }

  it.each([false, true])('retries only the preview (focus moved: %s)', async (moved) => {
    const { wrapper, requests } = await visit();
    let finish!: (result: [number, typeof preview]) => void;
    const pending = new Promise<[number, typeof preview]>((resolve) => {
      finish = resolve;
    });
    requests.onGet(endpoint).replyOnce(() => pending);
    const elsewhere = document.body.appendChild(document.createElement('button'));
    try {
      // Two activations before Vue replaces the button still mean one read.
      const button = wrapper.get<HTMLButtonElement>(retry).element;
      button.click();
      button.click();
      await flushPromises();
      expect(wrapper.find(retry).exists()).toBe(false);
      if (moved) elsewhere.focus();
      finish([200, preview]);
      await flushPromises();

      expect(requests.history.get.map((read) => read.url)).toEqual([endpoint, endpoint]);
      expect(requests.history.post).toHaveLength(0);
      expect(wrapper.find(reveal).exists()).toBe(true);
      expect(wrapper.find(retry).exists()).toBe(false);
      expect(document.activeElement).toBe(moved ? elsewhere : wrapper.get(heading).element);
    } finally {
      elsewhere.remove();
    }
  });

  it('offers another retry after an incomplete preview and stops on a 404', async () => {
    const { wrapper, requests } = await visit();
    requests.onGet(endpoint).replyOnce(200, { record: preview.record });
    await wrapper.get(retry).trigger('click');
    await flushPromises();
    expect(wrapper.get('[role="alert"]').text()).toBeTruthy();
    expect(document.activeElement).toBe(wrapper.get(retry).element);

    // The classifier needs an AxiosError instance for the HTTP status.
    requests.onGet(endpoint).replyOnce((request) => {
      const config = request as InternalAxiosRequestConfig;
      return Promise.reject(
        new AxiosError('Not Found', '404', config, null, {
          status: 404,
          statusText: 'Not Found',
          headers: {},
          config,
          data: {},
        })
      );
    });
    await wrapper.get(retry).trigger('click');
    await flushPromises();
    expect(requests.history.get).toHaveLength(3);
    expect(requests.history.post).toHaveLength(0);
    expect(wrapper.find(retry).exists()).toBe(false);
    expect(wrapper.find(reveal).exists()).toBe(false);
    expect(document.activeElement).toBe(wrapper.get(heading).element);
  });
});

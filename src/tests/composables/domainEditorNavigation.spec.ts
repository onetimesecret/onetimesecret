// src/tests/composables/domainEditorNavigation.spec.ts

import { useBranding } from '@/shared/composables/useBranding';
import { useEmailConfig } from '@/shared/composables/useEmailConfig';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { AxiosError, AxiosHeaders } from 'axios';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const push = vi.fn();
const fetchSettings = vi.fn();
const patchEmailConfig = vi.fn();

vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  useRouter: () => ({ push }),
}));
vi.mock('@/shared/stores/brandStore', () => ({
  useBrandStore: () => ({ getSettings: () => ({}), fetchSettings }),
}));
vi.mock('@/shared/stores/domainsStore', () => ({
  useDomainsStore: () => ({
    domains: [{ extid: 'dm-test' }],
    getEmailConfig: async () => ({
      from_name: 'Sender', from_address: 'sender@example.com', enabled: true, created_at: new Date(0),
    }),
    patchEmailConfig,
  }),
}));
vi.mock('@/shared/stores', () => ({
  useNotificationsStore: () => ({ show: vi.fn() }),
}));

function mountEditor<T>(setupEditor: () => T) {
  let editor!: T;
  const wrapper = mount(
    {
      setup() {
        editor = setupEditor();
        return () => null;
      },
    },
    { global: { plugins: [createTestI18n()] } }
  );
  return { editor, wrapper };
}

const notFound = () =>
  new AxiosError('HTTP 404', '404', undefined, undefined, {
    status: 404,
    statusText: 'Not Found',
    headers: {},
    config: { headers: new AxiosHeaders() },
    data: { error: 'Not Found' },
  });

enableAutoUnmount(afterEach);

describe('domain editor navigation', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
    captureAppLogs();
  });

  describe.each(['Brand', 'Email Sending'])('%s', (page) => {
    const start = async () => {
      if (page === 'Brand') {
        const { editor, wrapper } = mountEditor(() => useBranding('dm-test'));
        editor.initialize();
        return wrapper;
      }
      const { editor, wrapper } = mountEditor(() => useEmailConfig('dm-test'));
      await editor.initialize();
      editor.formState.value.from_name = 'Updated sender';
      void editor.saveConfig();
      return wrapper;
    };

    const request = page === 'Brand' ? fetchSettings : patchEmailConfig;
    it('does not redirect when the request returns 404 after leaving', async () => {
      let reject!: (reason: unknown) => void;
      request.mockReturnValueOnce(new Promise((_, fail) => (reject = fail)));
      const previous = await start();
      expect(request).toHaveBeenCalledOnce();
      previous.unmount();
      reject(notFound());
      await flushPromises();
      expect(push).not.toHaveBeenCalled();
    });

    it('redirects when the request returns 404 with the editor still open', async () => {
      request.mockRejectedValueOnce(notFound());
      await start();
      await flushPromises();
      expect(push).toHaveBeenCalledExactlyOnceWith({ name: 'NotFound' });
    });
  });

  it('uses the named 404 route for missing settings while Brand is open', async () => {
    fetchSettings.mockResolvedValueOnce(null);
    const { editor } = mountEditor(() => useBranding('dm-test'));
    editor.initialize();
    await flushPromises();
    expect(push).toHaveBeenCalledExactlyOnceWith({ name: 'NotFound' });
  });

  it('ignores a missing settings result after leaving Brand', async () => {
    fetchSettings.mockResolvedValueOnce(null);
    const { editor, wrapper } = mountEditor(() => useBranding('dm-test'));
    editor.initialize();
    wrapper.unmount();
    await flushPromises();
    expect(push).not.toHaveBeenCalled();
  });
});

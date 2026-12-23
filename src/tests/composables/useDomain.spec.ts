// src/tests/composables/useDomain.spec.ts

import { useDomain } from '@/shared/composables/useDomain';
import { AxiosError, AxiosHeaders } from 'axios';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { flushPromises, mount } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent, h } from 'vue';

const mockPush = vi.fn();
vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  useRouter: () => ({ push: mockPush }),
}));

const mockGetDomain = vi.fn();
const mockShow = vi.fn();
vi.mock('@/shared/stores', () => ({
  useDomainsStore: () => ({ getDomain: mockGetDomain }),
  useNotificationsStore: () => ({ show: mockShow }),
}));

vi.mock('@/shared/stores/bootstrapStore', () => ({
  useBootstrapStore: () => ({ regions: null, organization: null, cust: null }),
}));

const httpError = (status: number) =>
  new AxiosError(`HTTP ${status}`, String(status), undefined, undefined, {
    status,
    statusText: '',
    headers: {},
    config: { headers: new AxiosHeaders() },
    data: { error: `HTTP ${status}` },
  });

const record = { extid: 'dm-test-extid', verified: false };

const mountWithDomain = () => {
  let api!: ReturnType<typeof useDomain>;
  const wrapper = mount(
    defineComponent({
      setup() {
        api = useDomain('dm-test-extid');
        return () => h('div');
      },
    }),
    { global: { plugins: [createTestI18n()] } }
  );
  return { wrapper, api: () => api };
};

// The verify page polls with `refresh`. Transient failures stay quiet so the
// next poll can retry; a domain that is gone ends the page.
describe('useDomain background refresh', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });

  // RISK-2026-09-19-04: the poll is a timer, not a person. The first load is
  // navigation and stays an ordinary request.
  it('declares a refresh passive and the first load ordinary', async () => {
    const { api } = mountWithDomain();
    mockGetDomain.mockResolvedValue({ record, details: {} });

    await api().initialize();
    await api().refresh();
    await api().initialize();

    expect(mockGetDomain.mock.calls).toEqual([
      ['dm-test-extid', undefined],
      ['dm-test-extid', { passive: true }],
      ['dm-test-extid', undefined],
    ]);
  });

  it.each([404, 403, 422])('leaves the page when the domain is unavailable (%s)', async (status) => {
    const { api } = mountWithDomain();
    mockGetDomain.mockResolvedValueOnce({ record, details: {} });
    await api().initialize();

    mockGetDomain.mockRejectedValueOnce(httpError(status));
    expect(await api().refresh()).toBeUndefined();
    await flushPromises();

    expect(mockPush).toHaveBeenCalledWith({ name: 'NotFound' });
    expect(mockShow).not.toHaveBeenCalled();
  });

  it('keeps the record and stays quiet on a transient failure', async () => {
    // A technical failure is still logged, just not shown.
    const logs = captureAppLogs();
    const { api } = mountWithDomain();
    mockGetDomain.mockResolvedValueOnce({ record, details: {} });
    await api().initialize();

    mockGetDomain.mockRejectedValueOnce(httpError(503));
    expect(await api().refresh()).toBeUndefined();
    await flushPromises();

    expect(mockPush).not.toHaveBeenCalled();
    expect(mockShow).not.toHaveBeenCalled();
    expect(api().domain.value).toEqual(record);
    expect(logs.error).toHaveBeenCalledTimes(1);
  });

  it('does not navigate for a read that outlives the page', async () => {
    const { wrapper, api } = mountWithDomain();
    let reject!: (e: unknown) => void;
    mockGetDomain.mockReturnValueOnce(new Promise((_, r) => (reject = r)));
    const pending = api().refresh();

    wrapper.unmount();
    reject(httpError(404));
    await pending;
    await flushPromises();

    expect(mockPush).not.toHaveBeenCalled();
  });
});

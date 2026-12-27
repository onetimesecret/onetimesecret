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
const mockDeleteDomain = vi.fn();
const mockShow = vi.fn();
vi.mock('@/shared/stores', () => ({
  useDomainsStore: () => ({ getDomain: mockGetDomain, deleteDomain: mockDeleteDomain }),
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
describe('useDomain', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });

  it('dismisses only the last failed load when Reload succeeds', async () => {
    captureAppLogs();
    const { api } = mountWithDomain();
    const first = vi.fn();
    const second = vi.fn();
    mockShow.mockReturnValueOnce(first).mockReturnValueOnce(second);
    mockGetDomain
      .mockRejectedValueOnce(httpError(503))
      .mockRejectedValueOnce(httpError(503))
      .mockResolvedValue({ record, details: {} });

    await api().initialize();
    await api().initialize();
    expect(api().error.value?.code).toBe(503);
    expect(mockShow).toHaveBeenCalledTimes(2);
    expect(first).not.toHaveBeenCalled();
    expect(second).not.toHaveBeenCalled();

    expect(await api().initialize()).toBe(true);
    expect(second).toHaveBeenCalledTimes(1);
    expect(api().error.value).toBeNull();
    await api().initialize();
    expect(second).toHaveBeenCalledTimes(1);
  });

  it('keeps the load warning when a retry finishes after leaving the page', async () => {
    captureAppLogs();
    const { wrapper, api } = mountWithDomain();
    const dismiss = vi.fn();
    mockShow.mockReturnValueOnce(dismiss);
    mockGetDomain
      .mockRejectedValueOnce(httpError(503))
      .mockResolvedValueOnce({ record, details: {} });

    await api().initialize();
    const retry = api().initialize();
    wrapper.unmount();

    expect(await retry).toBe(false);
    expect(dismiss).not.toHaveBeenCalled();
  });

  it('keeps a failed removal visible when a domain read succeeds', async () => {
    captureAppLogs();
    const { api } = mountWithDomain();
    const dismiss = vi.fn();
    mockShow.mockReturnValueOnce(dismiss);
    mockDeleteDomain.mockRejectedValueOnce(httpError(503));
    mockGetDomain.mockResolvedValueOnce({ record, details: {} });

    await api().remove();
    expect(mockShow).toHaveBeenCalledOnce();
    expect(await api().initialize()).toBe(true);
    expect(dismiss).not.toHaveBeenCalled();
    expect(api().error.value?.code).toBe(503);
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

  // The verify page refetches after a check while a poll may still be in
  // flight. The poll was asked first, so its answer is the older one.
  describe('reads that finish out of order', () => {
    const deferred = () => {
      let resolve!: (value: unknown) => void;
      const promise = new Promise((r) => (resolve = r));
      return { promise, resolve };
    };
    const stale = { record: { ...record, verified: false }, details: { from: 'poll' } };
    const fresh = { record: { ...record, verified: true }, details: { from: 'refetch' } };

    it('keeps the newer read when the older one resolves last', async () => {
      const { api } = mountWithDomain();
      const poll = deferred();
      const refetch = deferred();
      mockGetDomain.mockReturnValueOnce(poll.promise).mockReturnValueOnce(refetch.promise);

      const polled = api().refresh();
      const refetched = api().initialize();

      refetch.resolve(fresh);
      expect(await refetched).toBe(true);
      expect(api().domain.value).toEqual(fresh.record);

      poll.resolve(stale);
      expect(await polled).toBe(false);
      expect(api().domain.value).toEqual(fresh.record);
      expect(api().details.value).toEqual(fresh.details);
    });

    it('keeps the newer read when the two resolve in the order asked', async () => {
      const { api } = mountWithDomain();
      const poll = deferred();
      const refetch = deferred();
      mockGetDomain.mockReturnValueOnce(poll.promise).mockReturnValueOnce(refetch.promise);

      const polled = api().refresh();
      const refetched = api().initialize();

      poll.resolve(stale);
      expect(await polled).toBe(false);
      expect(api().domain.value).toBeNull();
      expect(api().isInitialized.value).toBe(false);

      refetch.resolve(fresh);
      expect(await refetched).toBe(true);
      expect(api().domain.value).toEqual(fresh.record);
    });

    it('drops a read that resolves after the page is gone', async () => {
      const { wrapper, api } = mountWithDomain();
      const poll = deferred();
      mockGetDomain.mockReturnValueOnce(poll.promise);
      const polled = api().refresh();

      wrapper.unmount();
      poll.resolve(fresh);

      expect(await polled).toBe(false);
      expect(api().domain.value).toBeNull();
      expect(api().isInitialized.value).toBe(false);
    });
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

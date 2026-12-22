// src/tests/apps/secret/reveal/ReceiptLoadStates.spec.ts
//
// What the two routed receipt views show for each outcome of their one read:
// ShowReceipt (/receipt/:id) and BurnSecret (/receipt/:id/burn). The real
// composable, store and error classifier run here; only the response is mocked.

import BurnSecret from '@/apps/secret/reveal/BurnSecret.vue';
import ShowReceipt from '@/apps/secret/reveal/ShowReceipt.vue';
import UnknownReceipt from '@/apps/secret/reveal/UnknownReceipt.vue';
import ReceiptSkeleton from '@/shared/components/closet/ReceiptSkeleton.vue';
import {
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecordRaw,
  mockReceiptDetailsRaw,
  mockReceiptRecordRaw,
} from '@/tests/fixtures/receipt.fixture';
import { captureAppLogs } from '@/tests/utils/appLogs';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import {
  AxiosError,
  type AxiosInstance,
  type AxiosRequestConfig,
  type InternalAxiosRequestConfig,
} from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import type { Component } from 'vue';

import { createTestI18n, setupTestPinia } from '../../../setup';

const ID = mockReceiptRecordRaw.key;
// Nobody is signed in here, so the views read through the guest endpoint.
const ENDPOINT = `/api/v3/guest/receipt/${ID}`;
const ACTIVE = { record: mockReceiptRecordRaw, details: mockReceiptDetailsRaw };
// Shown with the load error on both views, and with nothing else.
const RETRY = '[data-testid="receipt-load-retry"]';

/**
 * Answers with a real AxiosError. The classifier recognises the class, and an
 * error the mock adapter builds itself is not an instance of it here, so a
 * plain `.reply(404)` would be classified as a technical failure.
 */
const refuse =
  (status: number, data: object = {}) =>
  (request: AxiosRequestConfig) => {
    const config = request as InternalAxiosRequestConfig;
    return Promise.reject(
      new AxiosError(`Request failed with status code ${status}`, 'ERR_BAD_RESPONSE', config, null, {
        status,
        statusText: '',
        headers: {},
        config,
        data,
      })
    );
  };

enableAutoUnmount(afterEach);

describe('receipt views: load states', () => {
  let api: AxiosInstance;
  let axiosMock: AxiosMockAdapter;
  let pinia: Awaited<ReturnType<typeof setupTestPinia>>['pinia'];

  /** URL of each receipt GET so far, in order. */
  const reads = () => axiosMock.history.get.map((request) => request.url);

  const mountView = (view: Component) =>
    mount(view, {
      props: { receiptIdentifier: ID },
      global: {
        plugins: [pinia, createTestI18n()],
        provide: { api },
        stubs: {
          BurnButtonForm: true,
          CopyButton: true,
          NeedHelpModal: true,
          OIcon: true,
          ReceiptFAQ: true,
          ReceiptSkeleton: true,
          SecretLink: true,
          StatusBadge: true,
          TimelineDisplay: true,
          UnknownReceipt: true,
        },
      },
    });

  /** Mounts the view and waits for its read to settle. */
  const visit = async (view: Component) => {
    const wrapper = mountView(view);
    await flushPromises();
    return wrapper;
  };

  /** Keeps the read open until `answer` is called. */
  const holdRead = () => {
    let answer!: (response: [number, object]) => void;
    const response = new Promise<[number, object]>((resolve) => {
      answer = resolve;
    });
    axiosMock.onGet(ENDPOINT).replyOnce(() => response);
    return answer;
  };

  beforeEach(async () => {
    const setup = await setupTestPinia();
    api = setup.api;
    axiosMock = setup.axiosMock as AxiosMockAdapter;
    pinia = setup.pinia;
  });

  describe('ShowReceipt', () => {
    const states = (wrapper: ReturnType<typeof mountView>) => ({
      skeleton: wrapper.findComponent(ReceiptSkeleton).exists(),
      receipt: wrapper.find('[data-testid="receipt-status"]').exists(),
      unavailable: wrapper.findComponent(UnknownReceipt).exists(),
      loadError: wrapper.find('[data-testid="receipt-load-error"]').exists(),
    });
    const only = (state: keyof ReturnType<typeof states>) => ({
      skeleton: false,
      receipt: false,
      unavailable: false,
      loadError: false,
      [state]: true,
    });

    it('shows the skeleton while the read is pending, then the receipt', async () => {
      const answer = holdRead();
      const wrapper = mountView(ShowReceipt);
      await flushPromises();
      expect(states(wrapper)).toEqual(only('skeleton'));

      answer([200, ACTIVE]);
      await flushPromises();

      expect(states(wrapper)).toEqual(only('receipt'));
      expect(reads()).toEqual([ENDPOINT]);
    });

    it.each([404, 410])('shows the unavailable page for a %s', async (status) => {
      axiosMock.onGet(ENDPOINT).reply(refuse(status, { error: 'Unknown receipt' }));

      const wrapper = await visit(ShowReceipt);

      expect(states(wrapper)).toEqual(only('unavailable'));
      expect(wrapper.find(RETRY).exists()).toBe(false);
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('shows the load error, not the unavailable page, for a 500', async () => {
      const logs = captureAppLogs();
      axiosMock.onGet(ENDPOINT).reply(refuse(500));

      const wrapper = await visit(ShowReceipt);

      expect(states(wrapper)).toEqual(only('loadError'));
      expect(wrapper.get('[data-testid="receipt-load-error"]').text()).toBe(
        'web.dashboard.fetch_error_description'
      );
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ type: 'technical', code: 500 })
      );
      // No automatic second attempt.
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('shows the load error when no response arrives', async () => {
      const logs = captureAppLogs();
      axiosMock.onGet(ENDPOINT).networkError();

      const wrapper = await visit(ShowReceipt);

      expect(states(wrapper)).toEqual(only('loadError'));
      expect(logs.error).toHaveBeenCalledWith(expect.objectContaining({ type: 'technical' }));
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('reads again when the user retries after a load error', async () => {
      captureAppLogs();
      axiosMock.onGet(ENDPOINT).replyOnce(refuse(500));
      const wrapper = await visit(ShowReceipt);
      expect(states(wrapper)).toEqual(only('loadError'));

      const answer = holdRead();
      await wrapper.get(RETRY).trigger('click');
      await flushPromises();
      expect(states(wrapper)).toEqual(only('skeleton'));
      answer([200, ACTIVE]);
      await flushPromises();

      expect(states(wrapper)).toEqual(only('receipt'));
      expect(reads()).toEqual([ENDPOINT, ENDPOINT]);
    });

    it('keeps the load error and the retry when the retry fails too', async () => {
      captureAppLogs();
      axiosMock.onGet(ENDPOINT).reply(refuse(500));
      const wrapper = await visit(ShowReceipt);

      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(states(wrapper)).toEqual(only('loadError'));
      expect(wrapper.find(RETRY).exists()).toBe(true);
      expect(reads()).toEqual([ENDPOINT, ENDPOINT]);
    });

    it('issues no read for the old receipt when its identifier prop changes', async () => {
      axiosMock.onGet(ENDPOINT).reply(200, ACTIVE);
      const wrapper = await visit(ShowReceipt);

      // The router mounts a new instance for another receipt (viewKey.spec.ts).
      // This one was created for ENDPOINT and has nothing else to load.
      await wrapper.setProps({ receiptIdentifier: 'another-receipt' });
      await flushPromises();

      expect(reads()).toEqual([ENDPOINT]);
      expect(states(wrapper)).toEqual(only('receipt'));
    });
  });

  describe('BurnSecret', () => {
    const states = (wrapper: ReturnType<typeof mountView>) => ({
      skeleton: wrapper.find('[role="status"]').exists(),
      form: wrapper.find('[data-testid="burn-page-submit"]').exists(),
      alert: wrapper.find('[role="alert"]').exists() ? wrapper.get('[role="alert"] p').text() : null,
    });

    it('shows the skeleton while the read is pending, then the burn form', async () => {
      const answer = holdRead();
      const wrapper = mountView(BurnSecret);
      await flushPromises();
      expect(states(wrapper)).toEqual({ skeleton: true, form: false, alert: null });

      answer([200, ACTIVE]);
      await flushPromises();

      expect(states(wrapper)).toEqual({ skeleton: false, form: true, alert: null });
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('shows when the secret was burned in place of the form for a destroyed receipt', async () => {
      axiosMock.onGet(ENDPOINT).reply(200, {
        record: { ...mockBurnedReceiptRecordRaw, key: ID, is_destroyed: true },
        details: mockBurnedReceiptDetailsRaw,
      });

      const wrapper = await visit(BurnSecret);

      expect(states(wrapper)).toEqual({
        skeleton: false,
        form: false,
        alert: 'web.secrets.deleted_on_record_burned',
      });
      expect(reads()).toEqual([ENDPOINT]);
    });

    it.each([404, 410])('says the receipt is no longer available for a %s', async (status) => {
      axiosMock.onGet(ENDPOINT).reply(refuse(status, { error: 'Unknown receipt' }));

      const wrapper = await visit(BurnSecret);

      expect(states(wrapper)).toEqual({
        skeleton: false,
        form: false,
        alert: 'web.secrets.information_no_longer_available',
      });
      expect(wrapper.find(RETRY).exists()).toBe(false);
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('shows the load error, not the unavailable message, for a 500', async () => {
      const logs = captureAppLogs();
      axiosMock.onGet(ENDPOINT).reply(refuse(500));

      const wrapper = await visit(BurnSecret);

      expect(states(wrapper)).toEqual({
        skeleton: false,
        form: false,
        alert: 'web.dashboard.fetch_error_description',
      });
      expect(logs.error).toHaveBeenCalledWith(
        expect.objectContaining({ type: 'technical', code: 500 })
      );
      // No automatic second attempt.
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('shows the load error when no response arrives', async () => {
      const logs = captureAppLogs();
      axiosMock.onGet(ENDPOINT).networkError();

      const wrapper = await visit(BurnSecret);

      expect(states(wrapper)).toEqual({
        skeleton: false,
        form: false,
        alert: 'web.dashboard.fetch_error_description',
      });
      expect(logs.error).toHaveBeenCalledWith(expect.objectContaining({ type: 'technical' }));
      expect(reads()).toEqual([ENDPOINT]);
    });

    it('reads again when the user retries after a load error', async () => {
      captureAppLogs();
      axiosMock.onGet(ENDPOINT).replyOnce(refuse(500));
      const wrapper = await visit(BurnSecret);
      expect(states(wrapper).alert).toBe('web.dashboard.fetch_error_description');

      const answer = holdRead();
      await wrapper.get(RETRY).trigger('click');
      await flushPromises();
      expect(states(wrapper)).toEqual({ skeleton: true, form: false, alert: null });
      answer([200, ACTIVE]);
      await flushPromises();

      expect(states(wrapper)).toEqual({ skeleton: false, form: true, alert: null });
      expect(reads()).toEqual([ENDPOINT, ENDPOINT]);
    });

    it('says the receipt is no longer available when the retry is answered with a 404', async () => {
      captureAppLogs();
      axiosMock.onGet(ENDPOINT).replyOnce(refuse(500));
      axiosMock.onGet(ENDPOINT).reply(refuse(404, { error: 'Unknown receipt' }));
      const wrapper = await visit(BurnSecret);

      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(states(wrapper)).toEqual({
        skeleton: false,
        form: false,
        alert: 'web.secrets.information_no_longer_available',
      });
      expect(wrapper.find(RETRY).exists()).toBe(false);
      expect(reads()).toEqual([ENDPOINT, ENDPOINT]);
    });
  });
});

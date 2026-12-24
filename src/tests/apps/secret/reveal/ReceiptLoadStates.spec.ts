// src/tests/apps/secret/reveal/ReceiptLoadStates.spec.ts
//
// What the two routed receipt views show for each outcome of their one read:
// ShowReceipt (/receipt/:id) and BurnSecret (/receipt/:id/burn). The real
// composable, store and error classifier run here; only the response is mocked.

import BurnSecret from '@/apps/secret/reveal/BurnSecret.vue';
import ShowReceipt from '@/apps/secret/reveal/ShowReceipt.vue';
import UnknownReceipt from '@/apps/secret/reveal/UnknownReceipt.vue';
import ReceiptSkeleton from '@/shared/components/closet/ReceiptSkeleton.vue';
import { useReceiptStore } from '@/shared/stores/receiptStore';
import {
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecordRaw,
  mockReceiptDetails,
  mockReceiptDetailsRaw,
  mockReceiptRecord,
  mockReceiptRecordRaw,
} from '@/tests/fixtures/receipt.fixture';
import { captureAppLogs, captureConsole } from '@/tests/utils/appLogs';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import {
  AxiosError,
  type AxiosInstance,
  type AxiosRequestConfig,
  type InternalAxiosRequestConfig,
} from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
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
      // Focus only works on elements that are in the document.
      attachTo: document.body,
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

    it.each([0, 60])('retires link actions when loaded %i seconds after creation', async (age) => {
      vi.useFakeTimers({ toFake: ['Date', 'setInterval', 'clearInterval'] });
      try {
        const created = mockReceiptRecordRaw.created;
        vi.setSystemTime((created + age) * 1000);
        axiosMock.onGet(ENDPOINT).replyOnce(200, {
          record: { ...mockReceiptRecordRaw, expiration_in_seconds: 60, expiration: created + 60 },
          details: { ...mockReceiptDetailsRaw, secret_realttl: 60 - age },
        });

        const wrapper = await visit(ShowReceipt);
        const actions = () => ({
          link: wrapper.find('secret-link-stub').exists(),
          burn: wrapper.find('burn-button-form-stub').exists(),
        });
        if (age === 0) {
          await vi.advanceTimersByTimeAsync(59_000);
          expect(actions()).toEqual({ link: true, burn: true });
          await vi.advanceTimersByTimeAsync(1000);
        }

        expect(wrapper.get('[data-testid="receipt-status"]').text()).toContain('web.STATUS.expired');
        expect(actions()).toEqual({ link: false, burn: false });
        // The sender can still copy a generated value already displayed on this page.
        expect(wrapper.find('textarea').exists()).toBe(true);
        expect(wrapper.find('copy-button-stub').exists()).toBe(true);
        expect(reads()).toEqual([ENDPOINT]);
      } finally {
        vi.useRealTimers();
      }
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

    it('offers a manual retry for HTML without reporting a receipt schema failure', async () => {
      const logs = captureAppLogs();
      const errors = captureConsole('error');
      // A failed read must keep any prior receipt out of view.
      const store = useReceiptStore(pinia);
      store.record = { ...mockReceiptRecord, key: 'previous' };
      store.details = mockReceiptDetails;
      axiosMock.onGet(ENDPOINT).replyOnce(200, '<html>Maintenance</html>', {
        'Content-Type': 'text/html; charset=utf-8',
      });

      const wrapper = await visit(ShowReceipt);

      expect(states(wrapper)).toEqual(only('loadError'));
      expect(logs.error).toHaveBeenCalledWith(expect.objectContaining({ type: 'technical' }));
      expect(logs.error).toHaveBeenCalledTimes(1);
      expect(errors).not.toHaveBeenCalled();
      expect(reads()).toEqual([ENDPOINT]);

      axiosMock.onGet(ENDPOINT).replyOnce(200, ACTIVE);
      await wrapper.get(RETRY).trigger('click');
      await flushPromises();

      expect(states(wrapper)).toEqual(only('receipt'));
      expect(store.record?.key).toBe(ID);
      expect(reads()).toEqual([ENDPOINT, ENDPOINT]);
    });

    it('still reports a JSON success response missing its required record', async () => {
      captureAppLogs();
      const errors = captureConsole('error');
      axiosMock.onGet(ENDPOINT).reply(200, {}, { 'Content-Type': 'application/json' });

      const wrapper = await visit(ShowReceipt);

      expect(states(wrapper)).toEqual(only('loadError'));
      expect(errors).toHaveBeenCalledWith(
        expect.stringContaining('Schema validation failed for ReceiptResponse'),
        expect.any(Array)
      );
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

  // The loading state replaces the retry button that had focus. Without a new
  // place for it, the next Tab starts at the top of the page.
  describe.each([
    { name: 'ShowReceipt', view: ShowReceipt, loaded: '[data-testid="receipt-status"]' },
    { name: 'BurnSecret', view: BurnSecret, loaded: '[data-testid="burn-page-submit"]' },
  ])('$name: keyboard focus after a retry', ({ view, loaded }) => {
    /** Fails the first read, then activates the retry button by keyboard. */
    const retryAfterFailure = async () => {
      captureAppLogs();
      axiosMock.onGet(ENDPOINT).replyOnce(refuse(500));
      const wrapper = await visit(view);
      expect(document.activeElement).toBe(document.body);

      const button = wrapper.get<HTMLButtonElement>(RETRY);
      button.element.focus();
      return { wrapper, retry: () => button.trigger('click') };
    };

    it('moves to what the second read shows', async () => {
      const { wrapper, retry } = await retryAfterFailure();
      axiosMock.onGet(ENDPOINT).reply(200, ACTIVE);

      await retry();
      await flushPromises();

      expect(document.activeElement).not.toBe(document.body);
      expect(document.activeElement?.contains(wrapper.get(loaded).element)).toBe(true);
    });

    it('moves to the unavailable message when the receipt is gone', async () => {
      const { wrapper, retry } = await retryAfterFailure();
      axiosMock.onGet(ENDPOINT).reply(refuse(404, { error: 'Unknown receipt' }));

      await retry();
      await flushPromises();

      const message =
        view === ShowReceipt
          ? wrapper.getComponent(UnknownReceipt).element
          : wrapper.get('[role="alert"] p').element;
      expect(document.activeElement).not.toBe(document.body);
      expect(document.activeElement?.contains(message)).toBe(true);
    });

    it('returns to the retry button when the second read fails too', async () => {
      const { wrapper, retry } = await retryAfterFailure();
      axiosMock.onGet(ENDPOINT).reply(refuse(500));

      await retry();
      await flushPromises();

      expect(document.activeElement).toBe(wrapper.get(RETRY).element);
    });

    it('stays where the user moved it during the read', async () => {
      const { retry } = await retryAfterFailure();
      const elsewhere = document.body.appendChild(document.createElement('button'));
      try {
        const answer = holdRead();
        await retry();
        elsewhere.focus();
        answer([200, ACTIVE]);
        await flushPromises();

        expect(document.activeElement).toBe(elsewhere);
      } finally {
        elsewhere.remove();
      }
    });

    it('is left alone by the read on arrival', async () => {
      axiosMock.onGet(ENDPOINT).reply(200, ACTIVE);

      const wrapper = await visit(view);

      expect(wrapper.find(loaded).exists()).toBe(true);
      expect(document.activeElement).toBe(document.body);
    });
  });
});

// src/tests/apps/secret/reveal/BurnSecretLateFailure.spec.ts
//
// The burn page (/receipt/:id/burn) when the user confirms the burn and
// leaves before the request is answered. The view, the composable, the
// store, the error classifier, the notifications store and the English copy
// are the real ones; only the responses are mocked.

import BurnSecret from '@/apps/secret/reveal/BurnSecret.vue';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import {
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecordRaw,
  mockReceiptDetailsRaw,
  mockReceiptRecordRaw,
} from '@/tests/fixtures/receipt.fixture';
import { captureAppLogs } from '@/tests/utils/appLogs';
import { flushPromises, mount } from '@vue/test-utils';
import { AxiosError, type AxiosInstance, type InternalAxiosRequestConfig } from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { beforeEach, describe, expect, it } from 'vitest';

import { createRealI18n, setupTestPinia } from '../../../setup';

const ID = mockReceiptRecordRaw.key;
// Nobody is signed in here, so the view uses the guest endpoints.
const ENDPOINT = `/api/v3/guest/receipt/${ID}`;
const english = JSON.parse(
  readFileSync(resolve(process.cwd(), 'generated/locales/en.json'), 'utf-8')
);

describe('BurnSecret: a burn answered after the page was left', () => {
  let api: AxiosInstance;
  let axiosMock: AxiosMockAdapter;
  let pinia: Awaited<ReturnType<typeof setupTestPinia>>['pinia'];

  beforeEach(async () => {
    const setup = await setupTestPinia();
    api = setup.api;
    axiosMock = setup.axiosMock as AxiosMockAdapter;
    pinia = setup.pinia;
    axiosMock
      .onGet(ENDPOINT)
      .reply(200, { record: mockReceiptRecordRaw, details: mockReceiptDetailsRaw });
  });

  /**
   * Opens the burn page, confirms the burn and leaves while the request is
   * still open. Returns the two ways to answer that request.
   */
  const confirmAndLeave = async () => {
    let request!: InternalAxiosRequestConfig;
    let succeed!: (response: [number, object]) => void;
    let fail!: (error: unknown) => void;
    axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce((config) => {
      request = config as InternalAxiosRequestConfig;
      return new Promise<[number, object]>((done, failed) => {
        succeed = done;
        fail = failed;
      });
    });

    const wrapper = mount(BurnSecret, {
      props: { receiptIdentifier: ID },
      global: {
        plugins: [pinia, createRealI18n({ en: english })],
        provide: { api },
        stubs: { OIcon: true },
      },
    });
    await flushPromises();
    await wrapper.get('form').trigger('submit');
    await flushPromises();
    expect(axiosMock.history.post).toHaveLength(1);
    wrapper.unmount();

    return {
      succeed,
      // A real AxiosError: the classifier recognises the class, and an error
      // the mock adapter builds itself is not an instance of it here.
      refuse: (status: number, data: object) =>
        fail(
          new AxiosError(`Request failed with status code ${status}`, 'ERR_BAD_REQUEST', request, null, {
            status,
            statusText: '',
            headers: {},
            config: request,
            data,
          })
        ),
      drop: () => fail(new AxiosError('Network Error', 'ERR_NETWORK', request)),
    };
  };

  it('shows nothing while the request is open', async () => {
    await confirmAndLeave();

    expect(useNotificationsStore().isVisible).toBe(false);
  });

  it('says the burn failed, with the reason the server gave', async () => {
    const logs = captureAppLogs();
    const burn = await confirmAndLeave();
    const notifications = useNotificationsStore();

    burn.refuse(422, { error: 'Double check that passphrase' });
    await flushPromises();

    expect(notifications.isVisible).toBe(true);
    expect(notifications.severity).toBe('error');
    expect(notifications.message).toBe(
      'The request to burn the secret failed. Double check that passphrase'
    );
    // A refusal the server explains is expected, not a defect to log.
    expect(logs.error).not.toHaveBeenCalled();
    notifications.hide();
  });

  it('says the burn failed and logs it when no response arrives', async () => {
    const logs = captureAppLogs();
    const burn = await confirmAndLeave();
    const notifications = useNotificationsStore();

    burn.drop();
    await flushPromises();

    expect(notifications.severity).toBe('error');
    expect(notifications.message).toBe(
      'The request to burn the secret failed. An unexpected error occurred. Please try again.'
    );
    expect(logs.error).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ type: 'technical', message: 'Network Error' })
    );
    notifications.hide();
  });

  it('shows no failure when the burn succeeds', async () => {
    const burn = await confirmAndLeave();

    burn.succeed([
      200,
      {
        success: true,
        record: { ...mockBurnedReceiptRecordRaw, key: ID },
        details: mockBurnedReceiptDetailsRaw,
      },
    ]);
    await flushPromises();

    expect(useNotificationsStore().isVisible).toBe(false);
  });
});

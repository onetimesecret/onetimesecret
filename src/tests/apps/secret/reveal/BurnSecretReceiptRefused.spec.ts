// src/tests/apps/secret/reveal/BurnSecretReceiptRefused.spec.ts
//
// The burn page (/receipt/:id/burn) for a guest while the guest receipt route
// is off. The server refuses the receipt to this guest and still burns the
// secret for it, so the page asks for the burn with no receipt. The view, the
// composable, the stores, the error classifier and the English copy are the
// real ones; only the responses are mocked.

import BurnSecret from '@/apps/secret/reveal/BurnSecret.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useReceiptStore } from '@/shared/stores/receiptStore';
import guestBurnReceiptRouteOff from '@/tests/contracts/fixtures/api-v3-http/guest-burn-receipt-route-off.json';
import {
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecordRaw,
  mockReceiptRecordRaw,
} from '@/tests/fixtures/receipt.fixture';
import { enableAutoUnmount, flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import {
  AxiosError,
  type AxiosInstance,
  type AxiosRequestConfig,
  type InternalAxiosRequestConfig,
} from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import { getRouter } from 'vue-router-mock';

import { createRealI18n, setupTestPinia } from '../../../setup';

const ID = mockReceiptRecordRaw.key;
// Nobody is signed in here, so the view uses the guest endpoints.
const ENDPOINT = `/api/v3/guest/receipt/${ID}`;
const RETRY = '[data-testid="receipt-load-retry"]';
const PASSPHRASE = 'input[type="password"]';
const english = JSON.parse(
  readFileSync(resolve(process.cwd(), 'generated/locales/en.json'), 'utf-8')
);

/** The body of the server's refusal of one guest route, or of all of them. */
const refusal = (code: string, error: string) => ({
  error,
  error_type: 'GuestRoutesDisabled',
  code,
});
const RECEIPT_REFUSED = refusal('GUEST_RECEIPT_DISABLED', 'Guest receipt is disabled');

/**
 * Answers with a real AxiosError. The classifier recognises the class, and an
 * error that the mock adapter builds itself is not an instance of it here.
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

describe('BurnSecret: the server refuses the receipt to a guest', () => {
  let api: AxiosInstance;
  let axiosMock: AxiosMockAdapter;
  let pinia: Awaited<ReturnType<typeof setupTestPinia>>['pinia'];

  beforeEach(async () => {
    const setup = await setupTestPinia();
    api = setup.api;
    axiosMock = setup.axiosMock as AxiosMockAdapter;
    pinia = setup.pinia;
  });

  const open = async () => {
    const wrapper = mount(BurnSecret, {
      // Focus only works on elements that are in the document.
      attachTo: document.body,
      props: { receiptIdentifier: ID },
      global: {
        plugins: [pinia, createRealI18n({ en: english })],
        provide: { api },
        stubs: { OIcon: true },
      },
    });
    await flushPromises();
    return wrapper;
  };

  const confirm = async (wrapper: VueWrapper) => {
    await wrapper.get('form').trigger('submit');
    await flushPromises();
  };

  /** The body of each burn request so far, in order. */
  const burns = () => axiosMock.history.post.map((request) => JSON.parse(request.data));

  /** Where each link on the page goes. The test setup stubs RouterLink. */
  const links = (wrapper: VueWrapper) =>
    wrapper
      .findAll('a, router-link-stub')
      .map((link) => link.attributes('href') ?? link.attributes('to'));

  describe('when the settings of the site have the guest receipt route off', () => {
    beforeEach(() => {
      useBootstrapStore().$patch({ api: { guest_routes: { receipt: false } } });
    });

    it('shows the burn form and does not ask for the receipt', async () => {
      const wrapper = await open();

      expect(axiosMock.history.get).toHaveLength(0);
      expect(wrapper.find('form').exists()).toBe(true);
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(wrapper.find(RETRY).exists()).toBe(false);
    });

    it('offers the passphrase field, because it cannot know if the secret has one', async () => {
      const wrapper = await open();

      expect(wrapper.find(PASSPHRASE).exists()).toBe(true);
      expect(wrapper.get('label[for="passField"]').text()).toBe(
        english.web.secrets.burn_passphrase_if_set
      );
    });

    it('sends its links to the home page, not to the refused receipt page', async () => {
      const wrapper = await open();

      expect(links(wrapper)).toEqual(['/']);
    });

    it('sends the burn with the passphrase', async () => {
      axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(200, guestBurnReceiptRouteOff.body);
      const wrapper = await open();
      await wrapper.get(PASSPHRASE).setValue('correct horse');

      await confirm(wrapper);

      expect(burns()).toEqual([{ passphrase: 'correct horse', continue: true }]);
    });

    it('shows the secret as deleted after the burn and stays on the page', async () => {
      axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(200, guestBurnReceiptRouteOff.body);
      const wrapper = await open();

      await confirm(wrapper);

      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toContain(
        english.web.secrets.permanently_deleted
      );
      expect(wrapper.find(RETRY).exists()).toBe(false);
      // The server refuses the receipt page to this guest too.
      expect(links(wrapper)).toEqual(['/']);
      expect(getRouter().push).not.toHaveBeenCalled();
      expect(axiosMock.history.get).toHaveLength(0);
      // The page never had a receipt, and the answer gave none.
      expect(useReceiptStore().record).toBeNull();
    });

    it('moves the focus to the result of the burn', async () => {
      axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(200, guestBurnReceiptRouteOff.body);
      const wrapper = await open();

      await confirm(wrapper);

      expect(document.activeElement).toBe(wrapper.get('[role="alert"]').element);
    });

    it('keeps the form and the passphrase after a wrong passphrase', async () => {
      axiosMock
        .onPost(`${ENDPOINT}/burn`)
        .replyOnce(refuse(422, { error: 'Double check that passphrase', error_type: 'FormError' }));
      const wrapper = await open();
      await wrapper.get(PASSPHRASE).setValue('wrong');

      await confirm(wrapper);

      expect(wrapper.find('form').exists()).toBe(true);
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect((wrapper.get(PASSPHRASE).element as HTMLInputElement).value).toBe('wrong');
    });

    // The server refuses a burn that burns nothing: the secret was revealed,
    // burned or expired before, and the answer would be a read of the receipt.
    it('says that the information is not available after a refused burn', async () => {
      axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(refuse(403, RECEIPT_REFUSED));
      const wrapper = await open();

      await confirm(wrapper);

      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toContain(
        english.web.secrets.information_no_longer_available
      );
      expect(wrapper.find(RETRY).exists()).toBe(false);
      expect(links(wrapper)).toEqual(['/']);
    });

    it('says that the information is not available when the receipt is not found', async () => {
      axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(refuse(404, { error: 'Not Found' }));
      const wrapper = await open();

      await confirm(wrapper);

      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toContain(
        english.web.secrets.information_no_longer_available
      );
    });

    it('keeps the form when the server refuses the burn route itself', async () => {
      axiosMock
        .onPost(`${ENDPOINT}/burn`)
        .replyOnce(refuse(403, refusal('GUEST_BURN_DISABLED', 'Guest burn is disabled')));
      const wrapper = await open();

      await confirm(wrapper);

      expect(wrapper.find('form').exists()).toBe(true);
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
    });

    it('reads the receipt as before when all guest routes are off', async () => {
      useBootstrapStore().$patch({ api: { guest_routes: { enabled: false } } });
      axiosMock
        .onGet(ENDPOINT)
        .reply(refuse(403, refusal('GUEST_ROUTES_DISABLED', 'Guest API access is disabled')));

      const wrapper = await open();

      expect(axiosMock.history.get).toHaveLength(1);
      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.find(RETRY).exists()).toBe(true);
    });
  });

  // The page can have older settings than the server: the tab was open
  // before the site changed them. The server's own refusal then tells it.
  describe('when only the server tells that the guest receipt route is off', () => {
    it('shows the burn form after the refused read', async () => {
      axiosMock.onGet(ENDPOINT).reply(refuse(403, RECEIPT_REFUSED));

      const wrapper = await open();

      expect(axiosMock.history.get).toHaveLength(1);
      expect(wrapper.find('form').exists()).toBe(true);
      expect(wrapper.find(PASSPHRASE).exists()).toBe(true);
      expect(wrapper.find(RETRY).exists()).toBe(false);
      expect(links(wrapper)).toEqual(['/']);
    });

    it('shows the secret as deleted after the burn', async () => {
      axiosMock.onGet(ENDPOINT).reply(refuse(403, RECEIPT_REFUSED));
      axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(200, guestBurnReceiptRouteOff.body);
      const wrapper = await open();

      await confirm(wrapper);

      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toContain(
        english.web.secrets.permanently_deleted
      );
      expect(axiosMock.history.get).toHaveLength(1);
    });

    it('keeps the load error and the retry for a refusal of all guest routes', async () => {
      axiosMock
        .onGet(ENDPOINT)
        .reply(refuse(403, refusal('GUEST_ROUTES_DISABLED', 'Guest API access is disabled')));

      const wrapper = await open();

      expect(wrapper.find('form').exists()).toBe(false);
      expect(wrapper.find(RETRY).exists()).toBe(true);
    });
  });

  // The settings can also be older in the other direction. The server then
  // answers the burn with the receipt, and the page goes to the receipt page.
  it('goes to the receipt page after a burn that the server answers with the receipt', async () => {
    useBootstrapStore().$patch({ api: { guest_routes: { receipt: false } } });
    axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(200, {
      success: true,
      record: { ...mockBurnedReceiptRecordRaw, key: ID },
      details: mockBurnedReceiptDetailsRaw,
    });
    const wrapper = await open();

    await confirm(wrapper);

    expect(getRouter().push).toHaveBeenCalledWith(
      expect.objectContaining({ name: 'Receipt link', params: { receiptIdentifier: ID } })
    );
  });
});

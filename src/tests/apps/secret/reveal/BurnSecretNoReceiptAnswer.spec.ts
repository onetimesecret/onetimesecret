// src/tests/apps/secret/reveal/BurnSecretNoReceiptAnswer.spec.ts
//
// The burn page (/receipt/:id/burn) when the server burns the secret and
// answers with no receipt. A guest gets that answer while the guest receipt
// route is off. The page can still be open then: it read the receipt before
// an operator switched the route off. The view, the composable, the store
// and the English copy are the real ones; only the responses are mocked.

import StatusBadge from '@/apps/secret/components/receipt/StatusBadge.vue';
import BurnSecret from '@/apps/secret/reveal/BurnSecret.vue';
import { useReceiptStore } from '@/shared/stores/receiptStore';
import guestBurnReceiptRouteOff from '@/tests/contracts/fixtures/api-v3-http/guest-burn-receipt-route-off.json';
import {
  mockBurnedReceiptDetailsRaw,
  mockBurnedReceiptRecordRaw,
  mockReceiptDetailsRaw,
  mockReceiptRecordRaw,
} from '@/tests/fixtures/receipt.fixture';
import { flushPromises, mount } from '@vue/test-utils';
import type { AxiosInstance } from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { readFileSync } from 'fs';
import { resolve } from 'path';
import { beforeEach, describe, expect, it } from 'vitest';
import { getRouter } from 'vue-router-mock';

import { createRealI18n, setupTestPinia } from '../../../setup';

const ID = mockReceiptRecordRaw.key;
// Nobody is signed in here, so the view uses the guest endpoints.
const ENDPOINT = `/api/v3/guest/receipt/${ID}`;
const english = JSON.parse(
  readFileSync(resolve(process.cwd(), 'generated/locales/en.json'), 'utf-8')
);

describe('BurnSecret: a burn answered with no receipt', () => {
  let api: AxiosInstance;
  let axiosMock: AxiosMockAdapter;
  let pinia: Awaited<ReturnType<typeof setupTestPinia>>['pinia'];

  beforeEach(async () => {
    const setup = await setupTestPinia();
    api = setup.api;
    axiosMock = setup.axiosMock as AxiosMockAdapter;
    pinia = setup.pinia;
    // The receipt of a live secret has the state of that secret, as the
    // server sends it.
    axiosMock.onGet(ENDPOINT).reply(200, {
      record: { ...mockReceiptRecordRaw, secret_state: 'new' },
      details: mockReceiptDetailsRaw,
    });
  });

  /** Opens the burn page and confirms the burn. The server gives `answer`. */
  const confirmBurn = async (answer: object) => {
    axiosMock.onPost(`${ENDPOINT}/burn`).replyOnce(200, answer);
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
    return wrapper;
  };

  it('shows the secret as burned and stays on the page', async () => {
    const wrapper = await confirmBurn(guestBurnReceiptRouteOff.body);

    expect(wrapper.find('form').exists()).toBe(false);
    expect(wrapper.get('[role="alert"]').text()).toContain('Deleted on');
    // The server refuses the receipt view to this guest, so the page does
    // not go there and does not read the receipt again.
    expect(getRouter().push).not.toHaveBeenCalled();
    expect(axiosMock.history.get).toHaveLength(1);
  });

  it('offers no link to the receipt page, which the server refuses', async () => {
    const wrapper = await confirmBurn(guestBurnReceiptRouteOff.body);

    // The test setup stubs RouterLink. The one link left goes to the home page.
    const links = wrapper.findAll('a, router-link-stub').map((link) => link.attributes('to'));
    expect(links).toEqual(['/']);
  });

  it('gives the status badge a burned receipt', async () => {
    await confirmBurn(guestBurnReceiptRouteOff.body);

    const badge = mount(StatusBadge, {
      props: { record: useReceiptStore().record! },
      global: {
        plugins: [pinia, createRealI18n({ en: english })],
        stubs: { OIcon: true },
      },
    });

    expect(badge.text().trim()).toBe('Burned');
  });

  it('goes to the receipt page after an answer with the receipt', async () => {
    await confirmBurn({
      success: true,
      record: { ...mockBurnedReceiptRecordRaw, key: ID },
      details: mockBurnedReceiptDetailsRaw,
    });

    expect(getRouter().push).toHaveBeenCalledWith(
      expect.objectContaining({ name: 'Receipt link', params: { receiptIdentifier: ID } })
    );
  });
});

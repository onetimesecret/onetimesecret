// src/shared/stores/accountStore.ts

import type { Account } from '@/schemas/api/account/responses/account';
import { responseSchemas } from '@/schemas/api/v3/responses';
import { useApi } from '@/shared/composables/useApi';
import { gracefulParse } from '@/utils/schemaValidation';
import type { AxiosInstance } from 'axios';
import { defineStore } from 'pinia';
import { ref } from 'vue';

const NOTIFICATION_PREFERENCE_URL = '/api/account/update-notification-preference';

async function fetchAccount(api: AxiosInstance, signal: AbortSignal) {
  const response = await api.get('/api/account', { signal });
  const result = gracefulParse(responseSchemas.account, response.data, 'AccountResponse');
  if (!result.ok) {
    throw new Error('Unable to load account. Please try again.');
  }
  return result.data.record;
}

export const useAccountStore = defineStore('account', () => {
  const $api = useApi();

  // State
  const account = ref<Account | null>(null);
  const abortController = ref<AbortController | null>(null);
  // Saves can overlap when a sender leaves Settings and comes back.
  const saves = { started: 0, confirmed: 0 };

  // Actions
  function abort() {
    abortController.value?.abort();
    abortController.value = null;
  }

  async function fetch() {
    abort();
    abortController.value = new AbortController();

    const revision = saves.confirmed;
    const record = await fetchAccount($api, abortController.value.signal);
    // An account read started before the save can finish after it.
    const current = account.value?.cust;
    if (revision !== saves.confirmed && current && current.extid === record.cust.extid) {
      record.cust.notify_on_reveal = current.notify_on_reveal;
    }
    account.value = record;
    return account.value;
  }

  async function updateLocale(locale: string) {
    const response = await $api.post('/api/account/update-locale', { locale });
    await fetch();
    return response.data;
  }

  async function changePassword(password: string, newpassword: string, passwordconfirm: string) {
    const response = await $api.post('/api/account/change-password', {
      password,
      newpassword,
      passwordconfirm,
    });
    return response.data;
  }

  async function generateApiToken() {
    const response = await $api.post('/api/account/apitoken');
    const result = gracefulParse(responseSchemas.apiToken, response.data, 'ApiTokenResponse');
    if (!result.ok) {
      throw new Error('Unable to generate API token. Please try again.');
    }
    await fetch();
    return result.data;
  }

  async function updateNotificationPreference(field: string, value: boolean) {
    const customerId = account.value?.cust.extid;
    const request = ++saves.started;
    const { data } = await $api.post(NOTIFICATION_PREFERENCE_URL, { field, value });
    if (request < saves.confirmed || account.value?.cust.extid !== customerId) return data;

    // A failed follow-up read must not turn a confirmed save into a failure.
    const saved: unknown = data?.record?.notify_on_reveal;
    if (account.value && field === 'notify_on_reveal' && typeof saved === 'boolean') {
      saves.confirmed = request;
      account.value.cust.notify_on_reveal = saved;
    } else await fetch();
    return data;
  }

  function $reset() {
    abort();
    account.value = null;
  }

  return {
    // State
    account,

    // Actions
    fetch,
    updateLocale,
    changePassword,
    generateApiToken,
    updateNotificationPreference,
    abort,
    $reset,
  };
});

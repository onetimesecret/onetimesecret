// src/shared/stores/accountStore.ts

import type { Account } from '@/schemas/api/account/responses/account';
import { responseSchemas } from '@/schemas/api/v3/responses';
import { useApi } from '@/shared/composables/useApi';
import { gracefulParse } from '@/utils/schemaValidation';
import type { AxiosInstance } from 'axios';
import { defineStore } from 'pinia';
import { computed, reactive, ref } from 'vue';

const NOTIFICATION_PREFERENCE_URL = '/api/account/update-notification-preference';

async function fetchAccount(api: AxiosInstance, signal: AbortSignal) {
  const response = await api.get('/api/account', { signal });
  const result = gracefulParse(responseSchemas.account, response.data, 'AccountResponse');
  if (!result.ok) {
    throw new Error('Unable to load account. Please try again.');
  }
  return result.data.record;
}

async function recheckPreference(api: AxiosInstance, signal: AbortSignal, customerId: string) {
  // A failed check must not report the successful write as a failure.
  const latest = await fetchAccount(api, signal).catch(() => null);
  if (signal.aborted || (latest && latest.cust.extid !== customerId)) return;
  return latest?.cust.notify_on_reveal ?? null;
}

// Track writes for this account store across Settings mounts, including any verification read.
function useNotificationSaves<T>(
  save: (request: number, field: string, value: boolean) => Promise<T>
) {
  let started = 0;
  const pendingSaves = reactive(new Set<number>());
  const notificationSaving = computed(() => pendingSaves.size > 0);

  async function updateNotificationPreference(field: string, value: boolean) {
    const request = ++started;
    pendingSaves.add(request);
    try {
      return await save(request, field, value);
    } finally {
      pendingSaves.delete(request);
    }
  }

  return { pendingSaves, notificationSaving, updateNotificationPreference };
}

function useAccountRecord($api: AxiosInstance) {
  // State
  const account = ref<Account | null>(null);
  const abortController = ref<AbortController | null>(null);
  const { pendingSaves, ...notifications } = useNotificationSaves(savePreference);
  let confirmed = 0;
  const unverified = ref<boolean | null>(null);
  const notificationNeedsReload = computed(
    () => unverified.value !== null && unverified.value !== account.value?.cust.notify_on_reveal
  );

  // Actions
  function abort() {
    abortController.value?.abort();
    abortController.value = null;
  }

  async function fetch() {
    abort();
    abortController.value = new AbortController();

    const revision = confirmed;
    const record = await fetchAccount($api, abortController.value.signal);
    const current = account.value?.cust;
    if (revision === confirmed || !current || current.extid !== record.cust.extid) {
      unverified.value = null;
    } else if (unverified.value === null) {
      // Only a verified save can override an earlier read that finishes late.
      record.cust.notify_on_reveal = current.notify_on_reveal;
    }
    account.value = record;
    return account.value;
  }

  function confirmPreference(request: number, saved: boolean, preference: boolean | null) {
    if (!account.value) return;
    // If the check failed, compare the reply with the returning read, even if it is still pending.
    confirmed = request;
    unverified.value = preference === null ? saved : null;
    if (preference !== null) account.value.cust.notify_on_reveal = preference;
  }

  async function savePreference(request: number, field: string, value: boolean) {
    const customerId = account.value?.cust.extid;
    const readAtStart = abortController.value;
    const superseded = () =>
      !pendingSaves.has(request) || request < confirmed || account.value?.cust.extid !== customerId;
    const { data } = await $api.post(NOTIFICATION_PREFERENCE_URL, { field, value });
    if (superseded()) return data;

    const saved: unknown = data?.record?.notify_on_reveal;
    if (!account.value || field !== 'notify_on_reveal' || typeof saved !== 'boolean') {
      await fetch();
      return data;
    }

    // A returning page may have read before this write or after a later edit in another tab.
    // Share its cancellation signal without cancelling the page load or replacing the account.
    const read = abortController.value;
    const preference =
      read && read !== readAtStart
        ? await recheckPreference($api, read.signal, account.value.cust.extid)
        : saved;
    if (preference === undefined || superseded()) return data;

    confirmPreference(request, saved, preference);
    return data;
  }

  function $reset() {
    abort();
    pendingSaves.clear();
    unverified.value = null;
    account.value = null;
  }

  return { account, notificationNeedsReload, fetch, ...notifications, abort, $reset };
}

export const useAccountStore = defineStore('account', () => {
  const $api = useApi();
  const record = useAccountRecord($api);

  async function updateLocale(locale: string) {
    const response = await $api.post('/api/account/update-locale', { locale });
    await record.fetch();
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
    await record.fetch();
    return result.data;
  }

  return { ...record, updateLocale, changePassword, generateApiToken };
});

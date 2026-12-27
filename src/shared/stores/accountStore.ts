// src/shared/stores/accountStore.ts

import type { Account } from '@/schemas/api/account/responses/account';
import { responseSchemas } from '@/schemas/api/v3/responses';
import { useApi } from '@/shared/composables/useApi';
import { gracefulParse } from '@/utils/schemaValidation';
import type { AxiosInstance } from 'axios';
import { defineStore } from 'pinia';
import { computed, reactive, ref, type Ref } from 'vue';

const NOTIFICATION_TIMEOUT_MS = 10_000;
const NOTIFICATION_PREFERENCE_URL = '/api/account/update-notification-preference';

interface AccountReadOptions {
  requireNotificationPreference?: boolean;
}

async function fetchAccount(
  api: AxiosInstance,
  signal: AbortSignal,
  { requireNotificationPreference }: AccountReadOptions = {}
) {
  const response = await api.get('/api/account', {
    signal,
    ...(requireNotificationPreference && { timeout: NOTIFICATION_TIMEOUT_MS }),
  });
  // The general customer schema defaults a missing preference to false.
  if (
    requireNotificationPreference &&
    typeof response.data?.record?.cust?.notify_on_reveal !== 'boolean'
  ) {
    throw new Error('Unable to confirm the notification preference.');
  }
  const result = gracefulParse(responseSchemas.account, response.data, 'AccountResponse');
  if (!result.ok) {
    throw new Error('Unable to load account. Please try again.');
  }
  return result.data.record;
}

async function recheckPreference(api: AxiosInstance, signal: AbortSignal, customerId: string) {
  // A failed check must not report the successful write as a failure.
  const latest = await fetchAccount(api, signal, { requireNotificationPreference: true }).catch(
    () => null
  );
  if (signal.aborted || (latest && latest.cust.extid !== customerId)) return;
  return latest?.cust.notify_on_reveal ?? null;
}

function useNotificationSaves(
  $api: AxiosInstance,
  account: Ref<Account | null>,
  abortController: Ref<AbortController | null>,
  fetch: (options?: AccountReadOptions) => Promise<Account>
) {
  let started = 0;
  const pending = reactive(new Set<number>());
  const notificationSaving = computed(() => pending.size > 0);
  let confirmed = 0;
  const unverified = ref<boolean | null>(null);
  const notificationNeedsReload = computed(
    () => unverified.value !== null && unverified.value !== account.value?.cust.notify_on_reveal
  );

  function confirmPreference(request: number, saved: boolean, preference: boolean | null) {
    if (!account.value) return;
    // If the check failed, compare the reply with the returning read, even if it is still pending.
    confirmed = request;
    unverified.value = preference === null ? saved : null;
    if (preference !== null) account.value.cust.notify_on_reveal = preference;
  }

  async function updateNotificationPreference(field: string, value: boolean) {
    const customerId = account.value?.cust.extid;
    const readAtStart = abortController.value;
    const request = ++started;
    pending.add(request);
    const superseded = () => request < confirmed || account.value?.cust.extid !== customerId;
    const payload = { field, value };
    let response;
    try {
      response = await $api.post(NOTIFICATION_PREFERENCE_URL, payload, {
        timeout: NOTIFICATION_TIMEOUT_MS,
      });
    } finally {
      // A returning page can replace a stalled verification read once the write settles.
      pending.delete(request);
    }
    const { data } = response;
    if (superseded()) return data;

    const saved: unknown = data?.record?.notify_on_reveal;
    if (!account.value || field !== 'notify_on_reveal' || typeof saved !== 'boolean') {
      await fetch({ requireNotificationPreference: true });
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

  function reset() {
    pending.clear();
    unverified.value = null;
    confirmed = ++started; // Ignore late replies, even if the same account returns.
  }

  return {
    get confirmed() {
      return confirmed;
    },
    unverified,
    reset,
    notificationSaving,
    notificationNeedsReload,
    updateNotificationPreference,
  };
}

function useAccountRecord($api: AxiosInstance) {
  // State
  const account = ref<Account | null>(null);
  const abortController = ref<AbortController | null>(null);
  const saves = useNotificationSaves($api, account, abortController, fetch);

  // Actions
  function abort() {
    abortController.value?.abort();
    abortController.value = null;
  }

  async function fetch(options?: AccountReadOptions) {
    abort();
    abortController.value = new AbortController();

    const revision = saves.confirmed;
    const expectedCustomer = options?.requireNotificationPreference
      ? account.value?.cust.extid
      : undefined;
    const record = await fetchAccount($api, abortController.value.signal, options);
    // A different account's choice cannot confirm this switch, even if the values match.
    if (expectedCustomer !== undefined && record.cust.extid !== expectedCustomer) {
      throw new Error('Unable to confirm the notification preference.');
    }
    const current = account.value?.cust;
    if (revision === saves.confirmed || !current || current.extid !== record.cust.extid) {
      saves.unverified.value = null;
    } else if (saves.unverified.value === null) {
      // Only a verified save can override an earlier read that finishes late.
      record.cust.notify_on_reveal = current.notify_on_reveal;
    }
    account.value = record;
    return account.value;
  }

  function $reset() {
    abort();
    saves.reset();
    account.value = null;
  }

  return {
    account,
    fetch,
    abort,
    $reset,
    notificationSaving: saves.notificationSaving,
    notificationNeedsReload: saves.notificationNeedsReload,
    updateNotificationPreference: saves.updateNotificationPreference,
  };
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

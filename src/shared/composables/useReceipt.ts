// src/shared/composables/useReceipt.ts

import { navigationAttempt } from '@/router/navigationAttempts';
import { ApplicationError } from '@/schemas';
import { useAuthStore } from '@/shared/stores/authStore';
import { SupersededBurnError, useReceiptStore } from '@/shared/stores/receiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { NotificationSeverity } from '@/types/ui/notifications';
import { storeToRefs } from 'pinia';
import { computed, ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter } from 'vue-router';

import { AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';

/**
 * Options for the useReceipt composable.
 */
interface ReceiptOptions {
  /**
   * Force public API mode regardless of auth state.
   * When true, uses /api/v3/guest/receipt/* endpoints.
   * When false/undefined, auto-detects based on auth state.
   */
  usePublicApi?: boolean;
}

/**
 * Whether the server answered by saying the receipt is missing (404) or gone
 * (410). Any other failure may pass and says nothing about the receipt, so
 * the views offer a retry for it instead of the unavailable page.
 */
function isMissingOrGone(error: ApplicationError | null): boolean {
  const code = error?.code;
  return code === 404 || code === '404' || code === 410 || code === '410';
}

/**
 * Reports a burn that failed after the user left the view that submitted it
 * (SupersededBurnError). That view's loading and error state no longer matter,
 * but the secret may still be active, so the failure is classified, logged and
 * shown like any other, with a message that names the burn: the server's
 * reason alone says little on another page.
 */
function useLateBurnFailureReport() {
  const { t } = useI18n();
  const notifications = useNotificationsStore();
  const { wrap } = useAsyncHandler({
    notify: (reason, severity) =>
      notifications.show(
        t('web.secrets.burn_request_failed', { reason }),
        severity as NotificationSeverity,
        'top'
      ),
  });
  return (cause: unknown) => wrap(() => Promise.reject(cause));
}

export function useReceipt(receiptIdentifier: string, options?: ReceiptOptions) {
  const router = useRouter();
  const notifications = useNotificationsStore();
  const store = useReceiptStore();
  const authStore = useAuthStore();

  // Set API mode based on auth state or explicit option
  // Uses public /guest endpoints for anonymous users
  const usePublicApi = options?.usePublicApi ?? !authStore.isAuthenticated;
  store.setApiMode(usePublicApi ? 'public' : 'authenticated');

  // The `StoreGeneric` type assertion helps bridge the gap between the specific
  // store type and the generic store. This is a known issue when using
  // `storeToRefs` with stores that have complex types.
  const { record, details, canBurn } = storeToRefs(store);

  // Local state
  const passphrase = ref('');
  const isLoading = ref(false);
  const error = ref<ApplicationError | null>(null);

  // const hasPassphrase = computed(
  //   // TODO: could be more consistent
  //   () => !details?.can_decrypt && !record?.is_received && !record?.is_destroyed
  // );

  const isUnavailable = computed(() => isMissingOrGone(error.value));

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity as NotificationSeverity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => (error.value = err),
  };

  // Composable async handler
  const { wrap, createError } = useAsyncHandler(defaultAsyncHandlerOptions);

  const reportLateBurnFailure = useLateBurnFailureReport();

  const fetch = async () =>
    wrap(async () => {
      error.value = null;
      return store.fetch(receiptIdentifier);
    });

  const burn = () =>
    wrap(async () => {
      if (!canBurn.value) {
        throw createError('Cannot burn this secret', 'human', 'error'); // fires synchronously fyi
      }

      const attempt = navigationAttempt(router);
      let result;
      try {
        result = await store.burn(receiptIdentifier, passphrase.value);
      } catch (err) {
        if (!(err instanceof SupersededBurnError)) throw err;
        await reportLateBurnFailure(err.cause);
        return;
      }
      // While a guard is pending, keep the terminal receipt for a cancelled
      // navigation without overriding the user's destination.
      if (result === undefined || attempt === null || attempt !== navigationAttempt(router)) return;
      // An answer with no receipt comes from a server that refuses the
      // receipt view to this guest. The view stays where it is, and shows
      // the burned receipt from the store.
      if (!('record' in result)) return;

      await router.push({
        name: 'Receipt link',
        params: { receiptIdentifier },
        query: { ts: Date.now().toString() },
      });
    });

  const reset = () => {
    // Reset local state
    passphrase.value = '';
    error.value = null;
    isLoading.value = false;
    // Reset store state
    store.$reset();
  };

  return {
    // State
    record,
    details,
    isLoading,
    passphrase,
    error,

    // Computed
    canBurn: computed(() => store.canBurn),
    isUnavailable,

    // Actions
    fetch,
    refreshOutcome: (options: { passive: boolean }) =>
      store.refreshOutcome(receiptIdentifier, options),
    burn,
    reset,
  };
}


/**
 * Suggestions:
 * 1. Consider adding validation for the passphrase before attempting to burn
 * 2. Add proper cleanup in case the component is unmounted during async operations
 */

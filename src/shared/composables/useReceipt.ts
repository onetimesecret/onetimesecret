// src/shared/composables/useReceipt.ts

import { navigationAttempt } from '@/router/navigationAttempts';
import { ApplicationError } from '@/schemas';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { SupersededBurnError, useReceiptStore } from '@/shared/stores/receiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { NotificationSeverity } from '@/types/ui/notifications';
import { storeToRefs } from 'pinia';
import { computed, ref, type Ref } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter, type Router } from 'vue-router';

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
  /**
   * The view shows the server's refusal of the receipt to a guest itself
   * (see `isRefused`). The composable then shows no notification for it.
   */
  showsReceiptRefusal?: boolean;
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
 * Whether the server refused the receipt to a guest: the guest receipt route
 * is off. The server gives this answer to a read of the receipt, and to a
 * burn that burns nothing.
 */
function isReceiptRefusal(error: ApplicationError | null): boolean {
  return error?.details?.code === 'GUEST_RECEIPT_DISABLED';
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

/**
 * Whether the settings of the site, as this page has them, say that the
 * server refuses the receipt to this caller. The server applies its own
 * settings to each request, so these only say what to expect from it: a
 * guest gets no receipt while the guest receipt route is off.
 */
function useReceiptRouteOff(usePublicApi: boolean) {
  const bootstrapStore = useBootstrapStore();
  return computed(() => {
    const { enabled, receipt } = bootstrapStore.guestRoutes;
    return usePublicApi && enabled && !receipt;
  });
}

/**
 * Sends a burn and acts on its answer: where the view goes, and what it
 * learns about the receipt. A failure goes to the caller, except one that
 * comes after the user left the view: that one is reported here.
 */
function useBurnRequest(view: {
  router: Router;
  store: ReturnType<typeof useReceiptStore>;
  receiptIdentifier: string;
  passphrase: Ref<string>;
  receiptWithheld: Ref<boolean>;
}) {
  const { router, store, receiptIdentifier, passphrase, receiptWithheld } = view;
  const reportLateBurnFailure = useLateBurnFailureReport();

  return async (unseen: boolean) => {
    const attempt = navigationAttempt(router);
    let result;
    try {
      result = await (unseen
        ? store.burn(receiptIdentifier, passphrase.value, { unseen })
        : store.burn(receiptIdentifier, passphrase.value));
    } catch (err) {
      if (!(err instanceof SupersededBurnError)) throw err;
      await reportLateBurnFailure(err.cause);
      return;
    }
    if (result === undefined) return;
    // An answer with no receipt comes from a server that refuses the
    // receipt view to this guest. The view stays where it is, and shows
    // the burned receipt from the store if it has one. A navigation that
    // was cancelled leaves the same view, so that view learns this too.
    if (!('record' in result)) {
      receiptWithheld.value = true;
      return;
    }
    // While a guard is pending, keep the terminal receipt for a cancelled
    // navigation without overriding the user's destination.
    if (attempt === null || attempt !== navigationAttempt(router)) return;

    await router.push({
      name: 'Receipt link',
      params: { receiptIdentifier },
      query: { ts: Date.now().toString() },
    });
  };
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
  const isRefused = computed(() => isReceiptRefusal(error.value));
  const receiptRouteOff = useReceiptRouteOff(usePublicApi);

  // The server burned the secret and gave no receipt. It refuses the receipt
  // page to this guest too, so the view must not send the user there.
  const receiptWithheld = ref(false);

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => {
      // The error callback runs first, so `error` is the error of this call.
      if (options?.showsReceiptRefusal && isRefused.value) return;
      notifications.show(message, severity as NotificationSeverity, 'top');
    },
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => (error.value = err),
  };

  // Composable async handler
  const { wrap, createError } = useAsyncHandler(defaultAsyncHandlerOptions);

  const view = { router, store, receiptIdentifier, passphrase, receiptWithheld };
  const requestBurn = useBurnRequest(view);

  const fetch = async () =>
    wrap(async () => {
      error.value = null;
      return store.fetch(receiptIdentifier);
    });

  const submitBurn = (unseen: boolean) =>
    wrap(async () => {
      if (!unseen && !canBurn.value) {
        throw createError('Cannot burn this secret', 'human', 'error'); // fires synchronously fyi
      }
      await requestBurn(unseen);
    });

  const burn = () => submitBurn(false);

  /**
   * Burns the secret for a view with no receipt: the server refuses the
   * receipt to this guest, so the view has no state to check first. After
   * it, `receiptWithheld`, `isRefused` and `isUnavailable` tell the result.
   */
  const burnUnseen = () => {
    error.value = null;
    return submitBurn(true);
  };

  const reset = () => {
    // Reset local state
    passphrase.value = '';
    error.value = null;
    isLoading.value = false;
    receiptWithheld.value = false;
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
    receiptWithheld,

    // Computed
    canBurn: computed(() => store.canBurn),
    isUnavailable,
    isRefused,
    receiptRouteOff,

    // Actions
    fetch,
    refreshOutcome: (options: { passive: boolean }) =>
      store.refreshOutcome(receiptIdentifier, options),
    burn,
    burnUnseen,
    reset,
  };
}


/**
 * Suggestions:
 * 1. Consider adding validation for the passphrase before attempting to burn
 * 2. Add proper cleanup in case the component is unmounted during async operations
 */

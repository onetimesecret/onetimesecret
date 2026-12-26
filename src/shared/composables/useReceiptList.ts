// src/shared/composables/useReceiptList.ts

import { ApplicationError } from '@/schemas';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { storeToRefs } from 'pinia';
import { computed, getCurrentScope, ref } from 'vue';

import { AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';

/**
 * Composable for managing receipt list operations
 * Provides a unified interface for interacting with receipt list store
 */
export function useReceiptList() {
  const store = useReceiptListStore();
  const notifications = useNotificationsStore();
  const pageScope = getCurrentScope();

  // Extract store refs
  const { records, details, count, listLoadFailed } = storeToRefs(store);

  // Access recordCount directly from store
  const recordCount = computed(() => store.recordCount());

  // Local state
  const isLoading = ref(false);
  const error = ref<ApplicationError | null>(null);

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => {
      // A late failure still gets logged, but belongs to the view that requested it.
      if (pageScope?.active !== false) notifications.show(message, severity, 'top');
    },
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => (error.value = err),
  };

  // Composable async handler
  const { wrap } = useAsyncHandler(defaultAsyncHandlerOptions);

  // A view shows its error panel in place of the list for as long as `error`
  // is set, so an error from an earlier attempt must not outlive a later
  // success. Each attempt the user asked for starts without one.
  const clearError = () => {
    error.value = null;
  };

  /**
   * Fetch receipt list
   */
  const fetch = async () =>
    wrap(async () => {
      clearError();
      return await store.fetchList();
    });

  /**
   * Refresh receipt records
   * @param force - Force refresh regardless of initialization status
   */
  const refreshRecords = (force = false) =>
    wrap(async () => {
      clearError();
      await store.refreshRecords(force);
    });

  const refreshOnWorkspaceEntry = () =>
    wrap(() => {
      clearError();
      // The dashboard may have populated the cache before this navigation.
      // Share the layout's read for this entry, even when rows are cached.
      return store.refreshOnWorkspaceEntry(true);
    });

  const { retry, retrying, refreshInBackground } = useListRecovery(store, clearError);

  /**
   * Reset the receipt list store
   */
  const reset = () => {
    // Reset local state
    error.value = null;
    isLoading.value = false;

    // Reset store state
    store.$reset();
  };

  return {
    // State
    records,
    details,
    count,
    isLoading,
    listLoadFailed,
    retrying,
    error,

    // Computed
    recordCount,

    // Actions
    fetch,
    refreshRecords,
    refreshOnWorkspaceEntry,
    retry,
    refreshInBackground,
    reset,
  };
}

function useListRecovery(store: ReturnType<typeof useReceiptListStore>, clearError: () => void) {
  // Keep the current list or retry panel in place during these reads.
  const { wrap: wrapSilent } = useAsyncHandler({ notify: false });

  // Keep the button mounted while the user waits, even if a background
  // read started before the click returns a valid but older snapshot.
  const retrying = ref(false);
  let retryRevision = 0;
  const retry = async () => {
    if (retrying.value) return;
    const revision = ++retryRevision;
    retrying.value = true;
    clearError();
    try {
      // Active request. The panel reports a failure without a second toast.
      await wrapSilent(() => store.fetchList());
    } finally {
      if (revision === retryRevision) retrying.value = false;
    }
  };

  // Timer and visibility reads are passive. Only a valid response from a
  // read started since the last click can end the retry early.
  const refreshInBackground = () =>
    wrapSilent(async () => {
      const revision = retryRevision;
      const list = await store.fetchList({ passive: true, silent: true });
      if (list && revision === retryRevision) {
        clearError();
        retrying.value = false;
      }
    });

  return { retry, retrying, refreshInBackground };
}

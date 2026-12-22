// src/shared/composables/useReceiptList.ts

import { ApplicationError } from '@/schemas';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { storeToRefs } from 'pinia';
import { computed, ref } from 'vue';

import { AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';

/**
 * Composable for managing receipt list operations
 * Provides a unified interface for interacting with receipt list store
 */
export function useReceiptList() {
  const store = useReceiptListStore();
  const notifications = useNotificationsStore();

  // Extract store refs
  const { records, details, count } = storeToRefs(store);

  // Access recordCount directly from store
  const recordCount = computed(() => store.recordCount());

  // Local state
  const isLoading = ref(false);
  const error = ref<ApplicationError | null>(null);

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => (error.value = err),
  };

  // Composable async handler
  const { wrap } = useAsyncHandler(defaultAsyncHandlerOptions);

  // Background handler: no toast, no loading flag (the list must not flip to
  // its skeleton every few minutes) and no error state (a failed background
  // refresh leaves the list the person was looking at in place).
  const { wrap: wrapBackground } = useAsyncHandler({ notify: false });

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
      return store.refreshOnWorkspaceEntry();
    });

  /**
   * Reload the list for a timer or a tab-visibility change: nobody asked for
   * it, so it is declared passive (it does not count as session activity) and
   * it fails silently. Never call this from a click or from navigation; use
   * {@link refreshRecords}.
   *
   * A failed background refresh changes nothing, including an error that is
   * already shown. One that returns a valid list clears that error: the list
   * is loaded now.
   */
  const refreshInBackground = () =>
    wrapBackground(async () => {
      const list = await store.fetchList({ passive: true, silent: true });
      if (list) clearError();
    });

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
    error,

    // Computed
    recordCount,

    // Actions
    fetch,
    refreshRecords,
    refreshOnWorkspaceEntry,
    refreshInBackground,
    reset,
  };
}

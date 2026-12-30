<!-- src/apps/secret/components/RecentSecretsTable.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import SecretLinksTable from '@/apps/secret/components/SecretLinksTable.vue';
  import { useBackgroundRefresh } from '@/shared/composables/useBackgroundRefresh';
  import { useListCountAnnouncement } from '@/shared/composables/useListCountAnnouncement';
  import { receiptRouteFor, useRecentSecrets } from '@/shared/composables/useRecentSecrets';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { receiptPageEnabled } from '@/shared/utils/receiptPage';
  import { ref, onMounted, computed, watch } from 'vue';

  export interface Props {
    /** Whether to show the workspace mode toggle checkbox. Default true. */
    showWorkspaceModeToggle?: boolean;
    /** Share a pending receipt read with WorkspaceLayout. */
    shareWorkspaceEntryRead?: boolean;
    /** Receipt returned by the form on this dashboard. */
    createdReceiptId?: string;
  }

  const props = withDefaults(defineProps<Props>(), {
    showWorkspaceModeToggle: true,
    shareWorkspaceEntryRead: false,
    createdReceiptId: undefined,
  });

  const { t } = useI18n();
  const {
    records,
    hasRecords,
    listLoadFailed,
    workspaceMode,
    toggleWorkspaceMode,
    fetch,
    fetchOnWorkspaceEntry,
    refreshStatuses,
    guestStatusPending,
    guestStorageFailed,
    guestReadFailed,
    guestDismissFailed,
    retryGuestSave,
    refreshInBackground,
    clear,
    updateMemo,
    isAuthenticated,
    currentScope,
    scopeLabel,
  } = useRecentSecrets();

  // Compute the description based on current scope
  const scopeDescription = computed(() => {
    if (!isAuthenticated.value || !currentScope.value || !scopeLabel.value) {
      return '';
    }

    const keyMap: Record<string, string> = {
      org: 'web.secrets.scope_org',
      domain: 'web.secrets.scope_domain',
    };

    const key = keyMap[currentScope.value];
    return key ? t(key, { name: scopeLabel.value }) : '';
  });

  // Without the receipt page creators always stay on the page (staysOnPage),
  // so there is no choice to offer.
  const showStayToggle = computed(() => props.showWorkspaceModeToggle && receiptPageEnabled());

  const tableId = ref(`recent-secrets-${Math.random().toString(36).substring(2, 9)}`);

  // Screen readers hear a changed item count, not every change inside a row.
  const initialLoadDone = ref(false);
  const countAnnouncement = useListCountAnnouncement(
    () => records.value.length,
    () => initialLoadDone.value
  );

  // A successful creation can precede its list entry. Keep the previous
  // row's Copy and Open out of reach until the refresh has caught up.
  const refreshingReceiptId = ref<string>();
  const refreshAfterCreation = async (id: string) => {
    refreshingReceiptId.value = id;
    try {
      await fetch();
    } finally {
      if (refreshingReceiptId.value === id) refreshingReceiptId.value = undefined;
    }
  };
  const unlistedReceipt = computed(() => {
    const id = props.createdReceiptId;
    if (!isAuthenticated.value || !id) return;
    if (refreshingReceiptId.value !== id && !listLoadFailed.value) return;
    return records.value.some((record) => record.extid === id) ? undefined : id;
  });
  const receiptRoute = computed(() => receiptRouteFor({ extid: unlistedReceipt.value }));

  // Hiding the entire table blurs an open memo editor and can save a
  // partial draft. Omit only the share links from the displayed rows.
  const displayRecords = computed(() =>
    unlistedReceipt.value
      ? records.value.map((record) => ({ ...record, secretExtid: undefined }))
      : records.value
  );

  const showLoading = computed(
    () => isAuthenticated.value && !initialLoadDone.value && !hasRecords.value
  );
  const showRetry = computed(() => {
    if (!isAuthenticated.value) return records.value.some((record) => record.statusUnknown);
    if (unlistedReceipt.value) return listLoadFailed.value;
    return initialLoadDone.value && !hasRecords.value && listLoadFailed.value;
  });
  const showTable = computed(() => {
    if (hasRecords.value) return true;
    if (!isAuthenticated.value) return !guestStorageFailed.value;
    return !showLoading.value && !showRetry.value && !unlistedReceipt.value;
  });
  const retryingList = ref(false);
  const retrying = computed(() =>
    isAuthenticated.value ? retryingList.value : guestStatusPending.value
  );
  const retryMessage = computed(() => {
    if (!showRetry.value) return '';
    if (retrying.value) return t('web.COMMON.loading');
    return isAuthenticated.value
      ? t('web.dashboard.fetch_error_description')
      : t('web.secrets.guest_status_check_failed');
  });
  const retry = async () => {
    if (retrying.value) return;
    if (!isAuthenticated.value) return refreshStatuses();
    retryingList.value = true;
    try {
      // The panel already reports failure. A late toast could otherwise
      // ask for another retry after a background read restored the list.
      await fetch({ silent: true });
    } finally {
      retryingList.value = false;
    }
  };

  const readWarning = computed(() =>
    hasRecords.value ? t('web.secrets.guest_read_partial') : t('web.secrets.guest_read_failed')
  );
  const storageRetryLabel = computed(() => {
    if (hasRecords.value) return t('web.secrets.guest_save_retry');
    return guestReadFailed.value
      ? t('web.secrets.guest_read_retry')
      : t('web.secrets.guest_dismiss_retry');
  });

  // Replace the alert text on every unsuccessful retry, even when the wording repeats.
  const saveAttempts = ref(0);
  const retrySave = () => {
    retryGuestSave();
    if (guestStorageFailed.value) saveAttempts.value++;
  };

  // A successful retry or a background read can remove the focused button.
  const retryButton = ref<HTMLButtonElement | null>(null);
  const saveButton = ref<HTMLButtonElement | null>(null);
  const dismissButton = ref<HTMLButtonElement | null>(null);
  const heading = ref<HTMLElement | null>(null);
  const focusHeading = useRestoreFocus(heading);
  watch([showRetry, guestStorageFailed], async ([showLoad, showSave]) => {
    if (!showSave) saveAttempts.value = 0;
    const lostLoadFocus = !showLoad && retryButton.value?.matches(':focus');
    const lostSaveFocus = !showSave && saveButton.value?.matches(':focus');
    if (!lostLoadFocus && !lostSaveFocus) return;
    await focusHeading();
    if (heading.value?.matches(':focus')) heading.value.scrollIntoView({ block: 'center' });
  });

  // A background status change can recover the list and replace Dismiss
  // without the guest activating either retry button.
  watch(guestReadFailed, () => {
    if (dismissButton.value?.matches(':focus')) void focusHeading();
  });

  // Background refresh: every 5 minutes while the tab is visible, and when the
  // tab becomes visible again (throttled against rapid tab switching).
  // Authenticated users re-fetch from the API; guests sync local statuses.
  // Nobody initiated these requests, so they are silent and, signed in,
  // passive: they do not count as session activity.
  const backgroundRefresh = useBackgroundRefresh(refreshInBackground);

  // The load on arrival is navigation: an ordinary, active request.
  // For guest users, also refresh statuses from server to sync with actual state
  onMounted(async () => {
    const loadInitialRecords = props.shareWorkspaceEntryRead ? fetchOnWorkspaceEntry : fetch;
    try {
      await loadInitialRecords();
      if (!isAuthenticated.value) {
        await refreshStatuses();
      }
    } finally {
      initialLoadDone.value = true;
    }
    backgroundRefresh.start();
  });

  const saveNotice = ref<HTMLElement | null>(null);
  const focusAfterDismiss = useRestoreFocus(() => saveButton.value ?? heading.value);
  const dismissAllRecents = async (event: MouseEvent) => {
    // The first click can put the recovered list's button under the pointer.
    // A double-click should dismiss only the list the guest started with.
    if (event.detail > 1) return;
    saveAttempts.value = 0;
    clear();
    await focusAfterDismiss();
    if (guestStorageFailed.value) saveNotice.value?.scrollIntoView?.({ block: 'nearest' });
  };

  // Method to update memo for a record
  const handleUpdateMemo = (id: string, memo: string) => {
    updateMemo(id, memo);
  };

  // Expose fetch for parent components to trigger refresh
  defineExpose({
    fetch,
    refreshAfterCreation,
  });
</script>

<template>
  <section
    aria-labelledby="recent-secrets-heading"
    class="pb-8">
    <div class="mb-4 flex items-center justify-between">
      <div>
        <h2
          id="recent-secrets-heading"
          ref="heading"
          tabindex="-1"
          class="text-lg font-medium text-gray-600 dark:text-gray-300">
          {{ t('web.LABELS.receipts') }}
        </h2>
        <p
          v-if="scopeDescription"
          class="text-sm text-gray-500 dark:text-gray-400">
          {{ scopeDescription }}
        </p>
      </div>

      <div class="flex items-center gap-3">
        <!-- Workspace mode toggle (hideable via prop for dashboard chip control) -->
        <template v-if="showStayToggle">
          <label
            class="flex cursor-pointer items-center gap-2"
            :title="t('web.secrets.workspace_mode_description')">
            <input
              type="checkbox"
              :checked="workspaceMode"
              @change="toggleWorkspaceMode()"
              class="size-4 rounded border-gray-300 text-brand-600 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-700" />
            <span class="text-sm text-gray-600 dark:text-gray-300">
              {{ t('web.secrets.workspace_mode') }}
            </span>
          </label>

          <span
            v-if="hasRecords"
            class="text-gray-300 dark:text-gray-600"
            >|</span
          >
        </template>

        <span
          v-if="hasRecords"
          class="text-sm text-gray-500 dark:text-gray-400">
          {{ t('web.LABELS.items_count', { count: records.length }) }}
        </span>
        <!-- A recovered list has a different Dismiss action. Return focus to the heading. -->
        <button
          v-if="hasRecords && !isAuthenticated"
          :key="guestReadFailed ? 'partial' : 'all'"
          ref="dismissButton"
          @click="dismissAllRecents"
          :aria-describedby="guestReadFailed ? `${tableId}-save-error` : undefined"
          class="rounded p-1.5 text-gray-500 hover:bg-gray-100 hover:text-gray-700 max-sm:me-2
            dark:text-gray-400 dark:hover:bg-gray-800 dark:hover:text-gray-200"
          :aria-label="t('web.LABELS.dismiss')"
          type="button">
          <svg
            xmlns="http://www.w3.org/2000/svg"
            class="size-4"
            fill="none"
            viewBox="0 0 24 24"
            stroke="currentColor"
            aria-hidden="true"
            focusable="false">
            <path
              stroke-linecap="round"
              stroke-linejoin="round"
              stroke-width="2"
              d="M6 18L18 6M6 6l12 12" />
          </svg>
          <span class="sr-only">{{ t('web.LABELS.dismiss') }}</span>
        </button>
      </div>
    </div>

    <!-- Exists from the first render: a status element is announced when its text changes -->
    <p
      class="sr-only"
      role="status"
      data-testid="recent-count-status">
      {{ guestStorageFailed && !hasRecords ? '' : countAnnouncement }}
    </p>

    <div :id="tableId">
      <div role="status" class="text-sm font-medium text-emerald-800 dark:text-emerald-300">
        <p
          v-if="unlistedReceipt"
          data-testid="unlisted-receipt"
          class="mb-3">
          {{ t('web.receipt.created_success') }}
          <RouterLink
            v-if="receiptRoute"
            :to="receiptRoute"
            class="ms-1 underline">
            {{ t('web.TITLES.receipt') }}
          </RouterLink>
        </p>
      </div>
      <p
        v-if="showLoading"
        role="status"
        class="py-6 text-center text-sm text-gray-600 dark:text-gray-300">
        {{ t('web.COMMON.loading') }}
      </p>
      <!-- Browser storage and the status check can fail independently. -->
      <div
        v-if="!isAuthenticated"
        ref="saveNotice"
        :class="{
          'mb-3 space-y-3 rounded-lg border border-amber-500 p-4 text-center': guestStorageFailed,
        }">
        <p
          :id="`${tableId}-save-error`"
          role="alert"
          class="text-sm text-gray-700 dark:text-gray-200">
          <span
            v-if="guestStorageFailed"
            :key="saveAttempts">
            <span
              v-if="guestReadFailed"
              class="block">
              {{ readWarning }}
            </span>
            <span
              v-if="guestDismissFailed"
              class="block">
              {{ t('web.secrets.guest_dismiss_failed') }}
            </span>
            <span
              v-if="hasRecords && !guestReadFailed"
              class="block">
              {{
                saveAttempts
                  ? t('web.secrets.guest_save_failed_again')
                  : t('web.secrets.guest_save_failed')
              }}
            </span>
          </span>
        </p>
        <button
          v-if="guestStorageFailed"
          ref="saveButton"
          :aria-describedby="`${tableId}-save-error`"
          type="button"
          class="btn-secondary"
          data-testid="receipt-save-retry"
          @click="retrySave">
          {{ storageRetryLabel }}
        </button>
      </div>
      <!-- Mount the live region before a background check can fail. -->
      <div
        :class="{
          'space-y-3 rounded-lg border border-gray-200 p-4 text-center dark:border-gray-700': showRetry,
        }">
        <p
          :id="`${tableId}-message`"
          role="status"
          class="text-sm text-gray-700 dark:text-gray-200">
          {{ retryMessage }}
        </p>
        <button
          v-if="showRetry"
          ref="retryButton"
          :aria-describedby="`${tableId}-message`"
          type="button"
          class="btn-secondary"
          data-testid="receipt-list-retry"
          :aria-disabled="retrying"
          @click="retry">
          {{ unlistedReceipt ? t('web.secrets.guest_read_retry') : t('web.secrets.receipt_load_retry') }}
        </button>
      </div>
      <!-- Keep existing rows mounted during an outage, including any open memo editor. -->
      <SecretLinksTable
        v-if="showTable"
        :records="displayRecords"
        :created-receipt-id="createdReceiptId"
        :aria-labelledby="'recent-secrets-heading'"
        @update:memo="handleUpdateMemo" />
    </div>
  </section>
</template>

<!-- src/apps/workspace/dashboard/DashboardRecent.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import TableSkeleton from '@/shared/components/closet/TableSkeleton.vue';
  import EmptyState from '@/shared/components/ui/EmptyState.vue';
  import ErrorDisplay from '@/shared/components/ui/ErrorDisplay.vue';
  import SecretReceiptTable from '@/apps/secret/components/SecretReceiptTable.vue';
  import { useBackgroundRefresh } from '@/shared/composables/useBackgroundRefresh';
  import { useListCountAnnouncement } from '@/shared/composables/useListCountAnnouncement';
  import { useReceiptList } from '@/shared/composables/useReceiptList';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { onMounted, computed, ref, useId, watch } from 'vue';

  // Define props
  interface Props {}
  defineProps<Props>();

  const { t } = useI18n(); // auto-import
  const {
    details,
    recordCount,
    isLoading,
    listLoadFailed,
    refreshOnWorkspaceEntry,
    refreshInBackground,
    retry,
    error,
  } = useReceiptList();

  const sectionId = ref(`dashboard-recent-${Math.random().toString(36).substring(2, 9)}`);
  const recentHeadingId = `dashboard-recent-heading-${useId()}`;
  const showRetry = computed(() => listLoadFailed.value || !!error.value);
  const hasVisibleHeading = computed(
    () => !showRetry.value && !isLoading.value && recordCount.value > 0
  );

  const retrying = ref(false);
  async function retryList() {
    if (retrying.value) return;
    retrying.value = true;
    try {
      await retry();
    } finally {
      retrying.value = false;
    }
  }

  // Both a retry and a background refresh can remove the focused button.
  // The named section is present even when the confirmed list is empty.
  const section = ref<HTMLElement | null>(null);
  const retryButton = ref<HTMLButtonElement | null>(null);
  const focusList = useRestoreFocus(section);
  watch(showRetry, async (visible) => {
    if (visible || !retryButton.value?.matches(':focus')) return;
    await focusList();
    if (section.value?.matches(':focus')) section.value.scrollIntoView({ block: 'start' });
  });

  // Add computed properties for revealed and pending receipts
  const revealedReceipts = computed(() => details.value?.revealed_receipts ?? []);
  const pendingReceipts = computed(() => details.value?.pending_receipts ?? []);

  // Statuses refresh every 5 minutes while the tab is visible, and when it
  // becomes visible again. Those requests are passive: an unattended dashboard
  // must still reach its inactivity deadline.
  const backgroundRefresh = useBackgroundRefresh(refreshInBackground);

  // Screen readers hear a changed item count, not every change inside a row.
  const initialLoadDone = ref(false);
  const countAnnouncement = useListCountAnnouncement(
    () => recordCount.value,
    () => initialLoadDone.value
  );

  // The load on arrival is navigation: an ordinary, active request.
  onMounted(async () => {
    await refreshOnWorkspaceEntry();
    initialLoadDone.value = true;
    backgroundRefresh.start();
  });
</script>

<template>
  <div class="container mx-auto max-w-2xl">
    <section
      :id="sectionId"
      ref="section"
      tabindex="-1"
      :aria-labelledby="hasVisibleHeading ? recentHeadingId : undefined"
      :aria-label="hasVisibleHeading ? undefined : t('web.LABELS.title_recent_secrets')"
      class="mt-6">
      <!-- Exists from the first render: a status element is announced when its text changes -->
      <p
        class="sr-only"
        role="status"
        data-testid="recent-count-status">
        {{ countAnnouncement }}
      </p>

      <TableSkeleton v-if="isLoading" />

      <div
        v-else-if="showRetry"
        class="space-y-3 rounded-lg border border-gray-200 p-4 text-center dark:border-gray-700">
        <div role="status">
          <span v-if="retrying">{{ t('web.COMMON.loading') }}</span>
          <ErrorDisplay
            v-else-if="error"
            :error="error" />
          <span v-else>{{ t('web.dashboard.fetch_error_description') }}</span>
        </div>
        <button
          ref="retryButton"
          type="button"
          class="btn-secondary"
          data-testid="receipt-list-retry"
          :aria-disabled="retrying"
          @click="retryList">
          {{ t('web.secrets.receipt_load_retry') }}
        </button>
      </div>

      <div v-else>
        <!-- Section header with count -->
        <div
          v-if="hasVisibleHeading"
          class="mb-4 flex items-center justify-between">
          <!-- prettier-ignore-attribute class -->
          <div>
            <h2
              :id="recentHeadingId"
              class="text-lg font-medium text-gray-600 dark:text-gray-300">
              {{ t('web.LABELS.title_recent_secrets') }}
            </h2>
          </div>

          <div
            class="flex items-center gap-3">
            <span class="text-sm text-gray-500 dark:text-gray-400">
              {{ t('web.LABELS.items_count', { count: recordCount }) }}
            </span>
          </div>
        </div>

        <!-- Content area -->
        <div>
          <SecretReceiptTable
            v-if="recordCount > 0"
            :pending-receipts="pendingReceipts"
            :revealed-receipts="revealedReceipts"
            :is-loading="isLoading" />
          <EmptyState
            :showAction="true"
            v-else
            action-route="/"
            :action-text="t('web.secrets.create_a_secret')">
            <template #title>
              {{ t('web.dashboard.title_no_recent_secrets') }}
            </template>
            <template #description>
              <div>{{ t('web.dashboard.get_started_by_creating_your_first_secret') }}</div>
              <div>{{ t('web.secrets.theyll_appear_here_once_youve_shared_them') }}</div>
            </template>
          </EmptyState>
        </div>
      </div>
    </section>
  </div>
</template>

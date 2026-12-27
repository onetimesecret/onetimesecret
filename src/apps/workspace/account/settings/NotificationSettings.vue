<!-- src/apps/workspace/account/settings/NotificationSettings.vue -->

<script setup lang="ts">
  import SettingsLayout from '@/apps/workspace/layouts/SettingsLayout.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { useAccountStore } from '@/shared/stores/accountStore';
  import { isAxiosError } from 'axios';
  import { computed, onMounted, ref, useId, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  const { t } = useI18n();
  const accountStore = useAccountStore();

  const isLoading = ref(true);
  const loadFailed = ref(false);
  const needsReload = computed(
    () => loadFailed.value || (!isLoading.value && accountStore.notificationNeedsReload)
  );
  const reloadButton = ref<HTMLButtonElement | null>(null);
  const focusReload = useRestoreFocus(reloadButton);
  const revealSwitch = ref<HTMLButtonElement | null>(null);
  const focusSwitch = useRestoreFocus(revealSwitch);
  const error = ref<string | null>(null);

  // The switch has no visible text of its own; its accessible name and
  // description come from the title and description paragraphs beside it.
  const revealLabelId = `notify-on-reveal-label-${useId()}`;
  const revealDescriptionId = `notify-on-reveal-description-${useId()}`;

  const notifyOnReveal = computed(() => accountStore.account?.cust?.notify_on_reveal ?? false);

  async function checkFailedSave(cause: unknown, requested: boolean) {
    // An unreadable success reply already triggered a read in the store.
    if (!isAxiosError(cause) || cause.config?.method !== 'post') {
      loadFailed.value = true;
      return;
    }

    // A timeout, lost connection or gateway error can follow a completed save.
    const status = cause.response?.status;
    if (!status || status === 408 || status >= 500) {
      await loadPreference();
      if (loadFailed.value || notifyOnReveal.value === requested) return;
    }
    error.value = t('web.settings.notifications.error_updating');
  }

  const handleToggleNotifyOnReveal = async () => {
    if (isLoading.value) return;
    isLoading.value = true;
    error.value = null;

    const requested = !notifyOnReveal.value;
    const customerId = accountStore.account?.cust.extid;
    try {
      await accountStore.updateNotificationPreference('notify_on_reveal', requested);
    } catch (cause) {
      // A returning view owns its own read. Don't cancel it or reload a reset account.
      if (!revealSwitch.value || customerId !== accountStore.account?.cust.extid) return;
      await checkFailedSave(cause, requested);
    } finally {
      isLoading.value = false;
    }
  };

  const loadPreference = async () => {
    isLoading.value = true;
    try {
      await accountStore.fetch({ requireNotificationPreference: true });
      loadFailed.value = false;
    } catch {
      loadFailed.value = true;
    } finally {
      isLoading.value = false;
    }
  };

  const retryLoad = async () => {
    if (isLoading.value) return;
    // Keep the reload button mounted until the retry succeeds.
    loadFailed.value = true;
    error.value = null;
    await loadPreference();
    await focusSwitch();
  };

  watch(needsReload, (needed) => {
    if (needed && revealSwitch.value?.matches(':focus')) void focusReload();
  });

  onMounted(() => {
    if (!accountStore.notificationSaving) return loadPreference();

    // A previous visit may still be saving. Read after it settles, even on failure.
    // Vue stops this watcher if we leave again before the save finishes.
    watch(
      () => accountStore.notificationSaving,
      () => {
        // Resetting the account also clears pending saves.
        if (accountStore.account) void loadPreference();
      },
      { once: true }
    );
  });
</script>

<template>
  <SettingsLayout>
    <div class="space-y-8">
      <!-- Notification Settings -->
      <section
        class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
        <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
          <div class="flex items-start gap-3">
            <OIcon
              collection="heroicons"
              name="bell-solid"
              class="mt-0.5 size-5 shrink-0 text-gray-500 dark:text-gray-400"
              aria-hidden="true" />
            <div class="min-w-0 flex-1">
              <h2 class="text-lg font-medium text-gray-600 dark:text-gray-300">
                {{ t('web.settings.notifications.title') }}
              </h2>
              <p class="mt-1 text-sm leading-tight text-gray-600 dark:text-gray-400">
                {{ t('web.settings.notifications.description') }}
              </p>
            </div>
          </div>
        </div>

        <div class="divide-y divide-gray-200 dark:divide-gray-700">
          <!-- Secret Reveal Notifications -->
          <div class="px-6 py-4">
            <div class="flex items-center justify-between">
              <div class="flex items-center gap-3">
                <OIcon
                  collection="heroicons"
                  name="eye-solid"
                  class="size-5 text-gray-500 dark:text-gray-400"
                  aria-hidden="true" />
                <div>
                  <p
                    :id="revealLabelId"
                    class="font-medium text-gray-900 dark:text-white">
                    {{ t('web.settings.notifications.reveal_notifications.title') }}
                  </p>
                  <p
                    :id="revealDescriptionId"
                    class="text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.settings.notifications.reveal_notifications.description') }}
                  </p>
                </div>
              </div>

              <button
                v-if="needsReload"
                ref="reloadButton"
                type="button"
                class="btn-secondary"
                :aria-disabled="isLoading"
                :aria-busy="isLoading"
                @click="retryLoad">
                {{ t('web.LABELS.reload') }}
              </button>
              <span
                v-else-if="!accountStore.account"
                role="status">
                {{ t('web.COMMON.loading') }}
              </span>
              <button
                v-else
                ref="revealSwitch"
                type="button"
                role="switch"
                :aria-checked="notifyOnReveal"
                :aria-labelledby="revealLabelId"
                :aria-describedby="revealDescriptionId"
                :aria-disabled="isLoading"
                @click="handleToggleNotifyOnReveal"
                :class="[
                  notifyOnReveal
                    ? 'bg-brand-600 dark:bg-brand-500'
                    : 'bg-gray-200 dark:bg-gray-700',
                  'relative inline-flex h-6 w-11 shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors duration-200 ease-in-out focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 focus:outline-none aria-disabled:cursor-not-allowed aria-disabled:opacity-50',
                ]"
                :aria-busy="isLoading">
                <span
                  aria-hidden="true"
                  :class="[
                    notifyOnReveal ? 'translate-x-5' : 'translate-x-0',
                    'pointer-events-none inline-block size-5 rounded-full bg-white shadow ring-0 transition duration-200 ease-in-out',
                  ]"></span>
              </button>
            </div>

            <p
              v-if="needsReload || error"
              role="alert"
              class="mt-3 text-sm text-red-700 dark:text-red-300">
              {{ needsReload ? t('web.dashboard.fetch_error_description') : error }}
            </p>

            <!-- Help text -->
            <p class="mt-3 text-xs text-gray-500 dark:text-gray-400">
              {{ t('web.settings.notifications.reveal_notifications.help') }}
            </p>
          </div>
        </div>
      </section>

      <!-- Info Box -->
      <section
        class="rounded-lg border border-blue-200 bg-blue-50 p-4 dark:border-blue-800 dark:bg-blue-900/20">
        <div class="flex items-start gap-3">
          <OIcon
            collection="heroicons"
            name="information-circle-solid"
            class="mt-0.5 size-5 shrink-0 text-blue-500 dark:text-blue-400"
            aria-hidden="true" />
          <div class="text-sm text-blue-700 dark:text-blue-300">
            <p>{{ t('web.settings.notifications.privacy_note') }}</p>
          </div>
        </div>
      </section>
    </div>
  </SettingsLayout>
</template>

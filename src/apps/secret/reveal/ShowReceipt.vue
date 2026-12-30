<!-- src/apps/secret/reveal/ShowReceipt.vue -->

<script setup lang="ts">
  import BurnButtonForm from '@/apps/secret/components/receipt/BurnButtonForm.vue';
  import ReceiptFAQ from '@/apps/secret/components/receipt/ReceiptFAQ.vue';
  import SecretLink from '@/apps/secret/components/receipt/SecretLink.vue';
  import StatusBadge from '@/apps/secret/components/receipt/StatusBadge.vue';
  import TimelineDisplay from '@/apps/secret/components/receipt/TimelineDisplay.vue';
  import ReceiptSkeleton from '@/shared/components/closet/ReceiptSkeleton.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import NeedHelpModal from '@/shared/components/modals/NeedHelpModal.vue';
  import CopyButton from '@/shared/components/ui/CopyButton.vue';
  import { useReceipt } from '@/shared/composables/useReceipt';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { useUnrecoverableContent } from '@/shared/composables/useUnrecoverableContent';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { storeToRefs } from 'pinia';
  import { onMounted, onUnmounted, computed, nextTick, ref } from 'vue';
  import { useI18n } from 'vue-i18n';

  import UnknownReceipt from './UnknownReceipt.vue';

  // Define props
  interface Props {
    receiptIdentifier: string;
  }
  const props = defineProps<Props>();

  const { t } = useI18n();

  // State for delayed warning message
  const showWarning = ref(false);
  const warningMessage = ref<HTMLElement | null>(null);

  const passwordField = ref<HTMLTextAreaElement>();
  const manualCopyMessage = ref<HTMLElement>();
  const showManualCopy = ref(false);

  const offerManualCopy = async (focusUnchanged: boolean) => {
    showManualCopy.value = true;
    if (!focusUnchanged || !passwordField.value) return;

    passwordField.value.focus();
    passwordField.value.select();
    // A tap near the bottom of a phone screen can leave the new message below it.
    await nextTick();
    if (document.activeElement === passwordField.value) {
      manualCopyMessage.value?.scrollIntoView?.({ block: 'nearest' });
    }
  };

  // A failed request can leave a previous receipt in the shared store.
  // Only an explicit missing or gone response (isUnavailable) warrants the
  // unavailable view; any other failure shows the load error with a retry.
  const { record, details, isLoading, error, isUnavailable, fetch, refreshOutcome, reset } =
    useReceipt(props.receiptIdentifier);
  const started = ref(false);

  // The loading state replaces the retry button, and focus with it. Once the
  // read settles, focus goes to the button again or to what replaced it.
  const retryButton = ref<HTMLElement | null>(null);
  const result = ref<HTMLElement | null>(null);
  const focusResult = useRestoreFocus(() => retryButton.value ?? result.value);
  const retry = async () => {
    await fetch();
    await focusResult();
  };

  // A generated value is shown here once: the receipt fetch itself consumes
  // that one-time display server-side, so from the request going out until the
  // value leaves the screen an automatic page reload (a lazy chunk that failed
  // to load, an ended session; see src/utils/forcedPageLoad.ts) must stand
  // down. isLoading covers the fetch in flight.
  useUnrecoverableContent(
    () => isLoading.value || (!error.value && !!(details.value?.show_secret && details.value?.secret_value))
  );

  const linkExpired = ref(false);
  const checking = ref(false);
  const active = computed(
    () =>
      !record.value?.is_expired &&
      !record.value?.is_destroyed &&
      !record.value?.is_burned &&
      !record.value?.is_revealed
  );

  const isAvailable = computed(() => active.value && !linkExpired.value);
  const unconfirmed = computed(() => active.value && linkExpired.value);
  const recipient = computed(() => {
    if (record.value?.recipient_name) return record.value.recipient_name;
    const recipients = record.value?.recipients;
    return Array.isArray(recipients) ? recipients.join(', ') : recipients;
  });

  const checkOutcome = async (options: { passive: boolean }) => {
    if (!unconfirmed.value || checking.value) return;
    checking.value = true;
    try {
      await refreshOutcome(options);
    } finally {
      checking.value = false;
    }
  };

  const timeline = ref<HTMLElement | null>(null);
  const outcomeRetry = ref<HTMLButtonElement | null>(null);
  const focusOutcome = useRestoreFocus(() => outcomeRetry.value ?? timeline.value);
  const retryOutcome = async () => {
    await checkOutcome({ passive: false });
    await focusOutcome();
  };

  const onDeadline = (elapsedWhileOpen: boolean) => {
    linkExpired.value = true;
    // If the clock was already past the deadline, we just read the receipt.
    if (elapsedWhileOpen) void checkOutcome({ passive: true });
  };

  // The receipt-page Burn action is shown unless ui.capabilities.burn is
  // explicitly disabled. An unset flag (undefined) is treated as enabled,
  // matching the config default of true.
  const bootstrapStore = useBootstrapStore();
  const { uiCapabilities } = storeToRefs(bootstrapStore);
  const showBurn = computed(() => uiCapabilities.value?.burn !== false);
  const helpEnabled = computed(() => bootstrapStore.ui?.help?.enabled ?? true);

  // A new tab can have a blank history entry. Only offer Back when Vue
  // Router recorded a previous route on the way to this receipt.
  const hasPreviousRoute = Boolean(window.history.state?.back);
  const returnClasses = [
    'mb-4 mt-2 inline-flex items-center gap-2 text-lg font-medium',
    'text-gray-600 hover:text-gray-800 dark:text-gray-300 dark:hover:text-gray-200',
  ];

  // No watcher on the identifier: the router mounts a new instance of this
  // view for another receipt (routeViewKey), and useReceipt is bound to the
  // identifier it was created with.
  onMounted(() => {
    started.value = true;
    fetch();

    // Delay showing the warning message for better screen reader experience
    // This ensures the page has loaded and user has context before the warning is announced
    setTimeout(() => {
      showWarning.value = true;
    }, 1500); // 1.5 second delay for optimal timing
  });

  // Ensure cleanup when component unmounts
  onUnmounted(() => {
    reset();
  });
</script>

<template>
  <div class="flex flex-col">
    <div class="container mx-auto px-4">
      <button
        v-if="hasPreviousRoute"
        type="button"
        :class="returnClasses"
        @click="$router.back()">
        <OIcon
          collection="heroicons"
          name="arrow-left"
          size="6" />
        {{ t('web.COMMON.back') }}
      </button>
      <!-- UnknownReceipt already provides its own home link. -->
      <router-link
        v-else-if="!isUnavailable"
        to="/"
        :class="returnClasses">
        <OIcon
          collection="heroicons"
          name="arrow-left"
          size="6" />
        {{ t('web.layout.return_to_home') }}
      </router-link>

      <ReceiptSkeleton v-if="!started || isLoading" />

      <div
        v-else-if="isUnavailable"
        ref="result"
        tabindex="-1"
        class="focus:outline-none">
        <UnknownReceipt />
      </div>

      <div
        v-else-if="error || !record || !details"
        class="mx-auto my-14 max-w-3xl space-y-6 text-center">
        <p
          role="alert"
          data-testid="receipt-load-error"
          class="text-gray-800 dark:text-gray-200">
          {{ t('web.dashboard.fetch_error_description') }}
        </p>
        <button
          ref="retryButton"
          type="button"
          data-testid="receipt-load-retry"
          class="btn-secondary"
          @click="retry">
          {{ t('web.secrets.receipt_load_retry') }}
        </button>
      </div>

      <div
        v-else-if="record && details"
        ref="result"
        tabindex="-1"
        class="mx-auto max-w-3xl space-y-10 focus:outline-none">
        <!-- Main Card with Enhanced Styling -->
        <!-- prettier-ignore-attribute class -->
        <div
          class="overflow-hidden rounded-xl border border-gray-200/60
          bg-gradient-to-br from-white to-gray-50/30
          shadow-[0_4px_16px_rgb(0,0,0,0.08),0_1px_4px_rgb(0,0,0,0.06)]
          backdrop-blur-sm
          dark:border-gray-700/60 dark:from-slate-900 dark:to-slate-800/30
          dark:shadow-none">
          <!-- Secret Link Header -->
          <section
            v-if="isAvailable"
            class="relative"
            aria-labelledby="secret-header"
            data-testid="receipt-secret-link">
            <SecretLink
              :record="record"
              :details="details"
              :is-initial-view="!record.is_previewed" />
          </section>

          <!-- Recipient + Memo Section -->
          <div
            v-if="details.show_recipients || record.memo"
            class="border-t border-gray-200/60 p-4 sm:p-6 dark:border-gray-700/40">
            <!-- Recipient (primary): who this secret is for -->
            <!-- prettier-ignore-attribute class -->
            <h3
              v-if="details.show_recipients"
              class="flex flex-wrap items-center gap-x-2 gap-y-1
                text-lg font-semibold text-gray-900 dark:text-white">
              <span class="flex items-center gap-2 text-gray-500 dark:text-gray-400">
                <OIcon
                  collection="mdi"
                  name="email-outline"
                  class="size-5 shrink-0 text-brand-500 dark:text-brand-400" />
                {{ t('web.COMMON.sent_to') }}
              </span>
              <span class="min-w-0 wrap-anywhere">{{ recipient }}</span>
            </h3>

            <!-- Memo (secondary): supporting context -->
            <p
              v-if="record.memo"
              class="flex flex-wrap items-start gap-1 text-sm text-gray-600 dark:text-gray-400"
              :class="{ 'mt-2 sm:pl-7': details.show_recipients }">
              <span class="flex items-center gap-2 text-gray-500 dark:text-gray-400">
                <OIcon
                  v-if="!details.show_recipients"
                  collection="mdi"
                  name="text-box-outline"
                  class="size-4 shrink-0 text-gray-400 dark:text-gray-500" />
                {{ t('incoming.memo_label') }}:
              </span>
              <span class="min-w-0 wrap-anywhere">{{ record.memo }}</span>
            </p>
          </div>

          <!-- Secret Value with Enhanced Styling -->
          <!-- prettier-ignore-attribute class -->
          <section
            v-if="details.show_secret && details.secret_value"
            class="border-y border-gray-200/60 bg-gray-50 p-4 sm:p-6
            dark:border-gray-700/60 dark:bg-gray-800/60">
            <!-- prettier-ignore-attribute class -->
            <textarea
              ref="passwordField"
              readonly
              :aria-label="t('web.secrets.generated_password_label')"
              :value="details.secret_value"
              :rows="details.display_lines || 3"
              class="w-full resize-none whitespace-pre
              rounded-lg border-2 border-gray-200 bg-white px-4 py-3
              font-mono text-base leading-tight tracking-wide text-gray-900 shadow-sm transition-colors
              focus:border-brand-500 focus:ring-2 focus:ring-brand-500
              dark:border-gray-700 dark:bg-gray-900 dark:text-gray-100 dark:focus:border-brand-400"></textarea>
            <div class="mt-3 flex w-full items-center justify-between">
              <p
                ref="warningMessage"
                class="flex items-center gap-2 text-sm"
                role="alert"
                aria-live="polite"
                :class="{ invisible: !showWarning }">
                <OIcon
                  collection="material-symbols"
                  name="warning"
                  class="size-4 shrink-0 text-amber-600 dark:text-amber-400"
                  aria-hidden="true" />
                {{ t('web.receipt.only_see_once') }}
              </p>
              <CopyButton
                class="ml-auto"
                :text="details.secret_value"
                :label-context="t('web.secrets.generated_password_label')"
                @copy-failed="offerManualCopy"
                @copied="showManualCopy = false" />
            </div>
            <p
              ref="manualCopyMessage"
              role="status"
              class="text-sm text-gray-700 dark:text-gray-300">
              <span
                v-if="showManualCopy"
                class="mt-3 block">
                {{ t('web.receipt.copy_password_manually') }}
              </span>
            </p>
          </section>

          <!-- Encrypted Content Placeholder -->
          <!-- prettier-ignore-attribute class -->
          <section
            v-if="isAvailable && (!details.show_secret || !details.secret_value)"
            class="border-y border-gray-200/60 bg-gradient-to-r from-gray-200 to-gray-100 p-4 sm:p-6
            dark:border-gray-700/60 dark:from-gray-800/80 dark:to-gray-800/30">
            <!-- prettier-ignore-attribute class -->
            <div
              class="flex items-center justify-between py-2 font-mono
              text-gray-400 dark:text-gray-500">
              <div class="flex flex-1 items-center">
                <span class="inline-block w-full overflow-hidden">
                  <span class="select-none blur-sm">•••••••••••••••••••••••••••••••••••••••</span>
                </span>
                <OIcon
                  collection="heroicons"
                  name="lock-closed"
                  class="ml-2 size-4 shrink-0 text-gray-400" />
              </div>
              <!-- prettier-ignore-attribute class -->
              <span
                class="rounded-full bg-gray-50 px-2 py-1
                text-xs font-medium text-gray-600 ring-1 ring-inset ring-gray-500/20
                dark:bg-gray-700 dark:text-gray-300 dark:ring-gray-500/30">
                {{ t('web.LABELS.encrypted') }}
              </span>
            </div>
          </section>

          <!-- Status & Timeline with Improved Layout -->
          <section
            class="p-4 sm:p-6"
            ref="timeline"
            tabindex="-1"
            aria-labelledby="section-status"
            data-testid="receipt-status">
            <div class="mb-3 flex items-center justify-between">
              <h2
                id="section-status"
                class="flex items-center text-base font-medium text-gray-600 dark:text-gray-300">
                <OIcon
                  collection="material-symbols"
                  name="history"
                  class="mr-2"
                  size="5" />
                {{ t('web.LABELS.timeline') }}
              </h2>
              <div
                v-if="unconfirmed"
                class="flex flex-wrap items-center justify-end gap-2 text-sm">
                <span role="status">
                  {{ t('web.COMMON.status') }} ·
                  {{ checking ? t('web.COMMON.loading') : t('web.COMMON.unknown') }}
                </span>
                <button
                  v-if="!checking"
                  ref="outcomeRetry"
                  type="button"
                  class="btn-secondary"
                  @click="retryOutcome">
                  {{ t('web.secrets.receipt_load_retry') }}
                </button>
              </div>
              <StatusBadge
                v-else
                :record="record"
                :expires-in="details?.secret_realttl ?? undefined" />
            </div>

            <TimelineDisplay
              :record="record"
              :details="details"
              @expired="onDeadline" />
          </section>

          <!-- Actions Section with Improved Layout -->
          <!-- prettier-ignore-attribute class -->
          <section
            v-if="isAvailable && showBurn"
            class="border-t border-gray-200/60 bg-gray-50 p-4 sm:p-6
            dark:border-gray-700/60 dark:bg-gray-800/30"
            aria-labelledby="section-actions">
            <h2
              id="section-actions"
              class="sr-only">
              {{ t('web.LABELS.actions') }}
            </h2>

            <BurnButtonForm
              :record="record"
              :details="details" />
          </section>
        </div>

        <!-- Help Section with Card Styling -->
        <!-- prettier-ignore-attribute class -->
        <section
          v-if="isAvailable && helpEnabled"
          aria-labelledby="section-help"
          class="relative rounded-xl border border-gray-200/60
          bg-white/60 p-4 shadow-sm backdrop-blur-sm sm:p-6
          dark:border-gray-700/60 dark:bg-gray-800/60">
          <NeedHelpModal>
            <template #content>
              <ReceiptFAQ
                :record="record"
                :details="details" />
            </template>
          </NeedHelpModal>
        </section>
      </div>
    </div>
  </div>
</template>

<style scoped></style>

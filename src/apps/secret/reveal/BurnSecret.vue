<!-- src/apps/secret/reveal/BurnSecret.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useReceipt } from '@/shared/composables/useReceipt';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { computed, onMounted, onUnmounted, ref } from 'vue';

  interface Props {
    receiptIdentifier: string;
  }
  const props = defineProps<Props>();

  const { t } = useI18n();
  const {
    record,
    details,
    isLoading,
    isUnavailable,
    isRefused,
    receiptRouteOff,
    receiptWithheld,
    passphrase,
    fetch,
    burn,
    burnUnseen,
    reset,
  } = useReceipt(props.receiptIdentifier, { showsReceiptRefusal: true });

  // A failed GET can leave an earlier receipt in the store. Capture this
  // load separately because later form errors use the same error ref.
  //
  // 'refused': the server refuses the receipt to a guest while the guest
  // receipt route is off, and still burns the secret for it. The page then
  // asks for the burn with no receipt: it shows no data of the secret, and
  // it does not know if the secret has a passphrase.
  const loadState = ref<'pending' | 'ready' | 'refused' | 'unavailable' | 'failed'>('pending');
  const hasReceipt = computed(() =>
    loadState.value === 'ready' && !!record.value && (record.value.is_destroyed || !!details.value)
  );
  const isRefusedLoad = computed(() => loadState.value === 'refused');
  // The read failed, or it gave no receipt to show. The user can try again.
  const isFailedLoad = computed(
    () => !hasReceipt.value && !isRefusedLoad.value && loadState.value !== 'unavailable'
  );
  const showsForm = computed(() =>
    isRefusedLoad.value ? !receiptWithheld.value : hasReceipt.value && !record.value?.is_destroyed
  );
  const asksPassphrase = computed(() => isRefusedLoad.value || !!details.value?.has_passphrase);
  // The receipt page is the way back, except for a guest that it refuses.
  const cancelPath = computed(() => (isRefusedLoad.value ? '/' : `/${record.value?.receipt_path}`));

  // Runs on arrival, and again when the user asks after a failed load (retry).
  const load = async () => {
    loadState.value = 'pending';
    // The settings of the site say that the server refuses this read.
    if (receiptRouteOff.value) {
      loadState.value = 'refused';
      return;
    }
    if (await fetch()) {
      loadState.value = 'ready';
      return;
    }
    // The server can have newer settings than this page.
    if (isRefused.value) loadState.value = 'refused';
    else loadState.value = isUnavailable.value ? 'unavailable' : 'failed';
  };

  // The loading state replaces the retry button, and focus with it. Once the
  // read settles, focus goes to the button again or to what replaced it.
  const retryButton = ref<HTMLElement | null>(null);
  const result = ref<HTMLElement | null>(null);
  const focusResult = useRestoreFocus(() => retryButton.value ?? result.value);
  const retry = async () => {
    await load();
    await focusResult();
  };

  // The loading state replaces the form during a burn, and focus with it.
  // After the burn, focus goes to the passphrase field of the form that came
  // back, or to what the page shows in its place.
  const passField = ref<HTMLElement | null>(null);
  const focusAfterBurn = useRestoreFocus(() => passField.value ?? result.value);
  const confirmBurn = async () => {
    const unseen = isRefusedLoad.value;
    const before = record.value;
    await (unseen ? burnUnseen() : burn());
    // The server refuses the receipt for a burn that burns nothing. For a
    // page with no receipt, it also does not find a deleted receipt. The
    // page has no more to offer for either.
    if (isRefused.value || (unseen && isUnavailable.value)) loadState.value = 'unavailable';
    // The server can have newer settings than this page, and answer a burn
    // with the receipt. Only that answer changes the receipt during a burn
    // with no receipt, so the page has the receipt of this secret now. It
    // shows it if it stays: a cancelled navigation stops the redirect.
    else if (unseen && record.value !== before && record.value?.is_destroyed) loadState.value = 'ready';
    await focusAfterBurn();
  };

  onMounted(load);

  onUnmounted(reset);
</script>

<template>
  <div>
    <!-- Loading State -->
    <div
      v-if="loadState === 'pending' || isLoading"
      class="animate-pulse motion-reduce:animate-none space-y-4"
      role="status"
      aria-live="polite"
      aria-busy="true">
      <div class="h-20 rounded-lg bg-gray-200 dark:bg-gray-700"></div>
      <div class="mx-auto h-10 w-3/4 rounded-lg bg-gray-200 dark:bg-gray-700"></div>
      <span class="sr-only">{{ t('web.COMMON.loading') }}</span>
    </div>

    <!-- Destroyed/Invalid State -->
    <!-- prettier-ignore-attribute class -->
    <div
      v-else-if="!showsForm"
      ref="result"
      tabindex="-1"
      role="alert"
      class="space-y-4 rounded-lg
        border-l-4 border-red-500
        bg-red-50 p-5 shadow-sm focus:outline-none
        dark:border-red-600 dark:bg-red-900/30">
      <!-- Status Message -->
      <div class="flex items-center space-x-3">
        <OIcon
          collection="heroicons"
          name="exclamation-circle-16-solid"
          class="size-6 text-red-500 dark:text-red-400" />
        <p class="text-base font-medium text-red-800 dark:text-red-200">
          <template v-if="loadState === 'unavailable'">
            {{ t('web.secrets.information_no_longer_available') }}
          </template>
          <template v-else-if="isRefusedLoad">
            {{ t('web.secrets.permanently_deleted') }}
          </template>
          <template v-else-if="!hasReceipt">
            {{ t('web.dashboard.fetch_error_description') }}
          </template>
          <template v-else-if="record?.is_revealed">
            {{ t('web.secrets.viewed_on_record_received', [record?.revealed]) }}
          </template>
          <template v-else-if="record?.is_burned">
            {{ t('web.secrets.deleted_on_record_burned', [record?.burned]) }}
          </template>
          <template v-else>
            {{ t('web.secrets.permanently_deleted') }}
          </template>
        </p>
      </div>

      <!-- Action Buttons -->
      <div class="flex flex-col gap-3 sm:flex-row">
        <!-- prettier-ignore-attribute class -->
        <router-link
          v-if="hasReceipt && record?.receipt_path && !receiptWithheld"
          :to="{ name: 'Receipt link', params: { receiptIdentifier: record.identifier } }"
          class="flex-1 rounded-lg
            bg-white px-4 py-2.5 text-center font-brand font-medium
            text-gray-700 shadow-sm transition
            hover:bg-gray-200
            focus:outline-none focus:ring-2 focus:ring-red-500 dark:bg-gray-700
            dark:text-gray-200 dark:hover:bg-gray-600"
          :aria-label="t('web.account.back_to_details')">
          {{ t('web.account.back_to_details') }}
        </router-link>
        <!-- prettier-ignore-attribute class -->
        <button
          v-if="isFailedLoad"
          ref="retryButton"
          type="button"
          data-testid="receipt-load-retry"
          class="flex-1 rounded-lg
            bg-white px-4 py-2.5 text-center font-brand font-medium
            text-gray-700 shadow-sm transition
            hover:bg-gray-200
            focus:outline-none focus:ring-2 focus:ring-red-500 dark:bg-gray-700
            dark:text-gray-200 dark:hover:bg-gray-600"
          @click="retry">
          {{ t('web.secrets.receipt_load_retry') }}
        </button>
        <!-- prettier-ignore-attribute class -->
        <router-link
          to="/"
          class="flex-1 rounded-lg
            bg-red-600 px-4 py-2.5 text-center font-brand font-medium
            text-white shadow-sm transition
            hover:bg-red-700
            focus:outline-none focus:ring-2 focus:ring-red-500 focus:ring-offset-2
            dark:bg-red-700 dark:hover:bg-red-600">
          {{ t('web.LABELS.create_new_secret') }}
        </router-link>
      </div>
    </div>

    <!-- Active Secret State -->
    <div
      v-else
      ref="result"
      tabindex="-1"
      class="focus:outline-none">
      <div class="mb-6">
        <h1
          v-if="asksPassphrase"
          class="mt-2 text-xl font-medium text-gray-800 dark:text-gray-200">
          {{ t('web.COMMON.burn_this_secret_aria') }}
        </h1>
        <h2
          v-if="!isRefusedLoad"
          class="text-xl text-gray-600 dark:text-gray-400">
          {{ t('web.COMMON.secret') }}: {{ record?.secret_shortid?.slice(0, 4) }}
        </h2>
      </div>

      <form
        @submit.prevent="confirmBurn"
        class="space-y-4">
        <div v-if="asksPassphrase">
          <label
            for="passField"
            class="mb-2 block text-sm font-medium text-gray-700 dark:text-gray-300">
            {{
              isRefusedLoad
                ? t('web.secrets.burn_passphrase_if_set')
                : t('web.COMMON.enter_passphrase_here')
            }}
          </label>
          <!-- prettier-ignore-attribute class -->
          <input
            type="password"
            v-model="passphrase"
            id="passField"
            ref="passField"
            class="w-full rounded-md
              border border-gray-300 bg-white px-3 py-2
              focus:outline-none focus:ring-2 focus:ring-brand-500
              dark:border-gray-600 dark:bg-gray-800 dark:text-gray-200" />
        </div>
        <!-- prettier-ignore-attribute class -->
        <button
          type="submit"
          :disabled="isLoading"
          data-testid="burn-page-submit"
          class="group flex w-full items-center justify-center rounded-md
            bg-amber-400 px-4 py-2 text-gray-800 duration-200
            hover:bg-amber-500
            focus:outline-none focus:ring-2 focus:ring-amber-400 focus:ring-offset-2
            dark:focus:ring-offset-gray-800"
          aria-describedby="burn-action-description">
          <OIcon
            collection=""
            name="heroicons-fire-20-solid"
            class="mr-1 size-5 transition-all group-hover:rotate-12 group-hover:scale-125"
            aria-hidden="true" />
          {{ t('web.COMMON.word_confirm') }}: {{ t('web.COMMON.burn_this_secret') }}
        </button>
        <!-- prettier-ignore-attribute class -->
        <a
          :href="cancelPath"
          class="mx-auto block w-3/4 rounded bg-gray-200 px-4 py-2 text-center
            text-gray-700 transition duration-200 hover:bg-gray-300
            dark:bg-gray-700 dark:text-gray-200 dark:hover:bg-gray-600">
          {{ t('web.COMMON.word_cancel') }}
        </a>
        <p
          id="burn-action-description"
          class="mt-10 text-center text-base text-gray-600 dark:text-gray-400">
          {{ t('web.COMMON.burn_this_secret_confirm_hint') }}
        </p>
        <div class="pb-16"></div>
      </form>
    </div>
  </div>
</template>

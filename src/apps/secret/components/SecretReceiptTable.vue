<!-- src/apps/secret/components/SecretReceiptTable.vue -->

<!--
  Console-style dashboard receipts feed.
  Lists pending and revealed receipts using SecretReceiptTableItem.
  Self-evident row design — no table headers needed.
-->

<script setup lang="ts">
import { useI18n } from 'vue-i18n';
import OIcon from '@/shared/components/icons/OIcon.vue';
import SecretReceiptTableItem from '@/apps/secret/components/SecretReceiptTableItem.vue';
import { provideShareLinkCopy } from '@/apps/secret/composables/useShareLinkCopy';
import type { ReceiptList } from '@/schemas/shapes/v3/receipt';
import { receiptReferences } from '@/shared/utils/receiptReferences';
import { computed, useId } from 'vue';

const { t } = useI18n();
provideShareLinkCopy();
const revealedHeadingId = `revealed-receipts-heading-${useId()}`;

interface Props {
  pendingReceipts: ReceiptList[];
  revealedReceipts: ReceiptList[];
  isLoading: boolean;
}

const props = defineProps<Props>();
const references = computed(() =>
  receiptReferences([...props.pendingReceipts, ...props.revealedReceipts])
);
</script>

<template>
  <div
    class="space-y-8"
    v-cloak>
    <template v-if="isLoading">
      <!-- Loading indicator -->
      <div class="text-justify">
        <p class="text-gray-600 dark:text-gray-400">
          {{ t('web.COMMON.loading_ellipses') }}
        </p>
      </div>
    </template>
    <template v-else>
      <!-- Pending Receipts Section (not yet revealed) -->
      <section
        class="mb-8"
        :aria-label="t('web.dashboard.title_not_received')">
        <!-- Console-style list with pending receipts -->
        <!-- prettier-ignore-attribute class -->
        <div
          v-if="pendingReceipts && pendingReceipts.length > 0"
          class="relative overflow-hidden rounded-lg border border-gray-200/60 bg-white/60 p-4 shadow-sm
            backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <ul
            class="divide-y-0"
            role="list"
            :aria-label="t('web.dashboard.title_not_received')">
            <SecretReceiptTableItem
              v-for="(item, idx) in pendingReceipts"
              :key="item.identifier === item.shortid ? references.get(item) : item.identifier"
              :secret-receipt="item"
              :index="idx + 1"
              :receipt-reference="references.get(item)"
              :is-last="idx === pendingReceipts.length - 1" />
          </ul>
        </div>

        <!-- Empty state for not received -->
        <!-- prettier-ignore-attribute class -->
        <div
          v-else
          class="rounded-xl border border-gray-200 bg-gray-50/50 p-6 text-center
            dark:border-gray-700/50 dark:bg-slate-800/20">
          <div class="flex flex-col items-center justify-center">
            <OIcon
              collection="heroicons"
              name="document-text"
              class="mb-3 size-10 text-gray-400 dark:text-gray-500"
              aria-hidden="true" />
            <p class="text-gray-600 dark:text-gray-400">
              {{ t('web.COMMON.go_on_then') }}
              <router-link
                to="/"
                class="text-brand-500 hover:underline">
                {{ t('web.COMMON.share_a_secret') }}
              </router-link>
            </p>
          </div>
        </div>
      </section>

      <!-- Revealed Receipts Section -->
      <section
        class="mb-8"
        :aria-labelledby="revealedHeadingId">
        <h3
          :id="revealedHeadingId"
          class="mb-4 text-lg font-medium text-gray-600 dark:text-gray-300">
          {{ t('web.dashboard.title_received') }}
        </h3>

        <!-- Console-style list with revealed receipts -->
        <!-- prettier-ignore-attribute class -->
        <div
          v-if="revealedReceipts && revealedReceipts.length > 0"
          class="relative overflow-hidden rounded-lg border border-gray-200/60 bg-white/60 p-4 shadow-sm
            backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <ul
            class="divide-y-0"
            role="list"
            :aria-label="t('web.dashboard.title_received')">
            <SecretReceiptTableItem
              v-for="(item, idx) in revealedReceipts"
              :key="item.identifier === item.shortid ? references.get(item) : item.identifier"
              :secret-receipt="item"
              :index="idx + 1"
              :receipt-reference="references.get(item)"
              :is-last="idx === revealedReceipts.length - 1" />
          </ul>
        </div>

        <!-- Empty state for received -->
        <!-- prettier-ignore-attribute class -->
        <div
          v-else
          class="rounded-xl border border-gray-200 bg-gray-50/50 p-6 text-center
            dark:border-gray-700/50 dark:bg-slate-800/20">
          <div class="flex flex-col items-center justify-center">
            <OIcon
              collection="heroicons"
              name="inbox-arrow-down"
              class="mb-3 size-10 text-gray-400 dark:text-gray-500"
              aria-hidden="true" />
            <p class="text-gray-600 dark:text-gray-400">
              {{ t('web.COMMON.word_none') }}
            </p>
          </div>
        </div>
      </section>
    </template>
  </div>
</template>

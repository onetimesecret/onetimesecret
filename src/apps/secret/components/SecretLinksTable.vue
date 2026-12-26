<!-- src/apps/secret/components/SecretLinksTable.vue -->

<script setup lang="ts">
import { useI18n } from 'vue-i18n';
import OIcon from '@/shared/components/icons/OIcon.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { receiptReferences } from '@/shared/utils/receiptReferences';
import { computed, useId } from 'vue';

import SecretLinksTableRow from './SecretLinksTableRow.vue';

const { t } = useI18n();

// The caller's aria-labelledby is not a prop: it falls through to the root
// group below.
const props = defineProps<{
  records: RecentSecretRecord[];
  createdReceiptId?: string;
}>();

const emit = defineEmits<{
  'update:memo': [id: string, memo: string];
}>();

const handleUpdateMemo = (id: string, memo: string) => {
  emit('update:memo', id, memo);
};

const hasSecrets = computed(() => props.records.length > 0);
// Account history can include receipts from earlier sessions.
const onlyLocalReceipts = computed(() => props.records.every((record) => record.source === 'local'));

const confirmationId = useId();

// A refresh can retire the link while leaving its receipt in the list.
// A preview alone still allows copying.
function isCreatedLink(record: RecentSecretRecord) {
  return (
    !!props.createdReceiptId &&
    record.extid === props.createdReceiptId &&
    !!record.secretExtid &&
    record.ttl > 0 &&
    !record.isDestroyed &&
    !record.isExpired &&
    !record.isBurned &&
    !record.isRevealed
  );
}

// Guest rows keep their session numbers. For account rows, use the receipt
// short ID, not record.shortid (which belongs to the secret).
const rows = computed(() => {
  const sorted = [...props.records].sort((a, b) => b.createdAt.getTime() - a.createdAt.getTime());
  const references = receiptReferences(
    sorted.flatMap(({ source, originalRecord }) =>
      source === 'api' && 'shortid' in originalRecord ? [originalRecord] : []
    )
  );
  const numbered = sorted.map((record, i) => ({
    record,
    index: sorted.length - i,
    reference: references.get(record.id),
    created: isCreatedLink(record),
  }));
  const match = numbered.findIndex((row) => row.created);
  if (match > 0) numbered.unshift(...numbered.splice(match, 1));
  return numbered;
});

const handleCopy = () => {
  // Copy feedback is now handled by the tooltip in SecretLinksTableRow
};
</script>

<template>
  <div class="mt-6" role="group">
    <p
      role="status"
      class="text-sm font-medium text-emerald-800 dark:text-emerald-300">
      <span
        v-if="rows[0]?.created"
        :id="confirmationId"
        class="mb-2 block"
        data-testid="created-receipt">
        {{ t('web.receipt.created_success_key', { shortKey: `#${rows[0].reference ?? rows[0].index}` }) }}
      </span>
    </p>

    <!-- No secrets state -->
    <div
      v-if="!hasSecrets"
      class="flex flex-col items-center justify-center rounded-xl border border-gray-200
        bg-gray-50/50 py-10 dark:border-gray-700/50 dark:bg-slate-800/20"
      role="status">
      <OIcon
        collection="heroicons"
        name="document-text"
        class="mb-3 size-12 text-gray-300 dark:text-gray-600"
        aria-hidden="true" />
      <p class="text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.dashboard.title_no_recent_secrets') }}
      </p>
    </div>

    <!-- Timeline list with secrets -->
    <div
      v-else
      class="flow-root rounded-lg border border-gray-200/60 bg-white/60 p-4 shadow-sm backdrop-blur-sm
        dark:border-gray-700/60 dark:bg-gray-800/60 sm:p-6">
      <span v-if="onlyLocalReceipts" class="sr-only">
        {{ t('web.LABELS.caption_recent_secrets') }}
      </span>

      <ul role="list" class="-mb-2">
        <SecretLinksTableRow
          v-for="({ record, index, reference, created }, position) in rows"
          :key="record.id"
          :record="record"
          :index="index"
          :receipt-reference="reference"
          :is-last="position === rows.length - 1"
          :class="created && [
            'rounded-md bg-emerald-50 dark:bg-emerald-950',
            'ring-4 ring-emerald-50 dark:ring-emerald-950',
          ]"
          :copy-description-id="created ? confirmationId : undefined"
          @copy="handleCopy"
          @update:memo="handleUpdateMemo" />
      </ul>
    </div>
  </div>
</template>

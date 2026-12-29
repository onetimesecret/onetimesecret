<!-- src/apps/secret/components/SecretLinksTable.vue -->

<script setup lang="ts">
import { useMemoNavigation } from '@/apps/secret/composables/useMemoNavigation';
import { provideShareLinkCopy } from '@/apps/secret/composables/useShareLinkCopy';
import OIcon from '@/shared/components/icons/OIcon.vue';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { useMousePressed } from '@vueuse/core';
import { computed, useId, useTemplateRef } from 'vue';
import { useI18n } from 'vue-i18n';

import SecretLinksTableRow from './SecretLinksTableRow.vue';

const { t } = useI18n();
provideShareLinkCopy();
const { editingMemo } = useMemoNavigation();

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
  const numbered = sorted.map((record, i) => ({
    record,
    key: record.extid ? record.id : record.receiptReference ?? record.id,
    index: record.guestReceiptNumber ?? sorted.length - i,
    created: isCreatedLink(record),
  }));
  const match = numbered.findIndex((row) => row.created);
  if (match > 0) numbered.unshift(...numbered.splice(match, 1));
  return numbered;
});

// Pressing another row blurs the editor before the click. Keep the
// target under the pointer until the press ends.
const { pressed } = useMousePressed({ target: useTemplateRef('list'), capture: true });

// Moving a keyed row can blur its input and submit an unfinished memo.
// Keep the relative order of existing rows while an editor is open, but
// always use the latest statuses, conflicts and list membership.
const displayRows = computed<typeof rows.value>((previous) => {
  const current = rows.value;
  if (!previous || (!editingMemo.value && !pressed.value)) return current;

  const order = new Map(previous.map(({ key }, i) => [key, i]));
  // Show new arrivals below the edit, unless this tab just created the link.
  const position = (row: (typeof current)[number]) =>
    order.get(row.key) ?? (row.created ? -1 : order.size);
  return [...current].sort((a, b) => position(a) - position(b));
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
        {{ t('web.receipt.created_success_key', {
          shortKey: `#${rows[0].record.receiptReference ?? rows[0].index}`,
        }) }}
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

      <ul
        ref="list"
        role="list"
        class="-mb-2">
        <SecretLinksTableRow
          v-for="({ record, key, index, created }, position) in displayRows"
          :key="key"
          :record="record"
          :index="index"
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

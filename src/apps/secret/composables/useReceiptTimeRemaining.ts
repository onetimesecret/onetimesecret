// src/apps/secret/composables/useReceiptTimeRemaining.ts

import { useDurationFormat } from '@/shared/composables/useDurationFormat';
import type { RecentSecretRecord } from '@/shared/composables/useRecentSecrets';
import { formatTTL } from '@/utils/formatters';
import { computed } from 'vue';

export function useReceiptTimeRemaining(record: () => RecentSecretRecord) {
  const { formatDuration } = useDurationFormat();
  return computed(() => {
    const { source, ttl } = record();
    // The guest clock ticks in seconds in the final minute. The compact
    // formatter floors to whole minutes and would show zero while still live.
    return source === 'local' && ttl <= 60 ? formatDuration(ttl) : formatTTL(ttl);
  });
}

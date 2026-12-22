// src/apps/secret/composables/useShareLinkCopy.ts

import { useClipboard } from '@/shared/composables/useClipboard';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';

/**
 * Copy button of a receipt row (the homepage rows and the /recent rows).
 *
 * Built on useClipboard, which reports a refused or unavailable clipboard
 * and clears its reset timer when the row is removed. On top of that:
 *
 * - a failed copy shows an error message, since the row has no field to
 *   select the link from;
 * - `copyStatus` is the text for the row's `role="status"` element, so a
 *   screen reader hears the result (the button only changes its look).
 */
export function useShareLinkCopy() {
  const { t } = useI18n();
  const notifications = useNotificationsStore();
  const { isCopied, copyToClipboard } = useClipboard();

  const copyStatus = computed(() => (isCopied.value ? t('web.COMMON.copied_to_clipboard') : ''));

  /** @returns whether the link reached the clipboard */
  const copyShareLink = async (link: string): Promise<boolean> => {
    const copied = await copyToClipboard(link);
    if (!copied) {
      notifications.show(t('web.receipt.copy_link_failed'), 'error', 'top');
    }
    return copied;
  };

  return { isCopied, copyStatus, copyShareLink };
}

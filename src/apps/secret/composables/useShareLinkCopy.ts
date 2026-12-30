// src/apps/secret/composables/useShareLinkCopy.ts

import { useClipboard } from '@/shared/composables/useClipboard';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { computed, inject, onScopeDispose, provide, shallowReactive, type InjectionKey } from 'vue';
import { useI18n } from 'vue-i18n';

interface CopyFeedback {
  latest: symbol | null;
  confirmed: symbol | null;
}

const feedbackKey: InjectionKey<CopyFeedback> = Symbol('shareLinkCopy');

function createFeedback() {
  return shallowReactive<CopyFeedback>({ latest: null, confirmed: null });
}

/** Share only row identity within this list. Links stay with their own rows. */
export function provideShareLinkCopy() {
  provide(feedbackKey, createFeedback());
}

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
  const { isCopied: copiedRecently, copyToClipboard } = useClipboard();
  const feedback = inject(feedbackKey, createFeedback, true);
  const row = Symbol();
  const isCopied = computed(() => feedback.confirmed === row && copiedRecently.value);

  const copyStatus = computed(() => (isCopied.value ? t('web.COMMON.copied_to_clipboard') : ''));

  onScopeDispose(() => {
    if (feedback.latest === row) {
      feedback.latest = null;
      feedback.confirmed = null;
    }
  });

  function reportResult(copied: boolean) {
    if (feedback.latest !== row) {
      // An earlier denial is irrelevant. A late success may have overwritten
      // the newer link, so neither row can reliably indicate what will paste.
      if (copied) feedback.confirmed = null;
      return false;
    }
    if (copied) {
      feedback.confirmed = row;
    } else {
      notifications.show(t('web.receipt.copy_link_failed'), 'error', 'top');
    }
    return copied;
  }

  let writing = false;

  /** Only confirm a successful write while it is still the latest attempt. */
  const copyShareLink = async (link: string): Promise<boolean> => {
    if (writing) return false;

    // Starting a copy in any row retires the previous result immediately.
    feedback.latest = row;
    feedback.confirmed = null;
    if (
      notifications.severity === 'error' &&
      notifications.message === t('web.receipt.copy_link_failed')
    ) {
      notifications.hide();
    }

    writing = true;
    try {
      return reportResult(await copyToClipboard(link));
    } finally {
      writing = false;
    }
  };

  return { isCopied, copyStatus, copyShareLink };
}

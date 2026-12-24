import { useClipboard } from '@/shared/composables/useClipboard';
import { computed, nextTick, ref, useId, type ComputedRef } from 'vue';
import { useI18n } from 'vue-i18n';

/** Keep the visible button and the recipient's live region in sync. */
export function useSecretCopy(isMarkdown: ComputedRef<boolean>, defaultDescriptionId?: string) {
  const { t } = useI18n();
  const { isCopied, copyToClipboard } = useClipboard();
  const copyFailed = ref(false);
  const statusEl = ref<HTMLElement>();
  const writing = ref(false);

  // Readers returning to the content after a failed copy need the same
  // instructions as the live region, even after switching to Source.
  const copyStatusId = useId();
  const contentDescriptionId = computed(() =>
    copyFailed.value ? copyStatusId : defaultDescriptionId
  );

  const copyButtonText = computed(() =>
    isCopied.value ? t('web.STATUS.copied') : t('web.LABELS.copy_to_clipboard')
  );
  const copyStatus = computed(() => {
    if (copyFailed.value && isMarkdown.value) {
      return t('web.secrets.copy_markdown_manually', { source: t('web.secrets.markdown_source') });
    }
    if (copyFailed.value) return t('web.secrets.copy_content_manually');
    return isCopied.value ? t('web.secrets.secret_content_copied_to_clipboard') : '';
  });

  async function copySecretContent(value?: string) {
    if (value === undefined || writing.value) return;
    const focusAtStart = document.activeElement;
    const scrollAtStart = window.scrollY;
    writing.value = true;
    // A second attempt can begin before the first success indicator expires.
    isCopied.value = false;
    copyFailed.value = false;
    try {
      copyFailed.value = !(await copyToClipboard(value));
    } finally {
      writing.value = false;
    }

    // The button can be the last visible row on a phone. Wait for the
    // guidance to render, but leave readers who moved elsewhere in place.
    if (!copyFailed.value) return;
    await nextTick();
    if (document.activeElement === focusAtStart && window.scrollY === scrollAtStart) {
      statusEl.value?.scrollIntoView?.({ block: 'nearest', inline: 'nearest' });
    }
  }

  return {
    isCopied,
    writing,
    copyButtonText,
    copyFailed,
    copyStatus,
    copyStatusId,
    contentDescriptionId,
    statusEl,
    copySecretContent,
  };
}

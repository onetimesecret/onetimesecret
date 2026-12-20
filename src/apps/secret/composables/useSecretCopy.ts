import { useClipboard } from '@/shared/composables/useClipboard';
import { computed, ref, type ComputedRef } from 'vue';
import { useI18n } from 'vue-i18n';

/** Keep the visible button and the recipient's live region in sync. */
export function useSecretCopy(isMarkdown: ComputedRef<boolean>) {
  const { t } = useI18n();
  const { isCopied, copyToClipboard } = useClipboard();
  const copyFailed = ref(false);
  const writing = ref(false);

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
    writing.value = true;
    // A second attempt can begin before the first success indicator expires.
    isCopied.value = false;
    copyFailed.value = false;
    try {
      copyFailed.value = !(await copyToClipboard(value));
    } finally {
      writing.value = false;
    }
  }

  return { isCopied, writing, copyButtonText, copyFailed, copyStatus, copySecretContent };
}

// src/shared/composables/useGeneratedPassword.ts

import { loggingService } from '@/services/logging.service';
import { useUnrecoverableContent } from '@/shared/composables/useUnrecoverableContent';
import { useSecretStore } from '@/shared/stores/secretStore';
import { isAxiosError } from 'axios';
import { computed, readonly, ref, shallowRef } from 'vue';

/** A generated password on screen, with the link that was made for it. */
export interface GeneratedPassword {
  value: string;
  /** Null when the link is not the creator's to share: it was emailed, or withheld. */
  shareUrl: string | null;
}

/**
 * Shows the creator a password they just generated, on a page other than its
 * receipt page. The creation forms use it while the receipt page is turned
 * off (ui.capabilities.receipt).
 *
 * The create response does not carry the password. The server gives it out in
 * the first read of the receipt and in no later one, so the rules for that
 * one display are the server's here as well: the time limit
 * (site.secret_options.generated_value_display_ttl), the passphrase, and
 * impersonation. Do not call load() while the receipt page is on: it would
 * use up the display that page needs.
 *
 * The password stays in this composable's state. It is not written to a
 * store, to browser storage or to a log.
 */
export function useGeneratedPassword() {
  const secretStore = useSecretStore();
  const password = shallowRef<GeneratedPassword | null>(null);
  const isReading = ref(false);

  // From the request going out until the password leaves the screen, an
  // automatic page reload must stand down: this is the only display.
  useUnrecoverableContent(() => isReading.value || password.value !== null);

  /**
   * Reads the password of a new receipt and shows it. It replaces the one on
   * screen, also when there is nothing to show: an older password must not
   * stand beside the newer link.
   *
   * @returns false when the read failed, so the creator can be told. True
   *   when the server answered, with the password or without it. A guest whose
   *   receipt requests are turned off (403) counts as an answer.
   */
  async function load(receiptIdentifier: string): Promise<boolean> {
    isReading.value = true;
    try {
      const { record, details } = await secretStore.fetchReceipt(receiptIdentifier);
      // The same condition as on the receipt page.
      const value = details?.show_secret ? details.secret_value : null;
      const shareUrl = details?.show_recipients ? null : (record.share_url ?? null);
      password.value = value ? { value, shareUrl } : null;
      return true;
    } catch (error) {
      password.value = null;
      if (isAxiosError(error) && error.response?.status === 403) return true;

      const reason = error instanceof Error ? error.message : String(error);
      loggingService.warn('[useGeneratedPassword] Generated password not read', { reason });
      return false;
    } finally {
      isReading.value = false;
    }
  }

  /** Takes the password off the screen. It cannot be shown again. */
  function dismiss() {
    password.value = null;
  }

  return {
    password: computed(() => password.value),
    isReading: readonly(isReading),
    load,
    dismiss,
  };
}

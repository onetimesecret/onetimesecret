// src/shared/composables/useGeneratedPassword.ts

import { loggingService } from '@/services/logging.service';
import { useUnrecoverableContent } from '@/shared/composables/useUnrecoverableContent';
import { useSecretStore } from '@/shared/stores/secretStore';
import { isAxiosError } from 'axios';
import { computed, onScopeDispose, ref, shallowRef } from 'vue';

/**
 * Longest the form waits for the password. It stays disabled that long, and
 * the create request before this one was answered, so a longer wait would
 * rarely help.
 */
export const PASSWORD_READ_TIMEOUT_MS = 10_000;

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
  let onPage = true;
  onScopeDispose(() => {
    onPage = false;
  });

  // From the request going out until the password leaves the screen, an
  // automatic page reload must stand down: this is the only display.
  useUnrecoverableContent(() => isReading.value || password.value !== null);

  /**
   * Reads the password of a new receipt and shows it. The one on screen goes
   * away first, also when there is nothing to replace it: an older password
   * must not stand beside the newer link.
   *
   * @returns false when there is a password that the creator does not get to
   *   see, so they can be told: the read failed or took too long, or they left
   *   the page during the read and the one display is used up. True when it is shown, and when
   *   the server does not give it out. A guest whose receipt requests are
   *   turned off (403) is in the second group.
   */
  async function load(receiptIdentifier: string): Promise<boolean> {
    isReading.value = true;
    password.value = null;
    try {
      const { record, details } = await secretStore.fetchReceipt(receiptIdentifier, {
        timeout: PASSWORD_READ_TIMEOUT_MS,
      });
      // The same condition as on the receipt page.
      const value = details?.show_secret ? details.secret_value : null;
      const shareUrl = details?.show_recipients ? null : (record.share_url ?? null);
      if (!value) return true;
      if (!onPage) return false;
      password.value = { value, shareUrl };
      return true;
    } catch (error) {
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
    load,
    dismiss,
  };
}

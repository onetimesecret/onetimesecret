// src/shared/utils/receiptPage.ts

import { useBootstrapStore } from '@/shared/stores/bootstrapStore';

/**
 * Whether the receipt page can be opened (ui.capabilities.receipt). An unset
 * flag counts as enabled, matching the config default of true. While it is
 * off, the receipt and burn routes redirect to Not Found, so the creation
 * forms keep the creator on the page, beside the list that has the link.
 */
export function receiptPageEnabled(): boolean {
  return useBootstrapStore().uiCapabilities?.receipt !== false;
}

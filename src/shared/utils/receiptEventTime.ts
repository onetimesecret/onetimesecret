// src/shared/utils/receiptEventTime.ts

import type { ReceiptList } from '@/schemas/shapes/v3/receipt';

/** Match the outcome shown on the dashboard and the full receipts list. */
export function receiptEventTime(receipt: ReceiptList): Date | undefined {
  let time: Date | null | undefined;
  if (receipt.is_burned) {
    time = receipt.burned;
  } else if (receipt.is_revealed) {
    time = receipt.revealed;
  } else if (receipt.is_expired && receipt.secret_ttl > 0 && receipt.created instanceof Date) {
    // Receipt#secret_expiration adds the original lifetime to whole epoch seconds.
    const created = Math.floor(receipt.created.getTime() / 1000);
    time = new Date((created + receipt.secret_ttl) * 1000);
  }

  return time instanceof Date && Number.isFinite(time.getTime()) ? time : undefined;
}

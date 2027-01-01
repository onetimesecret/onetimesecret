// src/schemas/api/v2/requests/update-receipt.ts
//
// Request schema for V2::Logic::Secrets::UpdateReceipt
// PATCH /receipt/:identifier
//
// Identifier is in the path.

import { z } from 'zod';

export const updateReceiptRequestSchema = z.object({
  memo: z.string().optional(),
  /** When supplied, update only if the saved memo still matches. */
  expected_memo: z.string().optional(),
});

export type UpdateReceiptRequest = z.infer<typeof updateReceiptRequestSchema>;

// src/schemas/api/v3/responses/receipts.ts
//
// V3 API response schemas for receipt endpoints.
// Wraps shapes from shapes/v3/ in API envelopes.

import {
  burnOutcomeResponseSchema,
  createApiListResponseSchema,
  createApiResponseSchema,
} from '@/schemas/api/base';
import {
  receiptDetailsSchema,
  receiptListDetailsSchema,
  receiptListSchema,
  receiptSchema,
} from '@/schemas/shapes/v3/receipt';
import { z } from 'zod';
import { receiptSafeDumpRecordSchema } from './producer-records';

// ─────────────────────────────────────────────────────────────────────────────
// Envelope-wrapped response schemas
// ─────────────────────────────────────────────────────────────────────────────

export const receiptResponseSchema = createApiResponseSchema(receiptSchema, receiptDetailsSchema);

/** PATCH emits only safe_dump, without GET's computed links or expiration. */
export const updateReceiptResponseSchema = z.strictObject({
  record: receiptSafeDumpRecordSchema,
});
export const receiptListResponseSchema = createApiListResponseSchema(
  receiptListSchema,
  receiptListDetailsSchema
);

/**
 * POST burn answers with the receipt, or with the outcome only: `success`
 * and `details`, and no `record`. A guest gets the outcome only while the
 * guest receipt route is off.
 *
 * The two answers have `success`. A burn that burned nothing can answer 200
 * with the receipt, and `success` is the one value that tells it from a burn
 * that destroyed the secret.
 */
export const burnSecretResponseSchema = z.union([
  receiptResponseSchema.extend({ success: z.boolean() }),
  burnOutcomeResponseSchema,
]);

// ─────────────────────────────────────────────────────────────────────────────
// Type exports
// ─────────────────────────────────────────────────────────────────────────────

export type ReceiptResponse = z.infer<typeof receiptResponseSchema>;
export type UpdateReceiptResponse = z.infer<typeof updateReceiptResponseSchema>;
export type ReceiptListResponse = z.infer<typeof receiptListResponseSchema>;
export type BurnSecretResponse = z.infer<typeof burnSecretResponseSchema>;

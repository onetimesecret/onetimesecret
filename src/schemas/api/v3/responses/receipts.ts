// src/schemas/api/v3/responses/receipts.ts
//
// V3 API response schemas for receipt endpoints.
// Wraps shapes from shapes/v3/ in API envelopes.

import { createApiListResponseSchema, createApiResponseSchema } from '@/schemas/api/base';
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
 * The answer to a burn with no receipt: `success` and `details`, and no
 * `record`. A guest gets it while the guest receipt route is off, where the
 * receipt record is not available to a guest. The three values that a
 * receipt decides in the receipt answer are false here.
 */
export const burnOutcomeResponseSchema = z.strictObject({
  success: z.boolean(),
  details: z.strictObject({
    type: z.literal('record'),
    title: z.string(),
    display_lines: z.number(),
    display_feedback: z.boolean(),
    no_cache: z.boolean(),
    view_count: z.number(),
    has_passphrase: z.boolean(),
    can_decrypt: z.boolean(),
    show_secret: z.boolean(),
    show_secret_link: z.boolean(),
    show_receipt_link: z.boolean(),
    show_receipt: z.literal(false),
    show_recipients: z.literal(false),
    is_orphaned: z.literal(false),
  }),
});

/** POST burn answers with the receipt, or with the outcome only. */
export const burnSecretResponseSchema = z.union([
  receiptResponseSchema,
  burnOutcomeResponseSchema,
]);

// ─────────────────────────────────────────────────────────────────────────────
// Type exports
// ─────────────────────────────────────────────────────────────────────────────

export type ReceiptResponse = z.infer<typeof receiptResponseSchema>;
export type UpdateReceiptResponse = z.infer<typeof updateReceiptResponseSchema>;
export type ReceiptListResponse = z.infer<typeof receiptListResponseSchema>;
export type BurnOutcomeResponse = z.infer<typeof burnOutcomeResponseSchema>;
export type BurnSecretResponse = z.infer<typeof burnSecretResponseSchema>;

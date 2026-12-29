// src/schemas/api/v2/responses/receipts.ts
//
// Response schemas for receipt endpoints.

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
} from '@/schemas/shapes/v2/receipt';
import { z } from 'zod';

export const receiptResponseSchema = createApiResponseSchema(receiptSchema, receiptDetailsSchema);
export const receiptListResponseSchema = createApiListResponseSchema(
  receiptListSchema,
  receiptListDetailsSchema
);

/**
 * POST burn answers with the receipt, or with the outcome only: `success`
 * and `details`, and no `record`. A guest gets the outcome only while the
 * guest receipt route is off.
 */
export const burnSecretResponseSchema = z.union([
  receiptResponseSchema,
  burnOutcomeResponseSchema,
]);

export type ReceiptResponse = z.infer<typeof receiptResponseSchema>;
export type ReceiptListResponse = z.infer<typeof receiptListResponseSchema>;
export type BurnSecretResponse = z.infer<typeof burnSecretResponseSchema>;

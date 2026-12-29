// src/schemas/api/v2/responses/receipts.ts
//
// Response schemas for receipt endpoints.

import {
  burnOutcomeResponseSchema,
  createApiListResponseSchema,
  createApiResponseSchema,
} from '@/schemas/api/base';
import { receiptCanonical, receiptDetailsCanonical } from '@/schemas/contracts/receipt';
import {
  receiptDetailsSchema,
  receiptListDetailsSchema,
  receiptListSchema,
  receiptSchema,
  receiptStateSchema,
} from '@/schemas/shapes/v2/receipt';
import { transforms } from '@/schemas/transforms';
import { z } from 'zod';

export const receiptResponseSchema = createApiResponseSchema(receiptSchema, receiptDetailsSchema);
export const receiptListResponseSchema = createApiListResponseSchema(
  receiptListSchema,
  receiptListDetailsSchema
);

// BurnSecret returns Receipt#safe_dump with JSON numbers and booleans.
// Only the legacy timestamp aliases can still contain stored strings.
const { toDate, toDateNullable } = transforms.fromNumber;
const aliasTimestamp = toDateNullable.or(transforms.fromString.dateNullable);
const burnReceiptSchema = receiptCanonical.extend({
  state: receiptStateSchema,
  created: toDate,
  updated: toDate,
  shared: toDateNullable,
  previewed: toDateNullable,
  revealed: toDateNullable,
  burned: toDateNullable,
  expiration: toDateNullable,
  viewed: aliasTimestamp,
  received: aliasTimestamp,
  is_viewed: z.boolean(),
  is_received: z.boolean(),
});

// Keep accepting the string-encoded V2 form without changing other operations.
const burnWithReceipt = createApiResponseSchema(
  burnReceiptSchema.or(receiptSchema),
  receiptDetailsCanonical.or(receiptDetailsSchema)
).extend({ success: z.boolean() });

/**
 * POST burn answers with the receipt, or with the outcome only: `success`
 * and `details`, and no `record`. A guest gets the outcome only while the
 * guest receipt route is off.
 *
 * The two answers have `success`. A burn that burned nothing can answer 200
 * with the receipt, and `success` is the one value that tells it from a burn
 * that destroyed the secret.
 */
export const burnSecretResponseSchema = z.union([burnWithReceipt, burnOutcomeResponseSchema]);

export type ReceiptResponse = z.infer<typeof receiptResponseSchema>;
export type ReceiptListResponse = z.infer<typeof receiptListResponseSchema>;
export type BurnSecretResponse = z.infer<typeof burnSecretResponseSchema>;

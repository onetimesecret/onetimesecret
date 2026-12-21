// src/schemas/api/incoming/responses/config.ts

import { z } from 'zod';

/**
 * Schema for incoming recipient configuration
 * Note: Uses digest instead of email to prevent exposing recipient addresses
 */
export const incomingRecipientSchema = z.object({
  digest: z.string().min(1),
  display_name: z.string(),
});

export type IncomingRecipient = z.infer<typeof incomingRecipientSchema>;

/**
 * Schema for incoming secrets configuration response from API
 */
export const incomingConfigSchema = z.object({
  enabled: z.boolean(),
  memo_max_length: z.number().int().positive().default(50),
  // Only custom domains publish these. Null copy uses the sender's locale.
  memo_label: z.string().nullish(),
  memo_prompt: z.string().nullish(),
  memo_required: z.boolean().optional(),
  secret_max_length: z.number().int().positive().default(10000),
  recipients: z.array(incomingRecipientSchema).default([]),
  default_ttl: z.number().int().positive().optional(),
  passphrase_input_required: z.boolean().optional(),
});

export type IncomingConfig = z.infer<typeof incomingConfigSchema>;

/**
 * Schema for API response wrapper for config
 */
export const incomingConfigResponseSchema = z.object({
  config: incomingConfigSchema,
});

export type IncomingConfigResponse = z.infer<typeof incomingConfigResponseSchema>;

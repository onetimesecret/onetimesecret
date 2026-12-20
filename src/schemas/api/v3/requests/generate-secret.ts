// src/schemas/api/v3/requests/generate-secret.ts
//
// Request schema for V3::Logic::Secrets::GenerateSecret
// POST /secret/generate
//
// V3 inherits V2's nesting. Omitting "secret" selects the server defaults.
// See: apps/api/v2/logic/secrets/base_secret_action.rb#process_params
// V3::Logic::Secrets::GenerateSecret < V2::Logic::Secrets::GenerateSecret

import { z } from 'zod';

import { generatePayloadSchema } from './content/generate';

export const generateSecretRequestSchema = z.union([
  z.object({ secret: generatePayloadSchema }),
  // Keep the field optional in generated types. A bare empty object can
  // become Record<string, never> and hide an absent secret from readers.
  // Strict parsing rejects misplaced top-level options like { length: 24 }.
  z.strictObject({ secret: generatePayloadSchema.optional() }),
]);

export type GenerateSecretRequest = z.infer<typeof generateSecretRequestSchema>;

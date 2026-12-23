// src/schemas/api/v3/requests/generate-secret.ts
//
// Request schema for V3::Logic::Secrets::GenerateSecret
// POST /secret/generate
//
// V3 inherits V2's nesting. Omitting "secret", or sending null for it,
// selects the server defaults.
// See: apps/api/v2/logic/secrets/base_secret_action.rb#process_params
// V3::Logic::Secrets::GenerateSecret < V2::Logic::Secrets::GenerateSecret
//
// This schema is the published request contract (the OpenAPI document is
// generated from it). The server does not validate requests against it, and
// the contract is narrower than the server in one place: unknown top-level
// keys. With a "secret" object they are dropped. Without one they are
// rejected, so a misplaced option such as {"length": 24} is not read as a
// request for the defaults. The server may still accept such a request.

import { z } from 'zod';

import { generatePayloadSchema } from './content/generate';

export const generateSecretRequestSchema = z.union([
  z.object({ secret: generatePayloadSchema }),
  // Keep the field optional in generated types. A bare empty object can
  // become Record<string, never> and hide an absent secret from readers.
  // Strict parsing rejects misplaced top-level options like { length: 24 }.
  z.strictObject({ secret: generatePayloadSchema.nullish() }),
]);

export type GenerateSecretRequest = z.infer<typeof generateSecretRequestSchema>;

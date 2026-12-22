// src/schemas/api/v3/requests/generate-secret.ts
//
// Request schema for V3::Logic::Secrets::GenerateSecret
// POST /secret/generate
//
// V3 inherits V2's nesting. Omitting "secret" selects the server defaults.
// See: apps/api/v2/logic/secrets/base_secret_action.rb#process_params
// V3::Logic::Secrets::GenerateSecret < V2::Logic::Secrets::GenerateSecret
//
// This schema is the published request contract (the OpenAPI document is
// generated from it). The server does not validate requests against it, and
// the contract is narrower than the server in two places:
//
// - {"secret": null}. process_params treats JSON null like an absent
//   "secret" and uses the defaults (`@payload = {} if @payload.nil?`). The
//   schema rejects null: omit the field to ask for the defaults.
// - Unknown top-level keys. With "secret" present they are dropped. Without
//   it they are rejected, so a misplaced option such as {"length": 24} is not
//   read as a request for the defaults.
//
// So a request the schema rejects for one of these two reasons may still be
// accepted by the server.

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

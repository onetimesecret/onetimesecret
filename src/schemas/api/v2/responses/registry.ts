// src/schemas/api/v2/responses/registry.ts
//
// Assembles individual response schemas into the responseSchemas lookup
// object. Consumers use this as a typed registry for Zod parsing.

import { z } from 'zod';
import { apiTokenResponseSchema } from './account';
import {
  createAccountResponseSchema,
  loginResponseSchema,
  logoutResponseSchema,
  resetPasswordRequestResponseSchema,
  resetPasswordResponseSchema,
} from './auth';
// Colonel schemas moved to internal registry (see @/schemas/api/internal/responses)
// CSRF handled via dedicated endpoint, not in response registry
import {
  brandSettingsResponseSchema,
  customDomainListResponseSchema,
  customDomainResponseSchema,
  imagePropsResponseSchema,
  jurisdictionResponseSchema,
} from './domains';
import {
  incomingConfigResponseSchema,
  incomingSecretResponseSchema,
  validateRecipientEnvelopeSchema,
} from './incoming';
import {
  supportedLocalesResponseSchema,
  systemStatusResponseSchema,
  systemVersionResponseSchema,
} from './meta';
// Organization schemas moved to internal registry (see @/schemas/api/internal/responses)
import {
  burnSecretResponseSchema,
  receiptListResponseSchema,
  receiptResponseSchema,
} from './receipts';
import {
  concealDataResponseSchema,
  secretListResponseSchema,
  secretResponseSchema,
  secretStatusResponseSchema,
} from './secrets';

// Single source of truth for response schemas
export const responseSchemas = {
  // Account
  apiToken: apiTokenResponseSchema,

  // Secrets
  concealData: concealDataResponseSchema,
  secret: secretResponseSchema,
  secretStatus: secretStatusResponseSchema,
  secretList: secretListResponseSchema,

  // Domains / brand
  brandSettings: brandSettingsResponseSchema,
  customDomain: customDomainResponseSchema,
  customDomainList: customDomainListResponseSchema,
  imageProps: imagePropsResponseSchema,
  jurisdiction: jurisdictionResponseSchema,

  // Receipts
  receipt: receiptResponseSchema,
  receiptList: receiptListResponseSchema,
  burnSecret: burnSecretResponseSchema,

  // Incoming
  incomingConfig: incomingConfigResponseSchema,
  incomingSecret: incomingSecretResponseSchema,
  validateRecipient: validateRecipientEnvelopeSchema,

  // Meta
  systemStatus: systemStatusResponseSchema,
  systemVersion: systemVersionResponseSchema,
  supportedLocales: supportedLocalesResponseSchema,

  // Authentication (Rodauth-compatible)
  // NOTE: These auth schemas are not referenced by any API routes (auth routes
  // live in apps/web/core/routes.txt). They are included here because the Vue
  // frontend (useAuth.ts) imports them for runtime Zod parsing of auth responses.
  login: loginResponseSchema,
  createAccount: createAccountResponseSchema,
  logout: logoutResponseSchema,
  resetPasswordRequest: resetPasswordRequestResponseSchema,
  resetPassword: resetPasswordResponseSchema,
} as const;

// Mapped type for all response shapes
export type ResponseTypes = {
  [K in keyof typeof responseSchemas]: z.infer<(typeof responseSchemas)[K]>;
};

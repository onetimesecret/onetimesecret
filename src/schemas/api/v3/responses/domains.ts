// src/schemas/api/v3/responses/domains.ts
//
// V3 API response schemas for custom domain, jurisdiction, brand,
// and image endpoints.
// Wraps shapes from shapes/v3/ in API envelopes.

import { createApiResponseSchema, createApiListResponseSchema } from '@/schemas/api/base';
import {
  brandSettingsSchema,
  customDomainSchema,
  imagePropsSchema,
} from '@/schemas/shapes/v3/custom-domain';
import { z } from 'zod';

// ─────────────────────────────────────────────────────────────────────────────
// Response-specific details schemas (not standalone entities)
// ─────────────────────────────────────────────────────────────────────────────

/** Custom domain details (proxy/cluster info). */
export const customDomainDetailsSchema = z.object({
  cluster: z
    .object({
      type: z.string().nullable().optional(),
      proxy_ip: z.string().nullable().optional(),
      proxy_name: z.string().nullable().optional(),
      proxy_host: z.string().nullable().optional(),
      vhost_target: z.string().nullable().optional(),
      dns_target_host: z.string().nullable().optional(),
      dns_target_ip: z.string().nullable().optional(),
      validation_strategy: z.string().nullable().optional(),
    })
    .optional()
    .nullable(),
  domain_context: z.string().optional().nullable(),
  certificate_obtained_since_probe: z.boolean().optional(),
  txt_ownership_confirmed_at: z.number().int().positive().nullable().optional(),
  // Verify responses only (POST /api/domains/:extid/verify): what the TXT
  // check learned. `indeterminate` and `confirmation_expired` mean the check
  // could not be completed, which is not the same as `failed` (record missing
  // or wrong). A string rather than an enum so an outcome added server-side
  // does not fail the whole parse; see domainVerifyNotice for the mapping.
  dns_outcome: z.string().optional(),
  dns_indeterminate: z.boolean().optional(),
  // Whether the check's result was saved. When false, dns_outcome is
  // `indeterminate` and the record is the domain as stored. Absent on servers
  // that do not report it.
  persisted: z.boolean().optional(),
  // The check made no TLS handshake, after a recent failed certificate
  // issuance, and a check from tls_probe_retry_at (epoch seconds) on makes it.
  tls_probe_skipped: z.boolean().optional(),
  tls_probe_retry_at: z.number().int().nullable().optional(),
});

/** Jurisdiction record (config-derived). */
const jurisdictionRecord = z.object({
  identifier: z.string(),
  display_name: z.string(),
  domain: z.string(),
  icon: z.object({
    collection: z.string(),
    name: z.string(),
  }),
  enabled: z.boolean().default(true),
});

/** Jurisdiction detail flags. */
const jurisdictionDetails = z.object({
  is_default: z.boolean(),
  is_current: z.boolean(),
});

// ─────────────────────────────────────────────────────────────────────────────
// Envelope-wrapped response schemas
// ─────────────────────────────────────────────────────────────────────────────

export const brandSettingsResponseSchema = createApiResponseSchema(brandSettingsSchema);
export const customDomainResponseSchema = createApiResponseSchema(
  customDomainSchema,
  customDomainDetailsSchema
);
export const customDomainListResponseSchema = createApiListResponseSchema(
  customDomainSchema,
  customDomainDetailsSchema
);
export const imagePropsResponseSchema = createApiResponseSchema(imagePropsSchema);
export const jurisdictionResponseSchema = createApiResponseSchema(
  jurisdictionRecord,
  jurisdictionDetails
);

// ─────────────────────────────────────────────────────────────────────────────
// Type exports
// ─────────────────────────────────────────────────────────────────────────────

export type BrandSettingsResponse = z.infer<typeof brandSettingsResponseSchema>;
export type CustomDomainDetails = z.infer<typeof customDomainDetailsSchema>;
export type CustomDomainProxy = CustomDomainDetails['cluster'];
export type CustomDomainResponse = z.infer<typeof customDomainResponseSchema>;
export type CustomDomainListResponse = z.infer<typeof customDomainListResponseSchema>;
export type ImagePropsResponse = z.infer<typeof imagePropsResponseSchema>;
export type JurisdictionResponse = z.infer<typeof jurisdictionResponseSchema>;

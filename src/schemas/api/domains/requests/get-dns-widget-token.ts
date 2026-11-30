// src/schemas/api/domains/requests/get-dns-widget-token.ts
//
// Request schema for DomainsAPI::Logic::Domains::GetDnsWidgetToken
// GET /dns-widget/token
//
//
// GET — no body. Returns DNS widget auth token.

import { z } from 'zod';

// Optional query parameter: the display name of the domain the widget is for.
// With it the server answers for the strategy in effect for that domain.
export const getDnsWidgetTokenRequestSchema = z.object({
  domain: z.string().optional(),
});

export type GetDnsWidgetTokenRequest = z.infer<typeof getDnsWidgetTokenRequestSchema>;

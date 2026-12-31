// src/schemas/api/internal/responses/colonel-sessions.ts
//
// Per-resource colonel/admin schemas for the Sessions console (ticket #40).
//
// NEW schemas only — the frozen colonel contracts in ./colonel.ts are untouched
// (the Zod tripwire, epic non-goal). These three shapes are for the net-new
// session endpoints (there was no old colonel session screen — CLI-only until
// now):
//
//   - ListSessions     → GET    /api/colonel/sessions                 (list + search)
//   - GetSessionDetail → GET    /api/colonel/sessions/:session_handle (detail drawer)
//   - DeleteSession    → DELETE /api/colonel/sessions/:session_handle (guarded revoke)
//
// Sessions are identified by session_handle, a non-reversible digest of the raw
// session id (#4330 / finding F-01) — the same identifier the per-customer panel
// already used. The raw sid IS the `onetime.session` cookie and the Redis blob
// key name, so neither it nor `key` may appear on the wire; both were removed
// from these shapes, which makes any backend regression that re-adds one a
// parse failure here rather than a credential rendered in the console.
//
// Shapes verified against the live logic classes
// (apps/api/colonel/logic/colonel/{list_sessions,get_session_detail,delete_session}.rb),
// which are thin adapters over Onetime::Operations::Sessions::{List,Inspect,Delete}.
// Epoch fields (created_at / authenticated_at / ttl) arrive as bare Unix-second
// numbers and are kept numeric.

import { createApiResponseSchema } from '@/schemas/api/base';
import { paginationSchema } from './colonel';
import { sessionHandleSchema } from './session-handle';
import { z } from 'zod';

// ============================================================================
// ListSessions — list row + details
// ============================================================================

/**
 * A single session summary row (ListSessions `details.sessions[]`).
 * `session_handle` is the non-reversible identifier used for routing, inspect
 * and revoke (#4330); the raw session id and its Redis key never cross the API.
 * Identity fields are nullable (anonymous / pre-auth sessions carry no email or
 * external id). `created_at` is `authenticated_at` as a Unix-second number.
 *
 * `geo_country` is an ISO-3166-1 alpha-2 code joined from the session metadata
 * sidecar, or null when no country is known (Otto's `'**'` unknown sentinel is
 * normalized to null server-side and never crosses the API) — render null as
 * "Unknown". It is `.optional()` as well as nullable so that mid-deploy, a
 * response from a backend that predates the join still parses instead of
 * dropping the whole session list.
 */
export const colonelSessionSchema = z.object({
  session_handle: sessionHandleSchema,
  authenticated: z.boolean(),
  email: z.string().nullable(),
  external_id: z.string().nullable(),
  role: z.string().nullable(),
  ip_address: z.string().nullable(),
  user_agent: z.string().nullable(),
  created_at: z.number().nullable(),
  geo_country: z.string().nullable().optional(),
  /** Outbound Rodauth Admin link for the row's owner (null unless full mode + URL set). */
  rodauth_admin_account_url: z.string().nullable().optional(),
});

/**
 * Keyspace shape for the listing. The list shows only identity sessions
 * (`pagination.total_count`); `scanned` is how many session keys were examined,
 * `anonymous_count` how many CSRF-only sessions were hidden, and `scan_capped`
 * whether the bounded scan hit its cap (identity sessions beyond the window are
 * not listed — the by-id inspect path is unaffected).
 */
export const colonelSessionScanSchema = z.object({
  scanned: z.number(),
  anonymous_count: z.number(),
  scan_capped: z.boolean(),
});

/**
 * Whether the store a session view reads is the session AUTHORITY for the
 * running auth mode (server-side `SessionAuthority`). Both colonel session
 * views read the Redis session store — authoritative in simple mode only. In
 * full mode the Rodauth accounts database is the authority and this console
 * does not read it (rodauth-admin CHARTER §4, seam 2): the view says so and
 * links out. `rodauth_admin_url` is the outbound link, null unless full mode
 * AND RODAUTH_ADMIN_URL is configured — nothing is ever requested from it.
 */
export const sessionAuthoritySchema = z.object({
  mode: z.enum(['simple', 'full']),
  authoritative: z.boolean(),
  rodauth_admin_url: z.string().nullable(),
});

/**
 * Sessions list response details: rows + pagination + keyspace scan meta, plus
 * the acting colonel's OWN session handle.
 *
 * `current_session_handle` (#4328) lets the console badge and disable the
 * operator's own row: revoking it would sign them out mid-incident, and the
 * server refuses it with a 422 regardless — this only spares them the round
 * trip. It is a HANDLE, never the sid, so the response still carries nothing
 * replayable. Null when the request session cannot be identified, and
 * `.optional()` so a response from a backend predating #4328 still parses
 * instead of dropping the whole session list mid-deploy.
 */
export const colonelSessionsDetailsSchema = z.object({
  sessions: z.array(colonelSessionSchema),
  pagination: paginationSchema,
  scan: colonelSessionScanSchema,
  current_session_handle: sessionHandleSchema.nullable().optional(),
  // `.optional()` for the same deploy-skew reason as current_session_handle: a
  // backend predating the signal must not drop the whole list.
  session_authority: sessionAuthoritySchema.optional(),
});

// ============================================================================
// GetSessionDetail — detail drawer
// ============================================================================

/**
 * The typed field read-out for one session (GetSessionDetail `record`). `ttl` is
 * the Redis TTL in seconds (-1 no expiry, -2 gone). The remaining fields are
 * best-effort projections of the session payload and are all nullable because a
 * session may be anonymous / partially populated. `account_id` may arrive as a
 * string or number depending on the auth backend.
 */
export const colonelSessionDetailRecordSchema = z.object({
  session_handle: sessionHandleSchema,
  ttl: z.number().nullable(),
  authenticated: z.boolean(),
  email: z.string().nullable(),
  external_id: z.string().nullable(),
  /** Outbound Rodauth Admin link for the session's owner (null unless full mode + URL set). */
  rodauth_admin_account_url: z.string().nullable().optional(),
  account_id: z.union([z.string(), z.number()]).nullable(),
  role: z.string().nullable(),
  locale: z.string().nullable(),
  ip_address: z.string().nullable(),
  user_agent: z.string().nullable(),
  org_context: z.string().nullable(),
  authenticated_at: z.number().nullable(),
  // Rodauth records the auth methods as a LIST (e.g. ["password", "totp"]); a
  // string form is accepted for legacy/plaintext sessions. (This was declared
  // `z.string()` while the console never decrypted — the field was always null
  // via the `_raw` fallback, so the array shape only surfaced once decode landed.)
  authenticated_by: z.union([z.string(), z.array(z.string())]).nullable(),
  active_session_id: z.string().nullable(),
});

/**
 * GetSessionDetail `details`: the parsed session payload for the raw inspector.
 * Every key of the session is there; the server replaces a value that is not
 * listed as safe to show with `[redacted]`. Keys are arbitrary, so this is an
 * open record.
 */
export const colonelSessionDetailDetailsSchema = z.object({
  data: z.record(z.string(), z.unknown()),
  // True when the bounded keyspace scan that resolved the handle hit its cap:
  // a 404 then means "not among the keys sampled", not "does not exist".
  // Optional so a response from a backend predating #4330's two-stage
  // resolution still parses.
  scan_capped: z.boolean().optional(),
});

// ============================================================================
// DeleteSession — guarded revoke ack
// ============================================================================

/** DeleteSession `record`: the revoked session's handle + a deleted flag. */
export const colonelSessionDeleteRecordSchema = z.object({
  session_handle: sessionHandleSchema,
  deleted: z.boolean(),
});

/** DeleteSession `details`: a human-readable ack message. */
export const colonelSessionDeleteDetailsSchema = z.object({
  message: z.string(),
});

// ============================================================================
// Type Exports
// ============================================================================

export type ColonelSession = z.infer<typeof colonelSessionSchema>;
export type ColonelSessionScan = z.infer<typeof colonelSessionScanSchema>;
export type SessionAuthority = z.infer<typeof sessionAuthoritySchema>;
export type ColonelSessionDetailRecord = z.infer<typeof colonelSessionDetailRecordSchema>;
export type ColonelSessionDetailDetails = z.infer<typeof colonelSessionDetailDetailsSchema>;
export type ColonelSessionDeleteRecord = z.infer<typeof colonelSessionDeleteRecordSchema>;

// Wrapped response schemas for the colonel Sessions console (ticket #40).
// Internal-only; consumed by the Vue admin console, never exposed publicly.
//
// The view + store import these DIRECTLY (CONTRACT 3) so they typecheck
// independently of the registry; the Integrate step adds the registry keys from
// wiringInstructions.

// GET /api/colonel/sessions → ListSessions
export const colonelSessionsResponseSchema = createApiResponseSchema(
  z.object({}),
  colonelSessionsDetailsSchema
);

// GET /api/colonel/sessions/:session_handle → GetSessionDetail
export const colonelSessionDetailResponseSchema = createApiResponseSchema(
  colonelSessionDetailRecordSchema,
  colonelSessionDetailDetailsSchema
);

// DELETE /api/colonel/sessions/:session_handle → DeleteSession
export const colonelSessionDeleteResponseSchema = createApiResponseSchema(
  colonelSessionDeleteRecordSchema,
  colonelSessionDeleteDetailsSchema
);

export type ColonelSessionsResponse = z.infer<typeof colonelSessionsResponseSchema>;
export type ColonelSessionDetailResponse = z.infer<typeof colonelSessionDetailResponseSchema>;
export type ColonelSessionDeleteResponse = z.infer<typeof colonelSessionDeleteResponseSchema>;

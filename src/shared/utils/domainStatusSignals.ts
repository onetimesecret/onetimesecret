// src/shared/utils/domainStatusSignals.ts

import type { CustomDomain } from '@/schemas/shapes/v3';

/**
 * Status blob values (`vhost.status`) that mean the name resolves here and is
 * served. ACTIVE_SSL_PROXIED is a host fronted by another proxy (Cloudflare,
 * for example): it does not resolve to us directly, and that is normal.
 */
export const ACTIVE_BLOB_STATUSES: readonly string[] = [
  'ACTIVE',
  'ACTIVE_SSL',
  'ACTIVE_SSL_PROXIED',
];

// Treat the cache as stale when the most recent vhost fetch failed within
// this window. After it, the cached value is too old to trust either way and
// we fall back to the regular active/warning/error precedence (which itself
// was likely written before the failure window started). See issue #3080.
export const STALE_FRESHNESS_WINDOW_SECONDS = 6 * 60 * 60;

/** The most recent status fetch failed within the window: "could not tell". */
export function isStatusStale(
  domain: Pick<CustomDomain, 'vhost_fetch_failed_at'> | null | undefined,
  nowSeconds: number = Date.now() / 1000
): boolean {
  const failedAt = domain?.vhost_fetch_failed_at;
  if (failedAt == null) return false;
  const ageSeconds = nowSeconds - Number(failedAt);
  return ageSeconds >= 0 && ageSeconds < STALE_FRESHNESS_WINDOW_SECONDS;
}

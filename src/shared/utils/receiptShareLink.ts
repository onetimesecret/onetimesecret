// src/shared/utils/receiptShareLink.ts

import type { BootstrapPayload } from '@/schemas/contracts/bootstrap';

type LinkSite = Pick<BootstrapPayload, 'site_host' | 'site_ssl' | 'domains_enabled'>;

// An HTTP-only local install needs its configured port. Never inherit the
// browser's protocol or switch a separate share domain to HTTP.
const loopback = /^(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?$/i;

/** Match the receipt's domain choice. A short ID cannot replace a withheld identifier. */
export function shareLinkFor(
  record: { secretExtid?: string | null; shareDomain?: string | null },
  site: LinkSite
): string | null {
  if (!record.secretExtid) return null;
  const host = site.domains_enabled && record.shareDomain ? record.shareDomain : site.site_host;
  if (!host) return null;

  const localHttp = site.site_ssl === false && host === site.site_host && loopback.test(host);
  return `${localHttp ? 'http' : 'https'}://${host}/secret/${record.secretExtid}`;
}

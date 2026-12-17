// src/shared/utils/domainVerifyNotice.ts

import type { CustomDomainDetails } from '@/schemas/api/v3/responses/domains';
import type { CustomDomain } from '@/schemas/shapes/v3/custom-domain';

/**
 * The customer-facing message for a domain verify, chosen once here for the
 * toast (useDomainsManager) and the inline alert (VerifyDomainDetails).
 *
 * The refreshed record cannot tell these apart: a TXT check that produced no
 * answer leaves `verified` as it was, so the badge reads the same as it does
 * after a definitive "no". `details.dns_outcome` carries the difference:
 *
 *   - `validated`             the TXT record matches
 *   - `indeterminate`         the lookup produced no answer; nothing was learned
 *   - `confirmation_expired`  no answer for longer than the confirmation window
 *   - `failed`                the record is missing or has a different value
 *   - `override_held`         as `failed`, but an operator override keeps the
 *                             domain verified
 *
 * "Could not tell" asks the customer to try again, not to change DNS that may
 * be correct. A response without a recognised outcome can only confirm that
 * the check completed.
 *
 * A matching TXT record proves ownership only. Until the domain also points
 * at us and serves TLS, the page shows "DNS incorrect" or an inactive
 * certificate beside the notice, so the notice is `info`, not `success`:
 * green is kept for a domain that is live. When the domain does not point at
 * us yet, the notice says so and that the background monitor checks again.
 *
 * The Colonel counterpart is `@/apps/admin/utils/verifyOutcomeNotice`.
 */
export type DomainVerifyNoticeSeverity = 'success' | 'info' | 'warning';

export interface DomainVerifyNotice {
  messageKey: string;
  severity: DomainVerifyNoticeSeverity;
}

const COMPLETED: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.check_complete',
  severity: 'success',
};

// Ownership and routing confirmed; the certificate is not confirmed yet.
const OWNERSHIP_VERIFIED: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.ownership_verified',
  severity: 'info',
};

// Ownership confirmed; the domain does not point at us yet.
const ROUTING_PENDING: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.routing_pending',
  severity: 'info',
};

const ACTIVE: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.active',
  severity: 'success',
};

const INCOMPLETE: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.indeterminate',
  severity: 'warning',
};

const RECORD_NOT_FOUND: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.record_not_found',
  severity: 'info',
};

const OUTCOME_NOTICES: Record<string, DomainVerifyNotice> = {
  indeterminate: INCOMPLETE,
  confirmation_expired: INCOMPLETE,
  failed: RECORD_NOT_FOUND,
  override_held: RECORD_NOT_FOUND,
};

type VerifyDomainRecord = Pick<
  CustomDomain,
  'verified' | 'resolving' | 'vhost' | 'vhost_fetch_failed_at'
>;

// Both an inconclusive TLS probe and a failed status fetch can leave a
// previously confirmed certificate on the record.
function isActive(domain: VerifyDomainRecord | null | undefined) {
  const vhost = domain?.vhost;
  const sslConfirmed =
    vhost?.has_ssl === true &&
    vhost.ssl_inconclusive !== true &&
    domain?.vhost_fetch_failed_at == null;
  return domain?.verified === true && domain.resolving === true && sslConfirmed;
}

export function domainVerifyNotice(
  details: Pick<CustomDomainDetails, 'dns_outcome' | 'dns_indeterminate'> | null | undefined,
  domain?: VerifyDomainRecord | null
): DomainVerifyNotice {
  if (details?.dns_outcome === 'validated') {
    if (isActive(domain)) return ACTIVE;
    // Without a record there is nothing to say about routing.
    return domain && domain.resolving !== true ? ROUTING_PENDING : OWNERSHIP_VERIFIED;
  }

  const notice = OUTCOME_NOTICES[details?.dns_outcome ?? ''];
  if (notice) return notice;

  // An outcome this client does not know, flagged as "could not tell".
  return details?.dns_indeterminate === true ? INCOMPLETE : COMPLETED;
}

/**
 * Whether a newer read of the domain has moved past what a "verified, not
 * live yet" notice says. The background monitor keeps checking routing and
 * TLS after a manual check, so a notice that says the domain does not point
 * at us yet is out of date once it resolves, and "ownership verified" is out
 * of date once the domain is live. Other notices are not judged here.
 */
export function noticeOutdatedBy(
  notice: DomainVerifyNotice | null | undefined,
  domain: Pick<CustomDomain, 'verified' | 'resolving' | 'vhost'> | null | undefined
): boolean {
  if (!notice || !domain) return false;
  if (notice.messageKey === ROUTING_PENDING.messageKey) return domain.resolving === true;
  if (notice.messageKey === OWNERSHIP_VERIFIED.messageKey) return isActive(domain);
  return false;
}

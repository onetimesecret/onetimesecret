// src/shared/utils/domainVerifyNotice.ts

import type { CustomDomainDetails } from '@/schemas/api/v3/responses/domains';
import type { CustomDomain } from '@/schemas/shapes/v3/custom-domain';
import { ACTIVE_BLOB_STATUSES, isStatusStale } from '@/shared/utils/domainStatusSignals';
import { formatDisplayDateTime } from '@/utils/format';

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
 * `details.persisted: false` comes before all of them: the result was not
 * saved, so it does not say how the domain is stored, and the customer is
 * asked to run the check again.
 *
 * "Could not tell" asks the customer to try again, not to change DNS that may
 * be correct. A response without a recognised outcome can only confirm that
 * the check completed.
 *
 * A matching TXT record proves ownership only. What else the notice says comes
 * from the same signals as the status badge (useDomainStatus), so the two
 * never disagree: the status blob (`vhost.status`) for routing and the
 * certificate, and a recent failed status fetch for "could not tell". Green is
 * kept for a domain that is live; every step before that is `info`.
 *
 * The Colonel counterpart is `@/apps/admin/utils/verifyOutcomeNotice`.
 */
export type DomainVerifyNoticeSeverity = 'success' | 'info' | 'warning';

export interface DomainVerifyNotice {
  messageKey: string;
  severity: DomainVerifyNoticeSeverity;
  /** A shorter text for the toast, where the inline alert gives the details. */
  toastKey?: string;
  /** Values for the placeholders in the text. */
  params?: Record<string, string>;
}

/** The fields of the stored domain the notice reads. */
export type DomainVerifyState = Pick<
  CustomDomain,
  'verified' | 'vhost' | 'vhost_fetch_failed_at' | 'certificate_issuance_failure'
>;

const COMPLETED: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.check_complete',
  severity: 'success',
};

// Ownership confirmed; nothing current is known about routing or the
// certificate (no status yet, the last status fetch failed, or the probe could
// not confirm TLS).
const OWNERSHIP_VERIFIED: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.ownership_verified',
  severity: 'info',
};

// Ownership confirmed; the status probe saw that the domain does not point at
// us (the "DNS incorrect" badge).
const ROUTING_PENDING: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.routing_pending',
  toastKey: 'web.domains.verify_outcome.routing_pending_short',
  severity: 'info',
};

// Ownership confirmed and the domain points at us; the first certificate has
// not been issued yet (the "certificate pending" badge). Nothing to do.
const CERTIFICATE_PENDING: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.certificate_pending',
  toastKey: 'web.domains.verify_outcome.certificate_pending_short',
  severity: 'info',
};

// Ownership confirmed. The last certificate request failed a short time ago,
// so the check made no TLS handshake, which would have started another one.
const CERTIFICATE_CHECK_SKIPPED: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.certificate_check_skipped',
  toastKey: 'web.domains.verify_outcome.certificate_check_skipped_short',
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

const NOT_SAVED: DomainVerifyNotice = {
  messageKey: 'web.domains.verify_outcome.not_saved',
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

// The notices for "ownership verified, not live yet", and the live one they
// lead to. Each says where a verified domain stands, read from the badge's
// signals.
const PROGRESS_NOTICE_KEYS: ReadonlySet<string> = new Set([
  OWNERSHIP_VERIFIED.messageKey,
  ROUTING_PENDING.messageKey,
  CERTIFICATE_PENDING.messageKey,
  CERTIFICATE_CHECK_SKIPPED.messageKey,
]);

// Serving TLS per the current probe. has_ssl can be carried from an earlier
// probe while this one could not confirm TLS (ssl_inconclusive); that reads as
// ownership verified, not active.
function sslConfirmed(vhost: DomainVerifyState['vhost']): boolean {
  return vhost?.has_ssl === true && vhost.ssl_inconclusive !== true;
}

// Resolving, first certificate not issued yet. A failed issuance has its own
// badge and needs someone to act, so it does not get "nothing to do".
function awaitingCertificate(domain: DomainVerifyState): boolean {
  return domain.vhost?.status === 'PENDING_SSL' && !domain.certificate_issuance_failure;
}

function progressNotice(domain: DomainVerifyState | null | undefined): DomainVerifyNotice {
  // Without a record, or while the last status fetch failed, there is nothing
  // current to say about routing.
  if (!domain || isStatusStale(domain)) return OWNERSHIP_VERIFIED;

  const status = domain.vhost?.status ?? '';
  const verified = domain.verified === true;

  // Live per the badge (ACTIVE_SSL_PROXIED included: a host behind another
  // proxy does not resolve to us directly), and serving TLS.
  if (verified && ACTIVE_BLOB_STATUSES.includes(status)) {
    return sslConfirmed(domain.vhost) ? ACTIVE : OWNERSHIP_VERIFIED;
  }
  if (status === 'DNS_INCORRECT') return ROUTING_PENDING;
  if (verified && awaitingCertificate(domain)) return CERTIFICATE_PENDING;
  return OWNERSHIP_VERIFIED;
}

type VerifyDetails = Pick<
  CustomDomainDetails,
  'dns_outcome' | 'dns_indeterminate' | 'persisted' | 'tls_probe_skipped' | 'tls_probe_retry_at'
>;

// Only in place of the plain "ownership verified": a domain that does not
// point at us needs that fixed first.
function validatedNotice(
  details: VerifyDetails,
  domain: DomainVerifyState | null | undefined
): DomainVerifyNotice {
  const notice = progressNotice(domain);
  const retryAt = details.tls_probe_skipped ? details.tls_probe_retry_at : null;
  if (notice !== OWNERSHIP_VERIFIED || !retryAt) return notice;

  return {
    ...CERTIFICATE_CHECK_SKIPPED,
    params: { time: formatDisplayDateTime(new Date(retryAt * 1000)) },
  };
}

export function domainVerifyNotice(
  details: VerifyDetails | null | undefined,
  domain?: DomainVerifyState | null
): DomainVerifyNotice {
  if (details?.persisted === false) return NOT_SAVED;
  if (details?.dns_outcome === 'validated') return validatedNotice(details, domain);

  const notice = OUTCOME_NOTICES[details?.dns_outcome ?? ''];
  if (notice) return notice;

  // An outcome this client does not know, flagged as "could not tell".
  return details?.dns_indeterminate === true ? INCOMPLETE : COMPLETED;
}

/**
 * Whether the notice is a "verified, not live yet" one. Only newer status
 * signals (see `noticeOutdatedBy`) can retire it; a later TXT confirmation says
 * nothing about routing or the certificate.
 */
export function isProgressNotice(notice: DomainVerifyNotice | null | undefined): boolean {
  return notice != null && PROGRESS_NOTICE_KEYS.has(notice.messageKey);
}

/**
 * Whether Caddy reported something about the certificate after `earlier` was
 * read: a later failed request, or that the failure in it is over. The failure
 * is stored apart from the domain record, so no timestamp of the record says so.
 */
export function certificateFailureChanged(
  domain: DomainVerifyState | null | undefined,
  earlier: DomainVerifyState | null | undefined
): boolean {
  const failure = domain?.certificate_issuance_failure;
  const before = earlier?.certificate_issuance_failure;
  if (!failure) return !!before;
  return !before || failure.failed_at > before.failed_at;
}

/**
 * Whether a newer read of the domain has moved past what a "verified, not
 * live yet" notice says. The background monitor keeps checking routing and
 * TLS after a manual check, so such a notice is out of date once the same
 * signals would pick another one (the domain now resolves, or is live), or
 * once the domain is no longer verified. Other notices are not judged here.
 *
 * `shownFor` is the domain the notice was chosen for.
 */
export function noticeOutdatedBy(
  notice: DomainVerifyNotice | null | undefined,
  domain: DomainVerifyState | null | undefined,
  shownFor: DomainVerifyState | null | undefined
): boolean {
  if (!notice || !domain || !isProgressNotice(notice)) return false;
  if (domain.verified !== true) return true;
  if (notice.messageKey !== CERTIFICATE_CHECK_SKIPPED.messageKey) {
    return progressNotice(domain).messageKey !== notice.messageKey;
  }
  // The signals pick "ownership verified" where this notice was shown: only the
  // response of the check says that the handshake was left out. The time in it
  // counts from the failure the check saw, so a later failure makes it wrong.
  return (
    certificateFailureChanged(domain, shownFor) ||
    progressNotice(domain).messageKey !== OWNERSHIP_VERIFIED.messageKey
  );
}

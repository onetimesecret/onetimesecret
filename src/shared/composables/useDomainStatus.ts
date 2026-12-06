// src/shared/composables/useDomainStatus.ts

import type { CustomDomain } from '@/schemas/shapes/v3';
import { computed, type MaybeRefOrGetter, type Ref, toValue } from 'vue';
import { useI18n } from 'vue-i18n';

// Treat the cache as stale when the most recent vhost fetch failed within
// this window. After it, the cached value is too old to trust either way and
// we fall back to the regular active/warning/error precedence (which itself
// was likely written before the failure window started). See issue #3080.
const STALE_FRESHNESS_WINDOW_SECONDS = 6 * 60 * 60;

const ACTIVE_BLOB_STATUSES: readonly string[] = ['ACTIVE', 'ACTIVE_SSL', 'ACTIVE_SSL_PROXIED'];

/** Icon and colour for each status, in displayStatus precedence order. */
const STATUS_APPEARANCE = {
  stale: { icon: 'help-circle', color: 'text-amber-500 dark:text-amber-400' },
  active: { icon: 'check-circle', color: 'text-emerald-600 dark:text-emerald-400' },
  attention: { icon: 'alert-circle', color: 'text-amber-500 dark:text-amber-400' },
  certificateFailed: { icon: 'alert-circle', color: 'text-rose-600 dark:text-rose-500' },
  awaitingCertificate: { icon: 'timer-outline', color: 'text-sky-600 dark:text-sky-400' },
  inactive: { icon: 'close-circle', color: 'text-rose-600 dark:text-rose-500' },
} as const;

/**
 * The last certificate issuance failure Caddy reported, while current, or
 * null. Set by the edge's cert_failed event; cleared by cert_obtained or by a
 * probe that sees a valid certificate afterwards (server side:
 * CustomDomain::CertificateIssuance).
 *
 * `isCertificateFailed`: verified, no certificate seen yet (the probe says
 * PENDING_SSL, or has not written a blob yet), and the last attempt to get
 * one failed. The event can arrive before the first probe does. Unlike
 * plain waiting, this usually needs the customer (a CAA record, DNS pointing
 * elsewhere) or support (CA rate limits).
 */
function useCertificateFailure(
  domain: MaybeRefOrGetter<CustomDomain | null>,
  isVerified: Ref<boolean>,
  isPendingSsl: Ref<boolean>
) {
  const certificateFailure = computed(() => toValue(domain)?.certificate_issuance_failure ?? null);
  const isCertificateFailed = computed(
    () =>
      isVerified.value &&
      (isPendingSsl.value || !toValue(domain)?.vhost?.status) &&
      certificateFailure.value !== null
  );
  return { certificateFailure, isCertificateFailed };
}

export function useDomainStatus(domain: MaybeRefOrGetter<CustomDomain | null>) {
  const { t } = useI18n(); // Must be called at setup time, not in computed callbacks

  // The status blob (`vhost.status`) says what was last seen on the network:
  // whether the name resolves here and whether a certificate is served.
  // `verified` says whether the TXT ownership check has passed. They are
  // written independently, and the blob alone must not promise more than
  // `verified` allows: a domain that lost its TXT record is demoted
  // (verified=false) while the certificate issued earlier keeps serving for
  // weeks, so the probe keeps writing ACTIVE_SSL. An unverified domain is not
  // ready on the backend (no certificate issuance or renewal, no auth URLs),
  // whatever the blob says.
  const hasActiveBlobStatus = computed(() =>
    ACTIVE_BLOB_STATUSES.includes(toValue(domain)?.vhost?.status ?? '')
  );

  const isVerified = computed(() => toValue(domain)?.verified === true);

  /** Resolving and serving per the blob, and ownership is confirmed. */
  const isActive = computed(() => hasActiveBlobStatus.value && isVerified.value);

  const isWarning = computed(() => toValue(domain)?.vhost?.status === 'DNS_INCORRECT');

  // PENDING_SSL is written by the caddy_on_demand status probe: the name
  // resolves but no certificate was seen. Caddy can only obtain one after the
  // ACME ask endpoint says yes, which needs the TXT check to have passed.
  const isPendingSsl = computed(() => toValue(domain)?.vhost?.status === 'PENDING_SSL');

  /**
   * Verified and resolving, first certificate not issued yet. This is the
   * normal state between a passing TXT check and the first request Caddy
   * serves for the name. Not an error and nothing for the customer to do.
   */
  const isAwaitingCertificate = computed(() => isPendingSsl.value && isVerified.value);
  const certificate = useCertificateFailure(domain, isVerified, isPendingSsl);

  /**
   * The name resolves here per the blob (active or certificate pending), or
   * there is no blob yet, but ownership is not confirmed: the TXT check has
   * not passed yet, or it passed once and the record has since gone. The
   * customer has to act, so this is a "no", kept apart from `isStale`
   * ("could not tell"). A blob that says the name does not resolve here
   * keeps its own state (DNS incorrect, inactive). No blob at all is the
   * normal state of a new domain: under `approximated` the virtual host is
   * created by verification once ownership is verified, and under the other
   * strategies the first probe writes it.
   */
  const needsOwnershipCheck = computed(() => {
    const current = toValue(domain);
    if (!current || isVerified.value) return false;
    return hasActiveBlobStatus.value || isPendingSsl.value || !current.vhost?.status;
  });

  const isError = computed(
    () =>
      !!toValue(domain) &&
      !hasActiveBlobStatus.value &&
      !isWarning.value &&
      !isPendingSsl.value &&
      !needsOwnershipCheck.value &&
      !certificate.isCertificateFailed.value
  );

  /**
   * True when the most recent vhost-status fetch failed within the
   * staleness window. The frontend uses this to surface a "verification
   * check failed" affordance and route the user to the verify page.
   */
  const isStale = computed(() => {
    const failedAt = toValue(domain)?.vhost_fetch_failed_at;
    if (failedAt == null) return false;
    const ageSeconds = Date.now() / 1000 - Number(failedAt);
    return ageSeconds >= 0 && ageSeconds < STALE_FRESHNESS_WINDOW_SECONDS;
  });

  /**
   * The customer has something to do, or the last check failed. Consumers turn
   * the status into a link to the verification screen. A verified domain that
   * is only waiting for its first certificate is deliberately not included.
   */
  const needsAttention = computed(() =>
    [isWarning, isError, isStale, needsOwnershipCheck, certificate.isCertificateFailed].some(
      (f) => f.value
    )
  );

  // "Unverified" is the stale label only: the last status check failed, so we
  // could not tell. An outstanding ownership check is a different state with
  // its own text, so the two stay apart for screen-reader users as well (the
  // icons that also differ are aria-hidden).
  const displayStatus = computed(() => {
    if (!toValue(domain)) return '';
    if (isStale.value) return t('web.STATUS.unverified');
    if (isActive.value) return t('web.STATUS.active');
    if (isWarning.value) return t('web.STATUS.dns_incorrect');
    if (certificate.isCertificateFailed.value) return t('web.STATUS.certificate_failed');
    if (isAwaitingCertificate.value) return t('web.STATUS.pending_ssl');
    if (needsOwnershipCheck.value) return t('web.domains.pending_verification');
    return t('web.STATUS.inactive');
  });

  // displayStatus's order, except that the amber states come before the two
  // certificate states. They never overlap: both certificate states require
  // `verified`, and needsOwnershipCheck requires it to be false.
  const appearance = computed(() => {
    if (isStale.value) return STATUS_APPEARANCE.stale;
    if (isActive.value) return STATUS_APPEARANCE.active;
    if (isWarning.value || needsOwnershipCheck.value) return STATUS_APPEARANCE.attention;
    if (certificate.isCertificateFailed.value) return STATUS_APPEARANCE.certificateFailed;
    if (isAwaitingCertificate.value) return STATUS_APPEARANCE.awaitingCertificate;
    return STATUS_APPEARANCE.inactive;
  });
  const statusIcon = computed(() => appearance.value.icon);
  const statusColor = computed(() => appearance.value.color);

  return {
    isActive,
    isWarning,
    isError,
    isAwaitingCertificate,
    ...certificate,
    needsOwnershipCheck,
    needsAttention,
    isStale,
    displayStatus,
    statusIcon,
    statusColor,
  };
}

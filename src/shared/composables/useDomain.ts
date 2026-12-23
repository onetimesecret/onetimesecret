// src/shared/composables/useDomain.ts

import { ApplicationError } from '@/schemas/errors';
import { useDomainsStore, useNotificationsStore } from '@/shared/stores';
import type { GetDomainOptions } from '@/shared/stores/domainsStore';
import { domainVerifyNotice } from '@/shared/utils/domainVerifyNotice';
import { computed, getCurrentScope, ref, type EffectScope } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRouter, type Router } from 'vue-router';

import { AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';

/**
 * Composable for managing state for a single domain.
 *
 * @param {string} [domainId] - Optional ID of the domain to manage
 * @returns {Object} Domain management methods and reactive state
 *
 * @property {Ref<boolean>} isLoading - Indicates if any async operation is in progress
 * @property {Ref<boolean>} isInitialized - Indicates if the domain data has been loaded
 * @property {Ref<ApplicationError|null>} error - Holds any error that occurred during operations
 * @property {Ref<any>} domain - Contains the domain record data
 * @property {Ref<any>} details - Contains additional domain details
 * @property {ComputedRef<boolean>} canVerify - Indicates if domain verification is possible
 * @property {Function} initialize - Loads the domain data
 * @property {Function} verify - Initiates domain verification
 * @property {Function} remove - Deletes the domain
 *
 * @example
 * const { domain, isLoading, initialize, verify } = useDomain('domain-123');
 * await initialize();
 */

// The domain is gone or no longer visible to this viewer: deleted, moved, or
// access revoked. Retrying cannot change that answer.
const isDomainUnavailable = (err: ApplicationError) =>
  err.code === 404 || err.code === 422 || err.code === 403;

// An error handler that leaves the page for an unavailable domain, unless the
// request outlived the page. Returns whether it navigated.
function leaveForUnavailableDomain(router: Router, scope: EffectScope | undefined) {
  return (err: ApplicationError): boolean => {
    if (!isDomainUnavailable(err) || scope?.active === false) return false;
    void router.push({ name: 'NotFound' });
    return true;
  };
}

export function useDomain(domainId?: string) {
  const store = useDomainsStore();
  const notifications = useNotificationsStore();
  const router = useRouter();
  const { t } = useI18n();

  const isLoading = ref(false);
  const isInitialized = ref(false);
  const error = ref<ApplicationError | null>(null);
  const domain = ref<any>(null);
  const details = ref<any>(null);

  const scope = getCurrentScope();
  const leaveIfUnavailable = leaveForUnavailableDomain(router, scope);

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => {
      if (!leaveIfUnavailable(err)) error.value = err;
    },
  };

  const { wrap } = useAsyncHandler(defaultAsyncHandlerOptions);
  // Background reads stay quiet so the next poll can retry, but an unavailable
  // domain leaves the page (ending its polling) as a foreground read does.
  const { wrap: wrapBackground } = useAsyncHandler({ notify: false, onError: leaveIfUnavailable });

  const canVerify = computed(() => {
    if (!domain.value) return false;
    const currentTime = Math.floor(Date.now() / 1000);
    const lastMonitored = domain.value?.vhost?.last_monitored_unix ?? 0;
    const domainUpdated = Math.floor(domain.value.updated.getTime() / 1000);
    return !lastMonitored || currentTime - domainUpdated >= 10;
  });

  // A background read can finish after a post-verification refresh. Keep
  // the newer request's result and discard reads that outlive the page.
  let loadRevision = 0;

  const load = async (options?: GetDomainOptions) => {
    if (!domainId) return false;
    const revision = ++loadRevision;
    const data = await store.getDomain(domainId, options);
    if (scope?.active === false || revision !== loadRevision) return false;
    domain.value = data.record;
    details.value = data.details;
    isInitialized.value = true;
    return true;
  };

  // Resolves to `true` only when the refetch actually landed. `wrap` returns
  // `undefined` (and surfaces an error notification) when getDomain throws,
  // so callers can gate success feedback on a real refresh instead of
  // assuming one happened.
  const initialize = () => wrap(() => load());

  const verify = () =>
    wrap(async () => {
      if (!domainId) return;
      const result = await store.verifyDomain(domainId);
      const notice = domainVerifyNotice(result.details, result.record);
      notifications.show(t(notice.toastKey ?? notice.messageKey), notice.severity, 'top');
      await initialize();
    });

  const remove = () =>
    wrap(async () => {
      if (!domainId) return;
      await store.deleteDomain(domainId);
      notifications.show(t('web.domains.domain_removed_successfully'), 'success', 'top');
      router.push({ name: 'Domains' });
    });

  return {
    isLoading,
    isInitialized,
    error,
    domain,
    details,
    canVerify,
    initialize,
    // The background read: a timer asks, not a person, so the request is
    // declared passive and does not count as session activity. A page left
    // open on its poll then still reaches the session's inactivity timeout.
    refresh: () => wrapBackground(() => load({ passive: true })),
    verify,
    remove,
  };
}

// src/shared/composables/useDomainContext.ts

/**
 * Domain Context Composable
 *
 * Provides workspace-level domain context for managing secrets
 * across multiple custom domains. Domain context is a session-level filter
 * that determines which domain context is active for the current workspace.
 *
 * Domains are scoped to the currently active organization - when the user
 * switches organizations, the available domains list updates accordingly.
 *
 * @see docs/product/interaction-modes.md - Domain Context concept
 */

import { loggingService } from '@/services/logging.service';
import {
  useResourcePermissions,
  type FetchPermissionsOptions,
} from '@/shared/composables/useResourcePermissions';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { normalizeDomainHost } from '@/shared/utils/domain-host';
import type { AxiosInstance } from 'axios';
import { computed, effectScope, inject, ref, watch, type EffectScope } from 'vue';

import { confirmedOrganization, currentDomain } from './domainContextState';

export interface DomainContext {
  /** The domain hostname (e.g., "acme.example.com" or "onetimesecret.com") */
  domain: string;
  /** The external ID for API calls (e.g., "cd1234abcdef") - undefined for canonical domain */
  extid: string | undefined;
  /** Display-friendly name for the context */
  displayName: string;
  /** Whether this is the canonical (default) domain */
  isCanonical: boolean;
}

// Shared state for domain context across components
const isInitialized = ref(false);
const isLoadingDomains = ref(false);

let fetchGeneration = 0;
let domainsOrganization: string | undefined;
// A choice on this page supersedes the preference received at bootstrap.
// Automatic fallbacks never become the user's choice.
let chosenDomain = '';
let saveGeneration = 0;
let savingDomain: Promise<void> | undefined;
const pendingAdditions = new Set<Promise<void>>();

// Track whether module-level watcher has been set up (only do once)
let watcherScope: EffectScope | undefined;

// Bootstrap store reference - initialized on first composable use
let bootstrapStoreInstance: ReturnType<typeof useBootstrapStore> | null = null;

// Domain data extracted from permissions API (replaces domainsStore for dropdown context).
// Every registered domain of the current org, served or not; see buildAvailableDomains.
const permissionsDomains = computed(() => confirmedOrganization.value?.domains ?? []);
let permissionsInstance: ReturnType<typeof useResourcePermissions> | null = null;

function canViewDomain(orgId: string | undefined, id: string | undefined) {
  const org = confirmedOrganization.value;
  return !!org && !!id && org.extid === orgId &&
    org.domains.some(domain => domain.extid === id && domain.permissions.can_view);
}

/** Get bootstrap store instance (lazy singleton) */
function getBootstrapStore(): ReturnType<typeof useBootstrapStore> {
  if (!bootstrapStoreInstance) {
    bootstrapStoreInstance = useBootstrapStore();
  }
  return bootstrapStoreInstance;
}

/** Get permissions composable instance (lazy singleton, must be called during setup) */
function getPermissions(): ReturnType<typeof useResourcePermissions> {
  if (!permissionsInstance) {
    permissionsInstance = useResourcePermissions();
  }
  return permissionsInstance;
}

/** Get config values from bootstrap store (reads current values, normalized) */
function getConfig() {
  const store = getBootstrapStore();
  // canonical_domain is the canonical LINK domain (DEFAULT_DOMAIN, resolved
  // server-side as default||site.host). site_host is the app's own hostname
  // and may differ; fall back to it only for older bootstrap payloads.
  const canonicalDomain = normalizeDomainHost(store.canonical_domain || store.site_host);
  const pool = (store.link_domains ?? []).map(normalizeDomainHost).filter(Boolean);
  return {
    domainsEnabled: store.domains_enabled,
    canonicalDomain,
    // Operator link pool (LINK_DOMAINS, #4063): the domains offered in the
    // picker. The server always resolves an unset LINK_DOMAINS to
    // [canonical_domain] and fails boot when a configured pool names no
    // parseable host (Onetime::Config.validate_link_domains!), so an empty
    // array here means exactly one thing -- a stale pre-#4063 payload -- and
    // only then do we re-derive the canonical entry ourselves. canonicalDomain
    // is NOT guaranteed to be a member: the canonical host may be an internal
    // platform address the operator deliberately hides from the picker.
    linkDomains: pool.length ? pool : [canonicalDomain].filter(Boolean),
    serverDomainContext: normalizeDomainHost(store.domain_context),
    // Already display_domain values server-side; normalized anyway so the
    // membership tests below cannot depend on which side produced a string.
    customDomains: (store.custom_domains ?? []).map(normalizeDomainHost).filter(Boolean),
    // True when this page is being served from a tenant-branded host. Read
    // straight from domain_strategy, and NOT inferred from `display_domain !==
    // canonical_domain` the way the pre-#4063 code did: on an operator
    // link-pool host those two also differ, but the strategy is :canonical and
    // none of the branded-host rules apply. (domain_strategy is not surfaced
    // raw — this predicate is the only thing it is read for.)
    onCustomDomain: store.domain_strategy === 'custom',
    // The host actually serving this page. Only meaningful alongside
    // onCustomDomain, where it names the branded host and is the domain the
    // server anchors links on no matter what share_domain asks for.
    displayDomain: normalizeDomainHost(store.display_domain),
  };
}

/**
 * The link-pool entries actually offerable in the CURRENT browsing context.
 *
 * On a tenant-branded host the canonical domain is dropped. Selecting it there
 * is silently ignored end-to-end: process_share_domain nils out anchor hosts,
 * then determine_share_domain falls through to `display_domain if
 * custom_domain?` and anchors the link on the branded host anyway. Offering a
 * row whose selection the generated link contradicts is worse than not
 * offering it. (Pool members are NOT dropped -- v2 honors an authenticated
 * user's explicit pool selection from a branded host.)
 */
function getOfferableLinkDomains(): string[] {
  const { linkDomains, canonicalDomain, onCustomDomain } = getConfig();
  if (!onCustomDomain) return linkDomains;
  return linkDomains.filter((domain) => domain !== canonicalDomain);
}

/**
 * Preferred fallback drawn from the offerable link pool, for the paths that
 * have no user selection yet (currentContext before init, resetContext, and
 * the domains-disabled init branch).
 *
 * Canonical wins when it is offerable -- that keeps the historical "reset
 * returns you to the canonical domain" behavior -- otherwise the pool head.
 * Both are guaranteed members of availableDomains (buildAvailableDomains
 * appends every offerable pool entry), so setContext can round-trip the
 * result. Returns '' only when there is no offerable pool at all, which is the
 * one value the availableDomains invariant explicitly permits: the server
 * reads an empty share_domain as "no request" and anchors the link on
 * whichever host served the page.
 */
function getPoolFallbackDomain(): string {
  const { canonicalDomain } = getConfig();
  const offerable = getOfferableLinkDomains();
  if (canonicalDomain && offerable.includes(canonicalDomain)) return canonicalDomain;
  return offerable[0] ?? '';
}

/** Get display name for a given domain */
function getDomainDisplayName(domain: string): string {
  // Fall back to the pool, not canonicalDomain: naming the canonical host
  // here would surface an address the operator excluded from the picker.
  const name = domain || getPoolFallbackDomain();
  if (!name) {
    console.error('[useDomainContext] getDomainDisplayName called with no domain and an empty link pool');
  }
  return name || 'unknown';
}

/** Build available domains list from store */
function buildAvailableDomains(
  storeDomains: Array<{ display_domain: string; served: boolean }>
): string[] {
  // Ordering contract: the org's served custom domains first (permissions
  // order), then every OFFERABLE link-pool entry not already listed (pool
  // order). Every entry currentContext/resetContext/getPreferredDomain can
  // produce must appear here, because setContext silently rejects anything
  // that does not -- and nothing may appear here that the server would then
  // ignore or refuse, see getOfferableLinkDomains. A registered domain that is
  // not served yet (pending ownership verification) is left out: its links
  // would open to a 404, and secret creation refuses it as a share_domain.
  const domainNames = storeDomains
    .filter((d) => d.served === true)
    .map((d) => normalizeDomainHost(d.display_domain));
  getOfferableLinkDomains().forEach((domain) => {
    if (domain && !domainNames.includes(domain)) {
      domainNames.push(domain);
    }
  });
  return domainNames;
}

/** Get the preferred default domain (custom domain preferred over link pool) */
function getPreferredDomain(available: string[]): string {
  const { linkDomains } = getConfig();
  // Prefer the first entry the operator did NOT bless -- pool membership, not
  // "!== canonical", is what separates an operator entry from a customer's own
  // domain. The two sets can overlap (ConfigureDomains warns about, but does
  // not prevent, listing a registered CustomDomain in LINK_DOMAINS), so this
  // predicate is a sufficient test for "customer's domain" and not a necessary
  // one: an overlapping host fails it and falls to the tail.
  const customDomain = available.find((d) => !linkDomains.includes(d));
  // The tail is not a coin flip. buildAvailableDomains puts the org's domains
  // ahead of every pool entry, so `available[0]` is a customer domain whenever
  // the org has any, and the pool head only when it has none -- which is the
  // same answer the predicate would give. Never a value absent from
  // `available` -- setContext would drop it.
  return customDomain || available[0] || '';
}

/** Find extid for a given display_domain from store domains */
function findExtidByDomain(
  storeDomains: Array<{ display_domain: string; extid: string }>,
  domain: string
): string | undefined {
  // Both sides normalized: availableDomains entries have been through
  // normalizeDomainHost, so a raw comparison would miss on any host the
  // permissions API spelled differently (case, port).
  const target = normalizeDomainHost(domain);
  return storeDomains.find((d) => normalizeDomainHost(d.display_domain) === target)?.extid;
}

/** Find display_domain for a given extid from store domains */
function findDomainByExtid(
  storeDomains: Array<{ display_domain: string; extid: string }>,
  extid: string
): string | undefined {
  const found = storeDomains.find((d) => d.extid === extid)?.display_domain;
  // Normalized so the result round-trips through setContext, which tests
  // membership against the normalized availableDomains list.
  return found === undefined ? undefined : normalizeDomainHost(found);
}

// A stalled response must not block all future choices on this page.
const DOMAIN_SAVE_TIMEOUT_MS = 10_000;

async function saveDomain($api: AxiosInstance, domain: string): Promise<void> {
  try {
    await $api.post('/api/account/update-domain-context', { domain }, {
      timeout: DOMAIN_SAVE_TIMEOUT_MS,
    });
  } catch {
    console.warn('[useDomainContext] Failed to sync to server');
  }
}

/**
 * The server remembers the last write it processes. Keep the picker responsive
 * but let only the latest waiting choice follow the active write, even when
 * different components made those choices.
 */
async function syncDomainContextToServer(
  $api: AxiosInstance | undefined,
  domain: string
): Promise<void> {
  const generation = ++saveGeneration;
  if (!$api) return;
  const auth = useAuthStore();
  if (!auth.protectedActionsAvailable) return;

  if (savingDomain) await savingDomain;
  // Domain creation can itself select a domain. Wait for its outcome before
  // dispatching a queued write, regardless of which reply arrives first.
  while (pendingAdditions.size && generation === saveGeneration) {
    await Promise.all(pendingAdditions);
  }
  // The account or session may have changed while waiting (ADR-046).
  if (generation !== saveGeneration || !auth.protectedActionsAvailable) return;

  const save = saveDomain($api, domain);
  savingDomain = save;
  await save;
  if (savingDomain === save) savingDomain = undefined;
}

/**
 * A served domain becomes the server preference on add. If the server selected
 * nothing or the add failed, let the waiting choice proceed. Don't let a lost
 * add response block subsequent saves indefinitely.
 */
function beginDomainAddition(
  refreshDomains: () => Promise<boolean>,
  setContext: (domain: string, skipBackendSync: boolean) => Promise<void>
) {
  const beforeAdd = saveGeneration;
  let release!: () => void;
  const pending = new Promise<void>((resolve) => { release = resolve; });
  pendingAdditions.add(pending);
  const timer = setTimeout(resume, DOMAIN_SAVE_TIMEOUT_MS);

  function resume() {
    clearTimeout(timer);
    pendingAdditions.delete(pending);
    release();
  }

  async function finish(domain?: string | null) {
    // A choice during the request or the snapshot refresh takes precedence.
    const selected = beforeAdd === saveGeneration ? domain : null;
    if (selected) ++saveGeneration;
    const generation = saveGeneration;
    resume();
    await refreshDomains();
    if (selected && generation === saveGeneration) await setContext(selected, true);
  }

  return { finish, cancel: resume };
}

function clearDomainChoice(): void {
  chosenDomain = '';
  ++saveGeneration;
  savingDomain = undefined;
  pendingAdditions.clear();
}

/**
 * Persist domain selection: registered custom domains and operator link-pool
 * entries sync to server + sessionStorage; everything else clears the session.
 *
 * The predicate is `custom_domains ∪ link_domains`, canonical domain INCLUDED.
 *
 * - Pool entries (LINK_DOMAINS, #4063) have no CustomDomain row and so are never
 *   in `custom_domains`. Gating on that list alone wrote nothing and synced
 *   nothing for them, so the picker silently reset on every reload.
 * - The server admits exactly this set: UpdateDomainContext#valid_domain?
 *   (apps/api/account/logic/account/update_domain_context.rb:93) accepts
 *   `DomainStrategy.canonical_host?(domain)` -- an exact match against the
 *   canonical set, which every pool member joined -- or the customer's own
 *   custom domains. A peer/sibling of a pool member matches neither list here
 *   and would be rejected there, so we must not persist it.
 * - The canonical domain used to be carved OUT of this set, on the reasoning
 *   that absent sessionStorage is itself the canonical/default state. That
 *   held only as long as nothing else remembered a selection. It does not:
 *   `sess['domain_context']` outlives sessionStorage and there is no endpoint
 *   that clears it, so selecting canonical dropped the local half of the
 *   preference while leaving the server half pointing at the previously
 *   selected custom domain -- and selectBestDomain reads the server half
 *   FIRST, so the next reload silently reverted the switch. Writing the
 *   canonical selection through both halves is what keeps them from diverging;
 *   it needs no clear path because there is no longer a selection that
 *   deliberately leaves one half stale.
 */
async function persistDomainContext(
  $api: AxiosInstance | undefined,
  domain: string,
  skipBackendSync: boolean
): Promise<void> {
  chosenDomain = domain;
  const { customDomains, linkDomains } = getConfig();
  if (customDomains.includes(domain) || linkDomains.includes(domain)) {
    writeTabDomain(domain);
    if (!skipBackendSync) await syncDomainContextToServer($api, domain);
  } else {
    // A newly served domain can appear in permissions before the bootstrap
    // list includes it. Clear the old tab choice here and on an empty reset.
    writeTabDomain(null);
  }
}

/**
 * Resolve the active DomainContext from module state.
 *
 * Module-level rather than inline in the composable so the reactive read set
 * is identical for every caller (all state it touches is module-level too).
 */
function buildCurrentContext(): DomainContext {
  const { canonicalDomain } = getConfig();
  // Pre-init / anonymous callers land here. The fallback must be offerable:
  // SecretForm posts currentContext.domain as share_domain on every creation
  // (the anonymous homepage included), and guests may only name pool members.
  const domain = currentDomain.value || getPoolFallbackDomain();
  const isCanonical = domain === canonicalDomain;
  return {
    domain,
    extid: isCanonical ? undefined : findExtidByDomain(permissionsDomains.value, domain),
    displayName: getDomainDisplayName(domain),
    isCanonical,
  };
}

/**
 * Reset to the pool's preferred entry (canonical when it is offerable), never
 * to a canonical host the operator excluded from the picker.
 *
 * Goes through persistDomainContext rather than only clearing sessionStorage:
 * `sess['domain_context']` has no clear endpoint, so a local-only reset leaves
 * the server still naming the old selection and selectBestDomain restores it
 * on the next load. Writing the default through both halves IS the reset.
 *
 * On a branded host the pool fallback can be '' -- getOfferableLinkDomains
 * drops the canonical entry there, and with LINK_DOMAINS unset that is the
 * whole pool, which makes this the DEFAULT configuration rather than an edge
 * case. '' is not a resettable value: the endpoint rejects a blank domain
 * (UpdateDomainContext#field_specific_concerns), the rejection is swallowed by
 * syncDomainContextToServer's catch, and the server half would keep naming the
 * old selection for selectBestDomain to restore. So fall back to the host being
 * browsed instead. It is a value both halves accept -- it is one of the
 * customer's own custom domains, so valid_domain? admits it and it is already
 * in availableDomains -- and it is where determine_share_domain anchors links
 * from this host regardless of what share_domain asks for. "Reset to canonical"
 * was always fiction on a branded host; this is what actually happens.
 */
async function resetDomainContext($api: AxiosInstance | undefined): Promise<void> {
  const { onCustomDomain, displayDomain } = getConfig();
  const domain = getPoolFallbackDomain() || (onCustomDomain ? displayDomain : '');
  currentDomain.value = domain;
  await persistDomainContext($api, domain, false);
}

function writeTabDomain(domain: string | null): void {
  try {
    if (domain === null) {
      sessionStorage.removeItem('domainContext');
    } else {
      sessionStorage.setItem('domainContext', domain);
    }
  } catch {
    // A full or blocked tab cache must not interrupt selection or server sync.
  }
}

function readTabDomain(): string {
  try {
    return normalizeDomainHost(sessionStorage.getItem('domainContext'));
  } catch {
    // Unavailable tab storage must not prevent the permissions request.
    return '';
  }
}

function pendingPoolDomain(orgExtid: string | undefined): string {
  const { domainsEnabled, serverDomainContext } = getConfig();
  // A saved workspace domain may still be confirmed. Never replace it with
  // an older tab choice just because the pool is available first.
  const choice = chosenDomain ||
    (orgExtid && domainsEnabled ? serverDomainContext || readTabDomain() : '');
  return getOfferableLinkDomains().includes(choice) ? choice : '';
}

/**
 * Create domain fetcher using the permissions API.
 * Extracts domains for the current organization from the bulk permissions response.
 * @see src/tests/composables/useDomainContext.spec.ts
 */
function createPermissionsFetcher(
  organizationStore: ReturnType<typeof useOrganizationStore>,
) {
  // Timer reads (status polling and verification retries) are passive.
  const readPermissions = (options: FetchPermissionsOptions) =>
    options.passive === true
      ? permissionsInstance!.fetchAllPermissions({ passive: true })
      : permissionsInstance!.fetchAllPermissions();

  const fetchDomains = async (
    options: FetchPermissionsOptions,
    canApply = () => true
  ): Promise<boolean> => {
    const generation = ++fetchGeneration;
    const orgExtid = organizationStore.currentOrganization?.extid;
    if (domainsOrganization !== orgExtid) {
      domainsOrganization = orgExtid;
      // Only the offerable link pool is known before the new permissions arrive.
      confirmedOrganization.value = undefined;
      currentDomain.value = pendingPoolDomain(orgExtid);
      isInitialized.value = false;
    }
    isLoadingDomains.value = false;
    if (!getConfig().domainsEnabled) return true;
    if (!orgExtid) {
      loggingService.debug('[useDomainContext] Skipping fetch: no currentOrganization set yet');
      return false;
    }

    isLoadingDomains.value = true;
    try {
      const result = await readPermissions(options);
      if (generation !== fetchGeneration || !canApply()) return false;
      // useResourcePermissions swallows its own fetch error and resolves null.
      // That is a fetch that did not land, not an org with no domains: keep
      // the snapshot we have rather than emptying the picker.
      if (!result) return false;

      const orgPerms = result.organizations.find(o => o.extid === orgExtid);
      confirmedOrganization.value = orgPerms;
      reconcileSelection(buildAvailableDomains(permissionsDomains.value));
      return true;
    } catch (error) {
      if (error instanceof Error && error.name !== 'AbortError') {
        console.warn('[useDomainContext] Failed to fetch permissions:', error);
      }
      return false;
    } finally {
      if (generation === fetchGeneration) isLoadingDomains.value = false;
    }
  };

  return async (
    options: FetchPermissionsOptions & { retryOnce?: boolean } = {}
  ): Promise<boolean> => {
    if (!options.retryOnce) return fetchDomains(options);

    const orgExtid = organizationStore.currentOrganization?.extid;
    const customer = getBootstrapStore().custid;
    const request = fetchDomains(options);
    // The fetch increments this synchronously. A newer read takes precedence.
    const generation = fetchGeneration;
    const refreshed = await request;

    // Verification can finish setup and stop the page's status poll. Retry the
    // shared picker read once, even if the owner already left for Create Link.
    if (!refreshed && orgExtid && generation === fetchGeneration) {
      // A reload notice can appear while the timer or the read is pending.
      const stillCurrent = () =>
        organizationStore.currentOrganization?.extid === orgExtid &&
        getBootstrapStore().custid === customer &&
        useAuthStore().protectedActionsAvailable;
      setTimeout(() => {
        if (generation !== fetchGeneration || !stillCurrent()) return;
        void fetchDomains({ passive: true }, stillCurrent);
      }, 10_000);
    }
    return refreshed;
  };
}

/**
 * Select the best domain from available options.
 * A fresh page prefers the server over old tab state. A new choice takes precedence.
 */
function selectBestDomain(available: string[]): string {
  if (chosenDomain) {
    return available.includes(chosenDomain) ? chosenDomain : getPreferredDomain(available);
  }

  const { serverDomainContext } = getConfig();
  // Normalized: a value stored by an older build (or by a server that kept the
  // configured spelling) must still match the normalized `available` list.
  const localContext = readTabDomain();

  if (serverDomainContext && available.includes(serverDomainContext)) {
    writeTabDomain(serverDomainContext);
    return serverDomainContext;
  } else if (localContext && available.includes(localContext)) {
    // Fall back to sessionStorage if valid
    return localContext;
  } else {
    // Fall back to preferred domain (first custom domain or canonical)
    return getPreferredDomain(available);
  }
}

/**
 * Settle the selection against a freshly fetched snapshot.
 *
 * Before the first successful fetch this IS the initial selection. After it,
 * a selection the new snapshot no longer offers -- the domain left the org,
 * or a verification check demoted it (served -> false) -- moves to the
 * preferred entry rather than staying on a value setContext would refuse and
 * secret creation would reject. A selection the snapshot still offers is
 * left alone: a refresh is not a reason to move the user.
 */
function reconcileSelection(available: string[]): void {
  if (!isInitialized.value) {
    currentDomain.value = selectBestDomain(available);
    isInitialized.value = true;
  } else if (currentDomain.value && !available.includes(currentDomain.value)) {
    currentDomain.value = getPreferredDomain(available);
  }
}

// Guard flag to prevent concurrent initialization attempts
let isInitializing = false;

/** Initialize domain context on module load (runs once). Returns promise for awaiting. */
async function initializeDomainContext(
  fetchFn: () => Promise<boolean>
): Promise<void> {
  if (isInitialized.value || isInitializing) return;

  isInitializing = true;
  const { domainsEnabled } = getConfig();

  try {
    if (domainsEnabled) {
      await fetchFn();
    } else {
      // Domains feature off: no permissions fetch, so the pool is the whole
      // of availableDomains. Land on a member of it, not on canonicalDomain.
      currentDomain.value = getPoolFallbackDomain();
      isInitialized.value = true;
    }
  } catch {
    // On error, don't mark initialized - allow retry via watcher
    console.warn('[useDomainContext] Initialization failed, will retry when org is available');
  } finally {
    // Always release the concurrency guard. The isInitialized ref tracks whether
    // initialization succeeded; isInitializing only prevents concurrent calls.
    isInitializing = false;
  }
}

/**
 * Composable for managing domain context in the workspace.
 * Domains are scoped to the current organization.
 */
export function useDomainContext() {
  const $api = inject('api') as AxiosInstance | undefined;
  const organizationStore = useOrganizationStore();
  getPermissions();

  // Type param omitted (buildAvailableDomains already returns string[])
  const availableDomains = computed(() => buildAvailableDomains(permissionsDomains.value));

  const fetchDomainsForOrganization = createPermissionsFetcher(organizationStore);

  // Set up module-level watcher ONCE to prevent multiple watchers racing
  if (!watcherScope) {
    // The snapshot is shared across route components. Its watcher must
    // survive the unmount of the component that first initialized it.
    watcherScope = effectScope(true);
    watcherScope.run(() => {
      watch(() => getBootstrapStore().custid, clearDomainChoice, { flush: 'sync' });
      watch(
        () => organizationStore.currentOrganization?.extid,
        () => { void fetchDomainsForOrganization(); },
        { flush: 'sync' }
      );
    });
  }

  /**
   * Re-read the org's domains and settle the selection against the result.
   *
   * `served` is a snapshot taken at startup and on organization switch. A
   * verification check changes it on the server (CustomDomain#served_as_tenant?)
   * without touching this snapshot, so a domain that just verified would stay
   * out of the picker, and a selected domain that just lost verification would
   * stay offered and selected, until a reload. Callers that complete such a
   * check (useDomainsManager.verifyDomain) call this afterwards. Resolves false
   * when the fetch did not land (no organization yet, superseded by a newer
   * fetch, or failed); the selection is then left untouched.
   *
   * A caller on a timer passes `{ passive: true }` so the read does not count
   * as session activity.
   */
  const refreshDomains = fetchDomainsForOrganization;
  const initPromise = initializeDomainContext(refreshDomains);

  const currentContext = computed<DomainContext>(buildCurrentContext);

  const setContext = async (domain: string, skipBackendSync = false): Promise<void> => {
    // Normalized first: availableDomains holds normalized hosts, so a raw host
    // from a caller (route param, stored preference) would be silently rejected.
    const selected = normalizeDomainHost(domain);
    if (!availableDomains.value.includes(selected)) return;
    currentDomain.value = selected;
    await persistDomainContext($api, selected, skipBackendSync);
  };

  /** Reverse lookup: find display_domain for a given extid */
  const getDomainByExtid = (extid: string): string | undefined =>
    findDomainByExtid(permissionsDomains.value, extid);

  /**
   * Set domain context by extid (route param). Skips backend sync by default.
   * A registered domain that is not offered (not served yet) leaves the
   * context where it is: its settings page names it, but links cannot use it.
   */
  const setContextByExtid = async (extid: string, skipBackendSync = true): Promise<void> => {
    const domain = getDomainByExtid(extid);
    if (!domain) {
      loggingService.debug('[useDomainContext] No domain found for extid', { extid });
      return;
    }
    if (!availableDomains.value.includes(domain)) {
      loggingService.debug('[useDomainContext] Domain for extid is not offered for links', { extid });
      return;
    }
    await setContext(domain, skipBackendSync);
  };

  return {
    currentContext,
    canViewDomain: (id?: string) => canViewDomain(organizationStore.currentOrganization?.extid, id),
    isContextActive: computed<boolean>(() => getConfig().domainsEnabled),
    hasMultipleContexts: computed<boolean>(() => availableDomains.value.length > 1),
    availableDomains,
    /** The current org's registered custom domains, including those not offered. */
    registeredDomainCount: computed<number>(() => permissionsDomains.value.length),
    isLoadingDomains: computed(() => isLoadingDomains.value),
    setContext,
    resetContext: () => resetDomainContext($api),
    refreshDomains,
    beginDomainAddition: () => beginDomainAddition(refreshDomains, setContext),
    getDomainDisplayName,
    getExtidByDomain: (domain: string) => findExtidByDomain(permissionsDomains.value, domain),
    getDomainByExtid,
    setContextByExtid,
    initialized: initPromise,
  };
}

/**
 * Reset module-level state for testing purposes.
 * This is necessary because the composable uses singleton state.
 * @internal - Test use only
 */
export function __resetDomainContextForTesting(): void {
  currentDomain.value = '';
  isInitialized.value = false;
  isLoadingDomains.value = false;
  isInitializing = false;
  watcherScope?.stop();
  watcherScope = undefined;
  ++fetchGeneration;
  domainsOrganization = undefined;
  clearDomainChoice();
  bootstrapStoreInstance = null;
  confirmedOrganization.value = undefined;
  permissionsInstance = null;
}

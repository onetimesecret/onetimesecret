// src/tests/composables/useDomainContext.spec.ts

import { beforeEach, describe, expect, it, vi, afterEach } from 'vitest';
import { nextTick } from 'vue';
import { createTestingPinia } from '@pinia/testing';
import { setActivePinia } from 'pinia';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import type { BulkPermissionsResponse } from '@/schemas/api/account/responses/permissions';

// --- Mock state ---

const emptyResponse: BulkPermissionsResponse = { organizations: [] };
const mockFetchAllPermissions = vi.fn().mockResolvedValue(emptyResponse);

const mockOrganizationStoreState = {
  currentOrganization: null as { objid: string; extid: string } | null,
};

// Mock useResourcePermissions - the composable now uses this instead of domainsStore
vi.mock('@/shared/composables/useResourcePermissions', () => ({
  useResourcePermissions: () => ({
    fetchAllPermissions: mockFetchAllPermissions,
  }),
}));

vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => mockOrganizationStoreState,
}));

/**
 * Build a BulkPermissionsResponse with domains for a given org extid.
 */
function buildPermissionsResponse(
  orgExtid: string,
  domains: string[],
  opts?: { role?: string; entitlements?: string[]; unserved?: string[] }
): BulkPermissionsResponse {
  return {
    organizations: [
      {
        extid: orgExtid,
        display_name: `Org ${orgExtid}`,
        is_default: true,
        membership: {
          role: (opts?.role ?? 'owner') as 'owner' | 'admin' | 'member',
          status: 'active',
          provisioning_source: null,
          invited_at: null,
          joined_at: '2026-01-01',
          entitlements: opts?.entitlements ?? ['custom_domains'],
        },
        permissions: {
          can_view: true,
          can_edit: true,
          can_delete: false,
          can_manage_settings: true,
        },
        domains: domains.map((d) => ({
          display_domain: d,
          extid: `cd_${d.replace(/\./g, '_')}`,
          served: !(opts?.unserved ?? []).includes(d),
          permissions: {
            can_view: true,
            can_edit: true,
            can_delete: false,
            can_manage_settings: false,
          },
        })),
        assignable_roles: ['member', 'admin'],
      },
    ],
  };
}

/**
 * Build a multi-org BulkPermissionsResponse.
 */
function buildMultiOrgPermissionsResponse(
  orgs: Array<{ extid: string; domains: string[] }>
): BulkPermissionsResponse {
  return {
    organizations: orgs.map((org) => ({
      extid: org.extid,
      display_name: `Org ${org.extid}`,
      is_default: false,
      membership: {
        role: 'owner' as const,
        status: 'active',
        provisioning_source: null,
        invited_at: null,
        joined_at: '2026-01-01',
        entitlements: ['custom_domains'],
      },
      permissions: {
        can_view: true,
        can_edit: true,
        can_delete: false,
        can_manage_settings: true,
      },
      domains: org.domains.map((d) => ({
        display_domain: d,
        extid: `cd_${d.replace(/\./g, '_')}`,
        served: true,
        permissions: {
          can_view: true,
          can_edit: true,
          can_delete: false,
          can_manage_settings: false,
        },
      })),
      assignable_roles: ['member', 'admin'],
    })),
  };
}

/**
 * Helper to configure the permissions mock for a given org.
 * Replaces the old setMockDomains which was synchronous.
 */
function setMockDomains(orgExtid: string, domains: string[]) {
  mockFetchAllPermissions.mockResolvedValue(
    buildPermissionsResponse(orgExtid, domains)
  );
}

describe('useDomainContext', () => {
  const mockSessionStorage = (() => {
    let store: Record<string, string> = {};
    return {
      getItem: (key: string) => store[key] || null,
      setItem: (key: string, value: string) => {
        store[key] = value.toString();
      },
      removeItem: (key: string) => {
        delete store[key];
      },
      clear: () => {
        store = {};
      },
    };
  })();

  /**
   * Helper to set up bootstrapStore with domain configuration
   */
  function setupBootstrapStore(config: {
    domains_enabled?: boolean;
    site_host?: string;
    canonical_domain?: string;
    display_domain?: string;
    custom_domains?: string[];
    /**
     * Operator link pool (LINK_DOMAINS, #4063), already resolved server-side.
     *
     * Defaults to `[]`, which is NOT "empty pool" -- it is the wire shape of a
     * stale pre-#4063 server, and the composable maps it back to
     * [canonicalDomain]. That default is why every case written before #4063
     * keeps its exact HEAD behavior, and it is what makes those cases the AC1
     * regression fence.
     */
    link_domains?: string[];
    domain_strategy?: 'canonical' | 'subdomain' | 'custom' | 'invalid';
    /** Server-side preferred domain (sess['domain_context']). Schema default is null. */
    domain_context?: string | null;
  }) {
    const pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
    });
    setActivePinia(pinia);

    const bootstrapStore = useBootstrapStore();
    bootstrapStore.domains_enabled = config.domains_enabled ?? true;
    bootstrapStore.site_host = config.site_host ?? 'onetimesecret.com';
    // Schema default is '' (older payloads omit it) - only set when provided
    bootstrapStore.canonical_domain = config.canonical_domain ?? '';
    bootstrapStore.display_domain = config.display_domain ?? config.site_host ?? 'onetimesecret.com';
    bootstrapStore.custom_domains = config.custom_domains ?? [];
    // Schema default is [] (pre-#4063 payloads omit it) - see the knob doc above
    bootstrapStore.link_domains = config.link_domains ?? [];
    bootstrapStore.domain_strategy = config.domain_strategy ?? 'canonical';
    bootstrapStore.domain_context = config.domain_context ?? null;
    // The server sync is a protected action (ADR-046#authority-action-gating).
    bootstrapStore.authStatus = 'authenticated';

    return { pinia, bootstrapStore };
  }

  /** Wait for async initialization to complete */
  async function waitForInit() {
    await nextTick();
    await new Promise((r) => setTimeout(r, 10));
  }

  beforeEach(async () => {
    vi.resetModules();
    vi.clearAllMocks();

    mockSessionStorage.clear();
    Object.defineProperty(window, 'sessionStorage', {
      value: mockSessionStorage,
      writable: true,
      configurable: true,
    });

    // Reset mock with default implementation
    mockFetchAllPermissions.mockReset();
    mockFetchAllPermissions.mockResolvedValue({ organizations: [] } as BulkPermissionsResponse);

    // Set a default organization - required for domain context initialization.
    // Both objid (for watcher) and extid (for fetcher) are required.
    mockOrganizationStoreState.currentOrganization = {
      objid: 'org-test-123',
      extid: 'org-ext-test-123',
    };

    const { __resetDomainContextForTesting } = await import(
      '@/shared/composables/useDomainContext'
    );
    __resetDomainContextForTesting();
  });

  afterEach(() => {
    vi.clearAllMocks();
  });

  describe('initialization', () => {
    it('initializes with canonical domain when no custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // No custom domains in permissions response
      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, isContextActive, hasMultipleContexts } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.displayName).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expect(isContextActive.value).toBe(true);
      expect(hasMultipleContexts.value).toBe(false);
    });

    it('initializes with first custom domain when custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, isContextActive, hasMultipleContexts } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.displayName).toBe('acme.example.com');
      expect(currentContext.value.isCanonical).toBe(false);
      expect(isContextActive.value).toBe(true);
      expect(hasMultipleContexts.value).toBe(true);
    });

    it('initializes with saved domain from sessionStorage if valid', async () => {
      mockSessionStorage.setItem('domainContext', 'widgets.example.com');

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('widgets.example.com');
      expect(currentContext.value.isCanonical).toBe(false);
    });

    it('ignores invalid saved domain from sessionStorage', async () => {
      mockSessionStorage.setItem('domainContext', 'invalid.example.com');

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      // Should fall back to first available domain
      expect(currentContext.value.domain).toBe('acme.example.com');
    });

    it('handles domains_enabled being false', async () => {
      setupBootstrapStore({
        domains_enabled: false,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { isContextActive } = useDomainContext();

      expect(isContextActive.value).toBe(false);
    });

    it('handles missing custom_domains array', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Empty domains in permissions response
      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, isContextActive } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(isContextActive.value).toBe(true);
    });
  });

  describe('canonical link domain source', () => {
    // The canonical entry represents the share-LINK domain (DEFAULT_DOMAIN,
    // resolved server-side as default||site.host and exposed as
    // canonical_domain), not the app's own hostname (site_host).

    it('uses canonical_domain for the default entry when it differs from site_host', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.displayName).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expect(availableDomains.value).toContain('onetimesecret.com');
      expect(availableDomains.value).not.toContain('eu.onetimesecret.com');
    });

    it('falls back to site_host when canonical_domain is absent (older payloads)', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: '',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });

    // Split deployment: the browser is on a regional host (display_domain ===
    // site_host) while the canonical link domain differs. Being on a
    // canonical-set host is not "on a custom domain" -- the canonical entry
    // must still be listed so currentContext resolves to a selectable value.

    it('lists the canonical entry when browsing on a regional host with no custom domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'eu.onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, hasMultipleContexts } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['onetimesecret.com']);
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expect(availableDomains.value).toContain(currentContext.value.domain);
      expect(hasMultipleContexts.value).toBe(false);
    });

    it('lists canonical alongside custom domains when browsing on a regional host', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'eu.onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['acme.example.com', 'onetimesecret.com']);
      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(availableDomains.value).toContain(currentContext.value.domain);
    });

    it('setContext(canonical) round-trips when browsing on a regional host', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'eu.onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('acme.example.com');

      await setContext('onetimesecret.com');
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);

      await setContext('acme.example.com');
      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.isCanonical).toBe(false);
    });

    it('marks custom domains non-canonical against canonical_domain, not site_host', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      // Custom domain preferred on init
      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.isCanonical).toBe(false);

      await setContext('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });
  });

  /**
   * Operator link pool (LINK_DOMAINS, #4063).
   *
   * The operator publishes the set of domains the picker may offer. That set is
   * NOT required to contain the canonical host: the motivating install serves
   * the app from an internal platform address (ge-abcd123.eu.otshosted.com)
   * which keeps working as a host but must never be offered as a link domain.
   * So `canonicalDomain` stops being a guaranteed-selectable value, and every
   * "fall back to canonical" site has to fall back to the pool instead.
   *
   * Two invariants drive these cases:
   *  - setContext silently drops any domain absent from availableDomains, so
   *    every path that produces a domain must produce a member of it, or ''
   *    (AC8). `expectSelectable` below is that check.
   *  - `link_domains: []` on the wire means exactly "stale pre-#4063 server",
   *    never "empty pool" -- the server resolves an unset LINK_DOMAINS to
   *    [canonical_domain] before it ever reaches the browser.
   *
   * Trap worth knowing when reading these: `isCanonical` is still
   * `domain === canonicalDomain`. With the canonical host excluded from the
   * pool, EVERY selectable domain reports isCanonical === false. "Has no extid"
   * and "is the canonical domain" were the same thing before #4063 and are not
   * any more.
   */
  describe('operator link pool (#4063)', () => {
    /** The install's own host: serves the app, deliberately not offered. */
    const INTERNAL_HOST = 'ge-abcd123.eu.otshosted.com';

    /**
     * AC8: currentContext.domain must always be something setContext would
     * accept -- a member of availableDomains -- or the empty string.
     * Compared as an object so a failure names the offending domain.
     */
    const expectSelectable = (available: string[], domain: string) =>
      expect({ domain, selectable: domain === '' || available.includes(domain) }).toEqual({
        domain,
        selectable: true,
      });

    it('AC1: a stale pre-#4063 payload (link_domains: []) lists customs then canonical', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'eu.onetimesecret.com',
        link_domains: [],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      // Byte-identical to HEAD: the composable re-derives [canonicalDomain]
      // only because the payload carried no pool at all.
      expect(availableDomains.value).toEqual([
        'acme.example.com',
        'widgets.example.com',
        'onetimesecret.com',
      ]);
      expect(currentContext.value.domain).toBe('acme.example.com');
      expectSelectable(availableDomains.value, currentContext.value.domain);
    });

    it('AC1: an unset LINK_DOMAINS (pool === [canonical]) lists customs then canonical', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'eu.onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'eu.onetimesecret.com',
        // What a #4063 server actually sends when LINK_DOMAINS is unset.
        link_domains: ['onetimesecret.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual([
        'acme.example.com',
        'widgets.example.com',
        'onetimesecret.com',
      ]);
      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.isCanonical).toBe(false);
    });

    it('AC2: a pool that excludes the canonical host keeps it out of the picker', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        link_domains: ['short.example.com'],
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, setContext } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['short.example.com']);
      expect(availableDomains.value).not.toContain(INTERNAL_HOST);
      expect(currentContext.value.domain).toBe('short.example.com');
      expect(currentContext.value.displayName).toBe('short.example.com');
      // The excluded canonical host is not selectable, so nothing can be the
      // "canonical" row: isCanonical is false for every offered domain.
      expect(currentContext.value.isCanonical).toBe(false);
      expectSelectable(availableDomains.value, currentContext.value.domain);

      // Not merely hidden: setContext rejects it like any unknown domain.
      await setContext(INTERNAL_HOST);
      expect(currentContext.value.domain).toBe('short.example.com');
    });

    it('AC8: resetContext lands on a pool member when the canonical host is excluded', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        custom_domains: ['acme.example.com'],
        link_domains: ['short.example.com', 'links.example.net'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, setContext, resetContext } = useDomainContext();

      await waitForInit();

      await setContext('links.example.net');
      expect(currentContext.value.domain).toBe('links.example.net');

      await resetContext();

      // Pool head, not the hidden canonical host.
      expect(currentContext.value.domain).toBe('short.example.com');
      expect(currentContext.value.domain).not.toBe(INTERNAL_HOST);
      expectSelectable(availableDomains.value, currentContext.value.domain);
    });

    it('AC8: currentContext falls back to a pool member when no organization is set', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        link_domains: ['short.example.com'],
      });

      // Anonymous / pre-org boot: the fetcher short-circuits and returns false,
      // so initialization never assigns currentDomain and currentContext is
      // resolved entirely by its own fallback.
      mockOrganizationStoreState.currentOrganization = null;
      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('short.example.com');
      expect(currentContext.value.domain).not.toBe(INTERNAL_HOST);
      expectSelectable(availableDomains.value, currentContext.value.domain);
    });

    it('AC8: currentContext falls back to a pool member when fetchAllPermissions rejects', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        link_domains: ['short.example.com'],
      });

      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});
      mockFetchAllPermissions.mockRejectedValue(new Error('Network error'));

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, isLoadingDomains } = useDomainContext();

      await waitForInit();

      expect(isLoadingDomains.value).toBe(false);
      expect(currentContext.value.domain).toBe('short.example.com');
      expect(currentContext.value.domain).not.toBe(INTERNAL_HOST);
      expectSelectable(availableDomains.value, currentContext.value.domain);

      warnSpy.mockRestore();
    });

    it('AC8: the domains-disabled branch lands on a pool member', async () => {
      setupBootstrapStore({
        domains_enabled: false,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        link_domains: ['short.example.com'],
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, isContextActive } = useDomainContext();

      await waitForInit();

      expect(isContextActive.value).toBe(false);
      expect(currentContext.value.domain).toBe('short.example.com');
      expectSelectable(availableDomains.value, currentContext.value.domain);
    });

    it('resets to the canonical host when it IS a pool member', async () => {
      // The historical contract (see 'resetContext > resets to canonical
      // domain'): reset means "back to the default link domain". Substituting
      // getPreferredDomain here would return the first CUSTOM domain instead.
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
        link_domains: ['short.example.com', 'onetimesecret.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, setContext, resetContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');
      expect(currentContext.value.domain).toBe('acme.example.com');

      await resetContext();

      // Canonical wins over the pool head because it is a member.
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expectSelectable(availableDomains.value, currentContext.value.domain);
    });

    it('prefers a real custom domain over an operator pool entry', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        custom_domains: ['acme.example.com'],
        link_domains: ['go.acme.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['acme.example.com', 'go.acme.com']);
      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.extid).toBe('cd_acme_example_com');
    });

    it('prefers a registered custom domain that is ALSO a pool entry', async () => {
      // Overlap case: ConfigureDomains warns but does not prevent an operator
      // from listing a host that is a registered CustomDomain, so both sets can
      // name the same host. getPreferredDomain's predicate ("not a pool entry")
      // then matches nothing and the tail takes over -- which is still correct,
      // because buildAvailableDomains puts the org's own domains ahead of every
      // pool entry, so `available[0]` IS the customer's domain. The pool entry
      // cannot win here regardless of the pool's own order.
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        custom_domains: ['brand.example.com'],
        link_domains: ['go.example.com', 'brand.example.com'],
      });

      setMockDomains('org-ext-test-123', ['brand.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['brand.example.com', 'go.example.com']);
      expect(currentContext.value.domain).toBe('brand.example.com');
      expect(currentContext.value.extid).toBe('cd_brand_example_com');
    });

    it('prefers the canonical entry over a sibling pool entry when no custom domains exist', async () => {
      // The discriminating case for "is this a real custom domain?": the old
      // test was `d !== canonicalDomain`, which picks the SECOND pool entry
      // here because it merely differs from canonical. Pool membership is the
      // correct test, and it leaves the canonical entry preferred.
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        link_domains: ['onetimesecret.com', 'short.example.com'],
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['onetimesecret.com', 'short.example.com']);
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });

    it('multi-entry pool: setContext round-trips to any member', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        link_domains: ['a.example.com', 'b.example.com', 'c.example.com'],
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, hasMultipleContexts, setContext } =
        useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual([
        'a.example.com',
        'b.example.com',
        'c.example.com',
      ]);
      expect(hasMultipleContexts.value).toBe(true);
      expect(currentContext.value.domain).toBe('a.example.com');

      await setContext('c.example.com');
      expect(currentContext.value.domain).toBe('c.example.com');
      expect(currentContext.value.extid).toBeUndefined();

      await setContext('b.example.com');
      expect(currentContext.value.domain).toBe('b.example.com');
      expectSelectable(availableDomains.value, currentContext.value.domain);
    });

    it('a pool entry that is also a registered custom domain appears once and keeps its extid', async () => {
      // The operator listed a host a customer has also registered. It must not
      // appear twice, and the surviving row is the CUSTOM one -- dropping the
      // extid would cost it its settings gear and its :extid navigation.
      setupBootstrapStore({
        domains_enabled: true,
        site_host: INTERNAL_HOST,
        canonical_domain: INTERNAL_HOST,
        display_domain: INTERNAL_HOST,
        custom_domains: ['acme.example.com'],
        link_domains: ['acme.example.com', 'short.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, getExtidByDomain, setContext } =
        useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['acme.example.com', 'short.example.com']);
      expect(
        availableDomains.value.filter((d) => d === 'acme.example.com')
      ).toHaveLength(1);
      expect(getExtidByDomain('acme.example.com')).toBe('cd_acme_example_com');

      await setContext('acme.example.com');
      expect(currentContext.value.extid).toBe('cd_acme_example_com');
    });

    // ------------------------------------------------------------------------
    // Branded host: the canonical domain is not offerable
    //
    // Selecting it there is ignored end to end -- process_share_domain nils
    // anchor hosts, then determine_share_domain falls through to
    // `display_domain if custom_domain?` and anchors the link on the branded
    // host regardless. Offering a row the generated link contradicts is worse
    // than not offering it. Pool members are a different question: v2 honors
    // an authenticated user's explicit pool selection from a branded host, so
    // they stay.
    // ------------------------------------------------------------------------
    it('drops the canonical domain from the picker while browsing a branded host', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'acme.example.com',
        domain_strategy: 'custom',
        custom_domains: ['acme.example.com'],
        link_domains: ['onetimesecret.com', 'short.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains, setContext, currentContext } = useDomainContext();

      await waitForInit();

      // Canonical gone; the pool member survives.
      expect(availableDomains.value).toEqual(['acme.example.com', 'short.example.com']);
      expect(availableDomains.value).not.toContain('onetimesecret.com');

      // And it is genuinely unselectable, not merely hidden.
      await setContext('onetimesecret.com');
      expect(currentContext.value.domain).not.toBe('onetimesecret.com');
    });

    it('keeps the canonical domain offerable on a link-pool host', async () => {
      // Discriminates the guard from the `displayDomain !== canonicalDomain`
      // heuristic it replaced: on a pool host those two also differ, but the
      // strategy is :canonical and none of the branded-host rules apply.
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'short.example.com',
        domain_strategy: 'canonical',
        link_domains: ['onetimesecret.com', 'short.example.com'],
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['onetimesecret.com', 'short.example.com']);
    });

    // ------------------------------------------------------------------------
    // Host normalization
    //
    // link_domains comes out of the server's PARSED canonical set (lowercased,
    // port-stripped) while canonical_domain / site_host are the configured
    // strings verbatim -- and site.host legally carries a port. Comparing the
    // two families raw made `linkDomains.includes(canonicalDomain)` fail on
    // every port-bearing canonical host, which is the single test deciding
    // whether canonical counts as a pool member at all.
    // ------------------------------------------------------------------------
    it('treats a port-bearing canonical host as the pool member it is', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com:3000',
        canonical_domain: 'onetimesecret.com:3000',
        display_domain: 'onetimesecret.com:3000',
        link_domains: ['onetimesecret.com', 'short.example.com'],
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['onetimesecret.com', 'short.example.com']);
      // Canonical is preferred (it IS a member) and reports itself as such.
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });

    it('accepts a raw host in setContext and normalizes it', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        link_domains: ['onetimesecret.com', 'short.example.com'],
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      await setContext('Short.Example.COM:8443');
      expect(currentContext.value.domain).toBe('short.example.com');
    });
  });

  describe('permissions API data source', () => {
    it('calls fetchAllPermissions, not domainsStore.fetchList', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      useDomainContext();

      await waitForInit();

      expect(mockFetchAllPermissions).toHaveBeenCalled();
    });

    it('extracts domains for the current org extid from the bulk response', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Response has two orgs; composable should extract domains for the current one
      mockFetchAllPermissions.mockResolvedValue(
        buildMultiOrgPermissionsResponse([
          { extid: 'org-ext-test-123', domains: ['my-domain.example.com'] },
          { extid: 'org-ext-other', domains: ['other-domain.example.com'] },
        ])
      );

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains } = useDomainContext();

      await waitForInit();

      // Should only contain domains from the matching org + canonical
      expect(availableDomains.value).toContain('my-domain.example.com');
      expect(availableDomains.value).toContain('onetimesecret.com');
      expect(availableDomains.value).not.toContain('other-domain.example.com');
    });

    it('member-role user without custom_domains entitlement still gets domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Member role, no entitlements -- permissions API still returns domain info
      mockFetchAllPermissions.mockResolvedValue(
        buildPermissionsResponse('org-ext-test-123', ['shared.example.com', 'team.example.com'], {
          role: 'member',
          entitlements: [],
        })
      );

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains, currentContext, hasMultipleContexts } = useDomainContext();

      await waitForInit();

      // Domains should populate regardless of entitlements
      expect(availableDomains.value).toContain('shared.example.com');
      expect(availableDomains.value).toContain('team.example.com');
      expect(hasMultipleContexts.value).toBe(true);
      expect(currentContext.value.domain).toBe('shared.example.com');
    });
  });

  describe('availableDomains', () => {
    it('includes custom domains and canonical domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual([
        'acme.example.com',
        'widgets.example.com',
        'onetimesecret.com',
      ]);
    });

    it('does not duplicate canonical domain if it is in custom_domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['onetimesecret.com', 'acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains } = useDomainContext();

      await waitForInit();

      expect(availableDomains.value).toEqual(['onetimesecret.com', 'acme.example.com']);
    });
  });

  describe('currentContext computed properties', () => {
    it('correctly identifies canonical domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      // Start with custom domain
      expect(currentContext.value.isCanonical).toBe(false);
      expect(currentContext.value.displayName).toBe('acme.example.com');

      // Switch to canonical
      setContext('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expect(currentContext.value.displayName).toBe('onetimesecret.com');
    });

    it('sets displayName to domain name for canonical domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.displayName).toBe('onetimesecret.com');
    });

    it('sets displayName to domain for custom domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.displayName).toBe('acme.example.com');
    });
  });

  describe('setContext', () => {
    it('updates currentDomain when valid domain is provided', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      setContext('widgets.example.com');

      expect(currentContext.value.domain).toBe('widgets.example.com');
    });

    it('saves domain to sessionStorage', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { setContext } = useDomainContext();

      await waitForInit();

      setContext('acme.example.com');

      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');
    });

    it('ignores invalid domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      const initialDomain = currentContext.value.domain;

      setContext('invalid.example.com');

      expect(currentContext.value.domain).toBe(initialDomain);
      expect(mockSessionStorage.getItem('domainContext')).toBeNull();
    });

    it('can switch to canonical domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      setContext('onetimesecret.com');

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });
  });

  describe('resetContext', () => {
    it('resets to canonical domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext, resetContext } = useDomainContext();

      await waitForInit();

      // Start with custom domain
      await setContext('acme.example.com');
      expect(currentContext.value.domain).toBe('acme.example.com');

      // Reset
      await resetContext();
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });

    // The reset writes the default through BOTH halves of the preference
    // rather than clearing the local half. `sess['domain_context']` has no
    // clear endpoint, so a local-only reset left the server still naming the
    // old selection and selectBestDomain restored it on the next load.
    it('replaces domainContext in sessionStorage with the default domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { setContext, resetContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');

      await resetContext();
      expect(mockSessionStorage.getItem('domainContext')).toBe('onetimesecret.com');
    });

    it('falls back to the served host when there is no offerable pool', async () => {
      // On a branded host with no LINK_DOMAINS configured the pool is
      // canonical-only and canonical is dropped, so the pool fallback is ''.
      // Resetting to '' would be a half-reset: the endpoint rejects a blank
      // domain, so sess['domain_context'] would keep the old selection and
      // selectBestDomain would restore it. The served host is the value both
      // halves accept, and the one links anchor on from here regardless.
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'acme.example.com',
        domain_strategy: 'custom',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { setContext, resetContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');

      await resetContext();
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');
    });

    it('clears domainContext when not on a branded host and nothing is offerable', async () => {
      // No pool and no branded host to fall back to: '' is the honest answer,
      // and clearing is the only coherent write (a blank domain cannot be
      // synced, so storing it would make the two halves disagree).
      setupBootstrapStore({
        domains_enabled: true,
        site_host: '',
        canonical_domain: '',
        display_domain: '',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { setContext, resetContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');

      await resetContext();
      expect(mockSessionStorage.getItem('domainContext')).toBeNull();
    });
  });

  describe('isContextActive computed', () => {
    it('returns false when domains_enabled is false', async () => {
      setupBootstrapStore({
        domains_enabled: false,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { isContextActive } = useDomainContext();

      expect(isContextActive.value).toBe(false);
    });

    it('returns true when domains_enabled even with empty custom_domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { isContextActive } = useDomainContext();

      expect(isContextActive.value).toBe(true);
    });

    it('returns true when domains_enabled even with undefined custom_domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { isContextActive } = useDomainContext();

      expect(isContextActive.value).toBe(true);
    });

    it('returns true when domains enabled and custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { isContextActive } = useDomainContext();

      expect(isContextActive.value).toBe(true);
    });
  });

  describe('hasMultipleContexts computed', () => {
    it('returns false when only canonical domain exists', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { hasMultipleContexts } = useDomainContext();

      await waitForInit();

      expect(hasMultipleContexts.value).toBe(false);
    });

    it('returns true when custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { hasMultipleContexts } = useDomainContext();

      await waitForInit();

      expect(hasMultipleContexts.value).toBe(true);
    });

    it('returns true when multiple custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { hasMultipleContexts } = useDomainContext();

      await waitForInit();

      expect(hasMultipleContexts.value).toBe(true);
    });
  });

  describe('edge cases', () => {
    it('handles empty canonical domain gracefully', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: '',
        display_domain: '',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('acme.example.com');
    });

    it('handles all missing configuration gracefully', async () => {
      setupBootstrapStore({
        domains_enabled: false,
        site_host: '',
        display_domain: '',
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, isContextActive } = useDomainContext();

      expect(currentContext.value.domain).toBe('');
      expect(isContextActive.value).toBe(false);
    });
  });

  describe('organization change handling', () => {
    it('refreshes domain list when organization changes', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Start with domains for org 1
      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-1',
        extid: 'org-ext-1',
      };
      setMockDomains('org-ext-1', ['org1-domain.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('org1-domain.example.com');
      expect(mockFetchAllPermissions).toHaveBeenCalled();
    });

    it('re-extracts domains for new org on refreshDomains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Start with org 1
      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-1',
        extid: 'org-ext-1',
      };
      setMockDomains('org-ext-1', ['org1-domain.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains, refreshDomains } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('org1-domain.example.com');

      // Switch to org 2: update both objid and extid, provide new response
      mockFetchAllPermissions.mockResolvedValue(
        buildMultiOrgPermissionsResponse([
          { extid: 'org-ext-1', domains: ['org1-domain.example.com'] },
          { extid: 'org-ext-2', domains: ['org2-domain.example.com', 'org2-other.example.com'] },
        ])
      );
      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-2',
        extid: 'org-ext-2',
      };

      // Simulate what the watcher does: call refreshDomains for the new org
      const result = await refreshDomains();
      expect(result).toBe(true);

      // Domains should now reflect org 2 (extracted by extid match)
      expect(availableDomains.value).toContain('org2-domain.example.com');
      expect(availableDomains.value).toContain('org2-other.example.com');
      expect(availableDomains.value).not.toContain('org1-domain.example.com');
    });

    it('resets to preferred domain when current selection is invalid for new org', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Set up for org 1
      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-1',
        extid: 'org-ext-1',
      };
      setMockDomains('org-ext-1', ['org1-domain.example.com', 'shared-domain.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContext } = useDomainContext();

      await waitForInit();

      // Select org1-specific domain
      setContext('org1-domain.example.com');
      expect(currentContext.value.domain).toBe('org1-domain.example.com');

      // Simulate org switch - org2 has different domains
      mockFetchAllPermissions.mockResolvedValue(
        buildPermissionsResponse('org-ext-2', ['org2-domain.example.com'])
      );
      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-2',
        extid: 'org-ext-2',
      };

      // Wait for watcher to fire
      await nextTick();
      await new Promise((r) => setTimeout(r, 50));

      expect(mockFetchAllPermissions).toHaveBeenCalled();
    });
  });

  // A registered domain that is not served yet (CustomDomain#served_as_tenant?:
  // pending ownership verification) is not offered for links: secret creation
  // refuses it as a share_domain. It stays registered, so extid lookups and
  // the registered count still see it.
  describe('domains that are not served', () => {
    function setMockServedDomains(served: string[], unserved: string[]) {
      mockFetchAllPermissions.mockResolvedValue(
        buildPermissionsResponse('org-ext-test-123', [...served, ...unserved], { unserved })
      );
    }

    it('leaves an unserved domain out of availableDomains but keeps its extid', async () => {
      setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
      setMockServedDomains(['acme.example.com'], ['pending.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { availableDomains, getExtidByDomain, getDomainByExtid, registeredDomainCount } =
        useDomainContext();
      await waitForInit();

      expect(availableDomains.value).toEqual(['acme.example.com', 'onetimesecret.com']);
      expect(getExtidByDomain('pending.example.com')).toBe('cd_pending_example_com');
      expect(getDomainByExtid('cd_pending_example_com')).toBe('pending.example.com');
      expect(registeredDomainCount.value).toBe(2);
    });

    it('does not start on an unserved domain the server context names', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        domain_context: 'pending.example.com',
      });
      setMockServedDomains([], ['pending.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();
      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
    });

    it('setContextByExtid does not move the context to an unserved domain', async () => {
      setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
      setMockServedDomains(['acme.example.com'], ['pending.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContextByExtid } = useDomainContext();
      await waitForInit();
      expect(currentContext.value.domain).toBe('acme.example.com');

      await setContextByExtid('cd_pending_example_com');

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(mockSessionStorage.getItem('domainContext')).not.toBe('pending.example.com');
    });

    it('setContextByExtid still moves the context to a served domain', async () => {
      setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
      setMockServedDomains(['acme.example.com', 'widgets.example.com'], ['pending.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, setContextByExtid } = useDomainContext();
      await waitForInit();

      await setContextByExtid('cd_widgets_example_com');

      expect(currentContext.value.domain).toBe('widgets.example.com');
    });

    // `served` is a snapshot. A verification check changes it on the server
    // without touching the snapshot, so the check's caller re-reads it through
    // refreshDomains, which also settles the selection against the result.
    describe('refreshDomains after a verification check', () => {
      it('retries a failed verification refresh once without changing the selected domain', async () => {
        setupBootstrapStore({});
        setMockServedDomains(['acme.example.com'], ['pending.example.com']);
        const { useDomainContext } = await import('@/shared/composables/useDomainContext');
        const { initialized, refreshDomains, availableDomains, currentContext } = useDomainContext();
        await initialized;

        vi.useFakeTimers();
        try {
          mockFetchAllPermissions.mockClear().mockResolvedValueOnce(null);
          await expect(refreshDomains({ retryOnce: true })).resolves.toBe(false);
          expect(availableDomains.value).not.toContain('pending.example.com');

          setMockServedDomains(['acme.example.com', 'pending.example.com'], []);
          await vi.advanceTimersByTimeAsync(10_000);
          expect(availableDomains.value).toContain('pending.example.com');
          expect(currentContext.value.domain).toBe('acme.example.com');
          expect(mockFetchAllPermissions.mock.calls).toEqual([[], [{ passive: true }]]);
        } finally {
          vi.useRealTimers();
        }
      });

      it.each(['outage', 'newer read', 'workspace switch', 'account change', 'sign out'])(
        'limits the verification retry (%s)',
        async (scenario) => {
          const { bootstrapStore } = setupBootstrapStore({});
          setMockServedDomains(['acme.example.com'], []);
          const { useDomainContext } = await import('@/shared/composables/useDomainContext');
          const { initialized, refreshDomains, availableDomains } = useDomainContext();
          await initialized;

          vi.useFakeTimers();
          try {
            mockFetchAllPermissions.mockResolvedValue(null);
            await refreshDomains({ retryOnce: true });
            if (scenario === 'newer read') {
              setMockServedDomains(['new.example.com'], []);
              await refreshDomains();
            }
            if (scenario === 'workspace switch') {
              mockOrganizationStoreState.currentOrganization = { objid: 'other', extid: 'org-2' };
            }
            if (scenario === 'account change') bootstrapStore.custid = 'other';
            if (scenario === 'sign out') bootstrapStore.authStatus = 'anonymous';
            mockFetchAllPermissions.mockClear();

            await vi.advanceTimersByTimeAsync(60_000);
            if (scenario === 'outage') {
              expect(mockFetchAllPermissions.mock.calls).toEqual([[{ passive: true }]]);
              expect(availableDomains.value).toContain('acme.example.com');
            } else {
              expect(mockFetchAllPermissions).not.toHaveBeenCalled();
            }
          } finally {
            vi.useRealTimers();
          }
        }
      );

      it.each(['before', 'during'])(
        'keeps the selection when a reload notice appears %s the retry',
        async (timing) => {
          setupBootstrapStore({});
          setMockServedDomains(['acme.example.com'], []);
          const { useDomainContext } = await import('@/shared/composables/useDomainContext');
          const { initialized, refreshDomains, currentContext } = useDomainContext();
          await initialized;

          vi.useFakeTimers();
          try {
            mockFetchAllPermissions.mockResolvedValueOnce(null);
            await refreshDomains({ retryOnce: true });
            let finish!: (response: BulkPermissionsResponse) => void;
            mockFetchAllPermissions.mockClear().mockReturnValueOnce(
              new Promise<BulkPermissionsResponse>((resolve) => { finish = resolve; })
            );

            if (timing === 'before') useAuthStore().staleSession = true;
            await vi.advanceTimersByTimeAsync(10_000);
            expect(mockFetchAllPermissions).toHaveBeenCalledTimes(timing === 'before' ? 0 : 1);
            if (timing === 'during') useAuthStore().staleSession = true;
            finish(emptyResponse);
            await vi.advanceTimersByTimeAsync(0);
            expect(currentContext.value.domain).toBe('acme.example.com');
          } finally {
            vi.useRealTimers();
          }
        }
      );

      it('offers a domain once the snapshot reports it served, and keeps the selection', async () => {
        setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
        setMockServedDomains(['acme.example.com'], ['pending.example.com']);

        const { useDomainContext } = await import('@/shared/composables/useDomainContext');
        const { availableDomains, currentContext, refreshDomains, setContext } =
          useDomainContext();
        await waitForInit();
        expect(availableDomains.value).not.toContain('pending.example.com');

        // The check verified it.
        setMockServedDomains(['acme.example.com', 'pending.example.com'], []);
        await expect(refreshDomains()).resolves.toBe(true);

        expect(availableDomains.value).toEqual([
          'acme.example.com',
          'pending.example.com',
          'onetimesecret.com',
        ]);
        // A selection the new snapshot still offers is not moved.
        expect(currentContext.value.domain).toBe('acme.example.com');
        await setContext('pending.example.com');
        expect(currentContext.value.domain).toBe('pending.example.com');
      });

      it('moves the selection off a domain the snapshot no longer serves', async () => {
        setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
        setMockServedDomains(['acme.example.com', 'widgets.example.com'], []);

        const { useDomainContext } = await import('@/shared/composables/useDomainContext');
        const { availableDomains, currentContext, refreshDomains, setContext } =
          useDomainContext();
        await waitForInit();
        await setContext('widgets.example.com');
        expect(currentContext.value.domain).toBe('widgets.example.com');

        // The check demoted it (served -> false).
        setMockServedDomains(['acme.example.com'], ['widgets.example.com']);
        await expect(refreshDomains()).resolves.toBe(true);

        expect(availableDomains.value).not.toContain('widgets.example.com');
        expect(currentContext.value.domain).toBe('acme.example.com');
      });

      it('keeps the snapshot and the selection when the fetch does not land', async () => {
        setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
        setMockServedDomains(['acme.example.com', 'widgets.example.com'], []);

        const { useDomainContext } = await import('@/shared/composables/useDomainContext');
        const { availableDomains, currentContext, refreshDomains, setContext } =
          useDomainContext();
        await waitForInit();
        await setContext('widgets.example.com');

        // useResourcePermissions resolves null when its request failed.
        mockFetchAllPermissions.mockResolvedValueOnce(null);
        await expect(refreshDomains()).resolves.toBe(false);
        mockFetchAllPermissions.mockRejectedValueOnce(new Error('network'));
        await expect(refreshDomains()).resolves.toBe(false);

        expect(availableDomains.value).toContain('widgets.example.com');
        expect(currentContext.value.domain).toBe('widgets.example.com');
      });

      // RISK-2026-09-19-04: the verify page's status poll re-reads the
      // snapshot on a timer. That read must not count as session activity;
      // every other caller asks on a person's behalf.
      it('declares the permissions read passive only for a caller that says so', async () => {
        setupBootstrapStore({ domains_enabled: true, site_host: 'onetimesecret.com' });
        setMockServedDomains(['acme.example.com'], []);

        const { useDomainContext } = await import('@/shared/composables/useDomainContext');
        const { refreshDomains } = useDomainContext();
        await waitForInit();
        mockFetchAllPermissions.mockClear();

        await expect(refreshDomains({ passive: true })).resolves.toBe(true);
        await expect(refreshDomains()).resolves.toBe(true);
        await expect(refreshDomains({ passive: false })).resolves.toBe(true);

        expect(mockFetchAllPermissions.mock.calls).toEqual([[{ passive: true }], [], []]);
      });
    });
  });

  describe('extid lookups with permissions data', () => {
    it('getExtidByDomain resolves using permissions-sourced data', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { getExtidByDomain } = useDomainContext();

      await waitForInit();

      expect(getExtidByDomain('acme.example.com')).toBe('cd_acme_example_com');
      expect(getExtidByDomain('widgets.example.com')).toBe('cd_widgets_example_com');
      expect(getExtidByDomain('nonexistent.example.com')).toBeUndefined();
    });

    it('getDomainByExtid resolves using permissions-sourced data', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { getDomainByExtid } = useDomainContext();

      await waitForInit();

      expect(getDomainByExtid('cd_acme_example_com')).toBe('acme.example.com');
      expect(getDomainByExtid('cd_widgets_example_com')).toBe('widgets.example.com');
      expect(getDomainByExtid('cd_nonexistent')).toBeUndefined();
    });

    it('currentContext.extid is set for custom domain from permissions data', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.extid).toBe('cd_acme_example_com');
    });
  });

  describe('race condition protection', () => {
    it('tracks request IDs to handle superseded fetches', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-1',
        extid: 'org-ext-1',
      };
      setMockDomains('org-ext-1', ['initial-domain.example.com']);

      // Track fetch calls with deferred promises
      let fetchCallCount = 0;
      type DeferredFetch = {
        resolve: (v: BulkPermissionsResponse | null) => void;
        promise: Promise<BulkPermissionsResponse | null>;
      };
      const fetchPromises: DeferredFetch[] = [];

      mockFetchAllPermissions.mockImplementation(() => {
        fetchCallCount++;
        let resolveRef: (v: BulkPermissionsResponse | null) => void;
        const promise = new Promise<BulkPermissionsResponse | null>((resolve) => {
          resolveRef = resolve;
        });
        fetchPromises.push({ resolve: resolveRef!, promise });
        return promise;
      });

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { refreshDomains } = useDomainContext();

      // Wait for initialization watcher to trigger
      await nextTick();
      await new Promise((r) => setTimeout(r, 10));

      // Reset mock to track only our explicit calls
      fetchCallCount = 0;
      fetchPromises.length = 0;

      // Start first fetch
      const fetch1Promise = refreshDomains();
      await nextTick();

      // Start second fetch before first completes (rapid org switch simulation)
      const fetch2Promise = refreshDomains();
      await nextTick();

      expect(fetchCallCount).toBe(2);

      const response = buildPermissionsResponse('org-ext-1', ['initial-domain.example.com']);

      // Complete both fetches
      fetchPromises[0]?.resolve(response);
      fetchPromises[1]?.resolve(response);

      const [result1, result2] = await Promise.all([fetch1Promise, fetch2Promise]);

      // First request should return false (superseded/aborted)
      // Second request should return true (current)
      expect(result1).toBe(false);
      expect(result2).toBe(true);
    });

    it('returns false when no organization is set', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // No organization set
      mockOrganizationStoreState.currentOrganization = null;

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { refreshDomains } = useDomainContext();

      await nextTick();
      await new Promise((r) => setTimeout(r, 10));

      const result = await refreshDomains();

      // Should return false when no org is set (guard clause)
      expect(result).toBe(false);
    });

    it('handles fetch errors gracefully', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      mockOrganizationStoreState.currentOrganization = {
        objid: 'org-1',
        extid: 'org-ext-1',
      };
      setMockDomains('org-ext-1', ['test-domain.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { refreshDomains, isLoadingDomains } = useDomainContext();

      await waitForInit();

      // Now make fetch fail
      mockFetchAllPermissions.mockRejectedValue(new Error('Network error'));

      const result = await refreshDomains();

      // Should return false on error
      expect(result).toBe(false);
      // Loading should be cleared after error
      expect(isLoadingDomains.value).toBe(false);
    });
  });

  describe('getPreferredDomain behavior', () => {
    it('prefers custom domain over canonical when custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(currentContext.value.isCanonical).toBe(false);
    });

    it('falls back to canonical when no custom domains available', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext, availableDomains } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expect(availableDomains.value).toContain('onetimesecret.com');
    });

    it('prefers first custom domain when multiple custom domains exist', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['zebra.example.com', 'alpha.example.com', 'beta.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      // Should select first in array order, not alphabetical
      expect(currentContext.value.domain).toBe('zebra.example.com');
    });

    it('handles array with only canonical domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['onetimesecret.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
    });

    it('skips canonical in the list when selecting preferred domain', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['onetimesecret.com', 'custom.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('custom.example.com');
      expect(currentContext.value.isCanonical).toBe(false);
    });

    it('returns empty string when no domains available and no canonical', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: '',
        display_domain: '',
      });

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('');
    });
  });

  describe('setContext backend sync behavior', () => {
    let mockApiPost: ReturnType<typeof vi.fn>;
    let mockApi: { post: ReturnType<typeof vi.fn> };

    beforeEach(() => {
      mockApiPost = vi.fn().mockResolvedValue({ data: {} });
      mockApi = { post: mockApiPost };
    });

    async function importWithMockApi() {
      const vue = await import('vue');
      const originalInject = vue.inject;
      vi.spyOn(vue, 'inject').mockImplementation((key: any, ...args: any[]) => {
        if (key === 'api') return mockApi;
        return (originalInject as any)(key, ...args);
      });

      const mod = await import('@/shared/composables/useDomainContext');
      return mod;
    }

    describe('overlapping domain changes', () => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      const custom = 'custom.example.com';

      async function startSlowSave(delay: 'write' | 'reply' | 'failure' = 'write') {
        const { bootstrapStore } = setupBootstrapStore({
          site_host: primary,
          link_domains: [primary, alternate],
          custom_domains: [custom],
          domain_context: primary,
        });
        bootstrapStore.custid = 'first';
        setMockDomains('org-ext-test-123', [custom]);
        const { useDomainContext, __resetDomainContextForTesting } = await importWithMockApi();
        const picker = useDomainContext();
        await picker.initialized;

        let release!: () => void;
        const slow = new Promise<void>((resolve) => { release = resolve; });
        let saved = primary;
        mockApiPost.mockImplementation(async (_path: string, { domain }: { domain: string }) => {
          if (domain === alternate && delay !== 'reply') {
            await slow;
            if (delay === 'failure') throw new Error('Network Error');
          }
          saved = domain;
          if (domain === alternate && delay === 'reply') await slow;
        });
        const first = picker.setContext(alternate);
        return {
          picker, first, release, bootstrapStore, useDomainContext,
          setSaved(domain: string) { saved = domain; },
          async reload() {
            __resetDomainContextForTesting();
            bootstrapStore.domain_context = saved;
            const reloaded = useDomainContext();
            await reloaded.initialized;
            return reloaded.currentContext.value.domain;
          },
        };
      }

      it('uses the last choice immediately and after a reload when the first write is slow', async () => {
        const { picker, first, release, reload } = await startSlowSave();
        const last = picker.setContext(primary);
        expect(picker.currentContext.value.domain).toBe(primary);
        expect(mockSessionStorage.getItem('domainContext')).toBe(primary);

        release();
        await Promise.all([first, last]);
        expect(await reload()).toBe(primary);
      });

      it('saves only the latest waiting choice across pickers and resets', async () => {
        const { picker, first, release, reload, useDomainContext } = await startSlowSave();
        const reset = picker.resetContext();
        const last = useDomainContext().setContext(custom);
        expect.soft(mockApiPost).toHaveBeenCalledTimes(1);

        release();
        await Promise.all([first, reset, last]);
        expect(mockApiPost.mock.calls.map(([, body]) => body.domain)).toEqual([alternate, custom]);
        expect(await reload()).toBe(custom);
      });

      it('respects a domain the server selected while a save was waiting', async () => {
        const added = 'new.example.com';
        const { picker, first, release, setSaved, reload } = await startSlowSave('reply');
        const pending = picker.setContext(primary);

        // A served domain added after bootstrap also changes the server preference.
        setSaved(added);
        setMockDomains('org-ext-test-123', [custom, added]);
        const { finish: afterAdd } = picker.beginDomainAddition();
        await afterAdd(added);
        expect(picker.currentContext.value.domain).toBe(added);

        release();
        await Promise.all([first, pending]);
        expect.soft(mockApiPost).toHaveBeenCalledTimes(1);
        expect(await reload()).toBe(added);
      });

      it('waits for an add response even when the earlier save replies first', async () => {
        const added = 'new.example.com';
        const { picker, first, release, setSaved, reload } = await startSlowSave('reply');
        const pending = picker.setContext(primary);
        const { finish: afterAdd } = picker.beginDomainAddition();
        setSaved(added);
        setMockDomains('org-ext-test-123', [custom, added]);

        release();
        await first;
        expect.soft(mockApiPost).toHaveBeenCalledTimes(1);
        await afterAdd(added);
        await pending;
        expect(picker.currentContext.value.domain).toBe(added);
        expect(await reload()).toBe(added);
      });

      it('refreshes without cancelling the waiting choice when the server selected nothing', async () => {
        const { picker, first, release, reload } = await startSlowSave('reply');
        const last = picker.setContext(primary);
        const { finish: afterAdd } = picker.beginDomainAddition();
        setMockDomains('org-ext-test-123', [custom, 'new.example.com']);
        await afterAdd(null);
        expect(picker.registeredDomainCount.value).toBe(2);

        release();
        await Promise.all([first, last]);
        expect(await reload()).toBe(primary);
      });

      it.each(['failure', 'timeout'])('resumes the queued choice after an add %s', async (reason) => {
        const { picker, first, release, reload } = await startSlowSave('reply');
        const pending = picker.setContext(primary);
        vi.useFakeTimers();
        try {
          const addition = picker.beginDomainAddition();
          release();
          await first;
          expect(mockApiPost).toHaveBeenCalledTimes(1);
          if (reason === 'timeout') await vi.advanceTimersByTimeAsync(10_000);
          else addition.cancel();
          await pending;
          expect(await reload()).toBe(primary);
        } finally {
          vi.useRealTimers();
        }
      });

      it('keeps the later selection when an earlier add response arrives late', async () => {
        setupBootstrapStore({ site_host: primary, link_domains: [primary, alternate] });
        const { useDomainContext } = await importWithMockApi();
        const picker = useDomainContext();
        await picker.initialized;

        let finishAdd!: (domain: string) => void;
        const adding = new Promise<string>((resolve) => { finishAdd = resolve; })
          .then(picker.beginDomainAddition().finish);
        const first = picker.setContext(alternate);
        const last = picker.setContext(primary);
        expect(mockApiPost).not.toHaveBeenCalled();

        setMockDomains('org-ext-test-123', [custom]);
        finishAdd(custom);
        await adding;
        expect(picker.availableDomains.value).toContain(custom);
        expect.soft(picker.currentContext.value.domain).toBe(primary);

        await Promise.all([first, last]);
        expect(mockApiPost.mock.calls.map(([, body]) => body.domain)).toEqual([primary]);
      });

      it('keeps a new choice made while refreshing the added domain', async () => {
        const { picker, first, release, reload } = await startSlowSave('reply');
        setMockDomains('org-ext-test-123', [custom, 'added.example.com']);
        const { finish: afterAdd } = picker.beginDomainAddition();
        const refreshing = afterAdd('added.example.com');
        const last = picker.setContext(custom);
        await refreshing;
        expect(picker.currentContext.value.domain).toBe(custom);

        release();
        await Promise.all([first, last]);
        expect(await reload()).toBe(custom);
      });

      it('keeps an explicit save when the route echoes the same selection', async () => {
        const { picker, first, release, reload } = await startSlowSave();
        const last = picker.setContext(custom);
        await picker.setContextByExtid('cd_custom_example_com');

        release();
        await Promise.all([first, last]);
        expect(await reload()).toBe(custom);
      });

      it('sends the latest waiting choice when a stalled request times out', async () => {
        setupBootstrapStore({ site_host: primary, link_domains: [primary, alternate] });
        const { useDomainContext } = await importWithMockApi();
        const picker = useDomainContext();
        await picker.initialized;
        const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
        vi.useFakeTimers();
        try {
          mockApiPost.mockImplementationOnce((_path, _body, config) =>
            new Promise((_, reject) => {
              if (config?.timeout > 0) setTimeout(() => reject(new Error('Timeout')), config.timeout);
            })
          );
          const first = picker.setContext(alternate);
          const last = picker.setContext(primary);
          expect(mockApiPost).toHaveBeenCalledTimes(1);

          await vi.advanceTimersByTimeAsync(10_000);
          expect(mockApiPost).toHaveBeenCalledTimes(2);
          await Promise.all([first, last]);
          expect(mockApiPost.mock.calls[1][1].domain).toBe(primary);
        } finally {
          vi.useRealTimers();
          warn.mockRestore();
        }
      });

      it('still saves the waiting choice if the earlier request fails', async () => {
        const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
        try {
          const { picker, first, release, reload } = await startSlowSave('failure');
          const last = picker.setContext(custom);
          expect.soft(mockApiPost).toHaveBeenCalledTimes(1);

          release();
          await Promise.all([first, last]);
          expect(await reload()).toBe(custom);
        } finally {
          warn.mockRestore();
        }
      });

      it.each(['account change', 'stale session', 'unverified session'])(
        'does not send a waiting choice after a change in authority (%s)',
        async (reason) => {
          const { picker, first, release, bootstrapStore } = await startSlowSave();
          const last = picker.setContext(custom);
          if (reason === 'account change') bootstrapStore.custid = 'second';
          if (reason === 'stale session') useAuthStore().staleSession = true;
          if (reason === 'unverified session') bootstrapStore.authStatus = 'unavailable';

          release();
          await Promise.all([first, last]);
          expect(mockApiPost).toHaveBeenCalledTimes(1);
        }
      );
    });

    it('keeps the last choice made before the first permissions response', async () => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      setupBootstrapStore({ link_domains: [primary, alternate], domain_context: primary });
      let finish!: (response: BulkPermissionsResponse) => void;
      mockFetchAllPermissions.mockReturnValueOnce(
        new Promise<BulkPermissionsResponse>((resolve) => {
          finish = resolve;
        })
      );
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized, setContext } = useDomainContext();

      await setContext(alternate);
      finish(buildPermissionsResponse('org-ext-test-123', ['custom.example.com']));
      await initialized;

      expect(currentContext.value.domain).toBe(alternate);
      expect(mockSessionStorage.getItem('domainContext')).toBe(alternate);
      expect(mockApiPost).toHaveBeenCalledTimes(1);
    });

    it.each(['server', 'tab'])('uses the %s pool preference before the first permissions reply', async (source) => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      setupBootstrapStore({
        link_domains: [primary, alternate],
        domain_context: source === 'server' ? 'ALTERNATE.example.com:443' : null,
      });
      const previous = source === 'server' ? primary : alternate;
      mockSessionStorage.setItem('domainContext', previous);
      setMockDomains('org-ext-test-123', ['custom.example.com']);
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized } = useDomainContext();

      expect.soft(currentContext.value.domain).toBe(alternate);
      expect(mockSessionStorage.getItem('domainContext')).toBe(previous);
      await initialized;
      expect(currentContext.value.domain).toBe(alternate);
      expect(mockSessionStorage.getItem('domainContext')).toBe(alternate);
      expect(mockApiPost).not.toHaveBeenCalled();
    });

    it('waits for a saved custom domain without reviving an older pool choice', async () => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      const custom = 'custom.example.com';
      setupBootstrapStore({ link_domains: [primary, alternate], domain_context: custom });
      mockSessionStorage.setItem('domainContext', alternate);
      setMockDomains('org-ext-test-123', [custom]);
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized } = useDomainContext();

      expect(currentContext.value.domain).toBe(primary);
      await initialized;
      expect(currentContext.value.domain).toBe(custom);
      expect(mockApiPost).not.toHaveBeenCalled();
    });

    it('uses the saved custom domain even when the tab cannot cache it', async () => {
      const custom = 'custom.example.com';
      const older = 'older.example.com';
      setupBootstrapStore({ domain_context: custom, custom_domains: [older, custom] });
      mockSessionStorage.setItem('domainContext', older);
      setMockDomains('org-ext-test-123', [older, custom]);
      const write = vi.spyOn(mockSessionStorage, 'setItem').mockImplementation(() => {
        throw new DOMException('Storage full', 'QuotaExceededError');
      });
      try {
        const { useDomainContext } = await importWithMockApi();
        const { currentContext, initialized } = useDomainContext();
        await initialized;

        expect(currentContext.value.domain).toBe(custom);
        expect(mockSessionStorage.getItem('domainContext')).toBe(older);
        expect(mockApiPost).not.toHaveBeenCalled();
      } finally {
        write.mockRestore();
      }
    });

    it('still saves a new link domain to the server when tab storage is full', async () => {
      const custom = 'custom.example.com';
      setupBootstrapStore({ domain_context: 'onetimesecret.com', custom_domains: [custom] });
      setMockDomains('org-ext-test-123', [custom]);
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized, setContext } = useDomainContext();
      await initialized;

      const write = vi.spyOn(mockSessionStorage, 'setItem').mockImplementation(() => {
        throw new DOMException('Storage full', 'QuotaExceededError');
      });
      try {
        await setContext(custom);
        expect(currentContext.value.domain).toBe(custom);
        expect(mockApiPost).toHaveBeenCalledWith(
          '/api/account/update-domain-context',
          { domain: custom },
          { timeout: 10_000 }
        );
      } finally {
        write.mockRestore();
      }
    });

    it('can select a domain added since page load when tab storage cannot be cleared', async () => {
      const custom = 'new.example.com';
      setupBootstrapStore({ custom_domains: [] });
      setMockDomains('org-ext-test-123', []);
      const { useDomainContext } = await importWithMockApi();
      const picker = useDomainContext();
      await picker.initialized;

      setMockDomains('org-ext-test-123', [custom]);
      await picker.refreshDomains();
      const clear = vi.spyOn(mockSessionStorage, 'removeItem').mockImplementation(() => {
        throw new DOMException('Storage blocked', 'SecurityError');
      });
      try {
        await picker.setContext(custom, true);
        expect(picker.currentContext.value.domain).toBe(custom);
        expect(mockApiPost).not.toHaveBeenCalled();
      } finally {
        clear.mockRestore();
      }
    });

    it('still loads workspace domains when the tab preference cannot be read', async () => {
      setupBootstrapStore({});
      setMockDomains('org-ext-test-123', ['custom.example.com']);
      const read = vi.spyOn(mockSessionStorage, 'getItem').mockImplementation(() => {
        throw new Error('Storage unavailable');
      });
      try {
        const { useDomainContext } = await importWithMockApi();
        const { currentContext, initialized } = useDomainContext();
        await initialized;
        expect(currentContext.value.domain).toBe('custom.example.com');
      } finally {
        read.mockRestore();
      }
    });

    it('excludes a saved canonical domain on a branded host before permissions arrive', async () => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      setupBootstrapStore({
        canonical_domain: primary, link_domains: [primary, alternate], domain_context: primary,
        domain_strategy: 'custom', display_domain: 'branded.example.com',
      });
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized } = useDomainContext();

      expect(currentContext.value.domain).toBe(alternate);
      await initialized;
      expect(currentContext.value.domain).toBe(alternate);
    });

    it('keeps the chosen pool domain during and after an organization switch', async () => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      setupBootstrapStore({ link_domains: [primary, alternate], domain_context: primary });
      mockSessionStorage.setItem('domainContext', alternate);
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized, setContext, refreshDomains } = useDomainContext();
      await initialized;

      // The server preference still wins over old tab state on first load.
      expect(currentContext.value.domain).toBe(primary);
      await setContext(alternate);
      mockOrganizationStoreState.currentOrganization = { objid: 'org-2', extid: 'org-ext-2' };
      setMockDomains('org-ext-2', ['second.example.com']);
      const loading = refreshDomains();
      expect.soft(currentContext.value.domain).toBe(alternate);
      await expect(loading).resolves.toBe(true);
      expect(currentContext.value.domain).toBe(alternate);
      expect(mockSessionStorage.getItem('domainContext')).toBe(alternate);
      expect(mockApiPost).toHaveBeenCalledTimes(1);
    });

    it('uses the new account preference after an account change', async () => {
      const primary = 'primary.example.com';
      const alternate = 'alternate.example.com';
      const { bootstrapStore } = setupBootstrapStore({ link_domains: [primary, alternate] });
      bootstrapStore.custid = 'first';
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized, setContext, refreshDomains } = useDomainContext();
      await initialized;
      await setContext(alternate);

      bootstrapStore.custid = 'second';
      bootstrapStore.domain_context = primary;
      mockOrganizationStoreState.currentOrganization = { objid: 'org-2', extid: 'org-ext-2' };
      setMockDomains('org-ext-2', []);
      await refreshDomains();
      expect(currentContext.value.domain).toBe(primary);
    });

    it('drops a workspace-only selection when switching to another workspace', async () => {
      const custom = 'custom.example.com';
      setupBootstrapStore({ custom_domains: [custom] });
      setMockDomains('org-ext-test-123', [custom]);
      const { useDomainContext } = await importWithMockApi();
      const { currentContext, initialized, setContext, refreshDomains } = useDomainContext();
      await initialized;
      await setContext(custom);

      mockOrganizationStoreState.currentOrganization = { objid: 'org-2', extid: 'org-ext-2' };
      setMockDomains('org-ext-2', ['second.example.com']);
      const loading = refreshDomains();
      expect(currentContext.value.domain).toBe('onetimesecret.com');
      await loading;
      expect(currentContext.value.domain).toBe('second.example.com');
    });

    it('selecting a custom domain triggers POST to update-domain-context', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com', 'widgets.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');

      expect(mockApiPost).toHaveBeenCalledWith(
        '/api/account/update-domain-context',
        { domain: 'acme.example.com' },
        { timeout: 10_000 }
      );
    });

    it('selecting a custom domain stores value in sessionStorage', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');

      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');
    });

    // The POST is a protected action (ADR-046#authority-action-gating): after a
    // session replacement the cookie may belong to another account, so a
    // stale-session tab must not write domain context to it.
    it('stale-session mode changes the selection locally without the POST', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();
      mockApiPost.mockClear();
      useAuthStore().staleSession = true;

      await setContext('acme.example.com');

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(mockApiPost).not.toHaveBeenCalled();
    });

    it('an unverified session changes the selection locally without the POST', async () => {
      const { bootstrapStore } = setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();
      mockApiPost.mockClear();
      bootstrapStore.authStatus = 'unavailable';

      await setContext('acme.example.com');

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(mockApiPost).not.toHaveBeenCalled();
    });

    // Selecting canonical persists like any other pool member. It used to be
    // carved out on the reasoning that "absent sessionStorage IS canonical",
    // which held only while nothing else remembered a selection --
    // `sess['domain_context']` does, outlives sessionStorage, and has no clear
    // endpoint. selectBestDomain reads the server half first, so the carve-out
    // made switching back to canonical revert on the next reload.
    it('selecting canonical domain syncs to the backend', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      // Clear any calls from initialization
      mockApiPost.mockClear();

      await setContext('onetimesecret.com');

      expect(mockApiPost).toHaveBeenCalledWith(
        '/api/account/update-domain-context',
        { domain: 'onetimesecret.com' },
        { timeout: 10_000 }
      );
    });

    it('selecting canonical domain overwrites a stale sessionStorage domainContext', async () => {
      mockSessionStorage.setItem('domainContext', 'acme.example.com');

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      await setContext('onetimesecret.com');

      expect(mockSessionStorage.getItem('domainContext')).toBe('onetimesecret.com');
    });

    // Regression, the bug the carve-out caused: a stale server-side
    // domain_context must not survive an explicit switch back to canonical.
    it('switching back to canonical survives a reload driven by the server context', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        domain_context: 'acme.example.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();

      // The server preference wins on load...
      expect(currentContext.value.domain).toBe('acme.example.com');

      await setContext('onetimesecret.com');

      // ...and the switch back must be written through to the server, not just
      // dropped locally, or the next load restores 'acme.example.com'.
      expect(mockApiPost).toHaveBeenCalledWith(
        '/api/account/update-domain-context',
        { domain: 'onetimesecret.com' },
        { timeout: 10_000 }
      );
      expect(mockSessionStorage.getItem('domainContext')).toBe('onetimesecret.com');
    });

    // The branded-host reset used to land on '' and take persistDomainContext's
    // clearing tail: sessionStorage was dropped while sess['domain_context']
    // kept naming the old selection, and selectBestDomain -- which reads the
    // server half FIRST -- restored it on the next load. This is the DEFAULT
    // configuration, not an edge case: getOfferableLinkDomains drops the
    // canonical entry on a branded host, and with LINK_DOMAINS unset that is
    // the entire pool. '' cannot be synced (the endpoint rejects a blank
    // domain), so the reset lands on the served host instead -- which is where
    // determine_share_domain anchors links from here anyway.
    it('resetContext on a branded host writes the served host through both halves', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        display_domain: 'acme.example.com',
        domain_strategy: 'custom',
        custom_domains: ['acme.example.com', 'widgets.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { currentContext, setContext, resetContext } = useDomainContext();

      await waitForInit();

      await setContext('widgets.example.com');
      expect(currentContext.value.domain).toBe('widgets.example.com');
      mockApiPost.mockClear();

      await resetContext();

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');
      // The half that used to be left stale.
      expect(mockApiPost).toHaveBeenCalledWith(
        '/api/account/update-domain-context',
        { domain: 'acme.example.com' },
        { timeout: 10_000 }
      );
    });

    it('selecting canonical domain updates currentContext correctly', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();

      await setContext('onetimesecret.com');

      expect(currentContext.value.domain).toBe('onetimesecret.com');
      expect(currentContext.value.isCanonical).toBe(true);
      expect(currentContext.value.extid).toBeUndefined();
    });

    it('selecting canonical domain does not throw even if server would return 422', async () => {
      mockApiPost.mockRejectedValue({
        response: { status: 422, data: { message: 'Invalid domain' } },
      });

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      await expect(setContext('onetimesecret.com')).resolves.toBeUndefined();
    });

    it('skipBackendSync=true prevents POST even for custom domains', async () => {
      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      mockApiPost.mockClear();

      await setContext('acme.example.com', true);

      expect(mockApiPost).not.toHaveBeenCalled();
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');
    });

    // #4063: an operator link-pool entry has no CustomDomain row, so it is
    // never in custom_domains. Persistence is gated on custom_domains ∪
    // link_domains; without the union the selection was dropped on both sides
    // and the picker reset on every reload. The server admits it via
    // DomainStrategy.canonical_host? (update_domain_context.rb:97).
    it('selecting an operator link-pool domain stores it and triggers POST', async () => {
      const { bootstrapStore } = setupBootstrapStore({
        domains_enabled: true,
        site_host: 'ge-abcd123.eu.otshosted.com',
        canonical_domain: 'ge-abcd123.eu.otshosted.com',
        display_domain: 'ge-abcd123.eu.otshosted.com',
      });
      bootstrapStore.link_domains = ['a.example.com', 'b.example.com'];

      setMockDomains('org-ext-test-123', []);

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();

      mockApiPost.mockClear();

      await setContext('b.example.com');

      expect(currentContext.value.domain).toBe('b.example.com');
      expect(mockSessionStorage.getItem('domainContext')).toBe('b.example.com');
      expect(mockApiPost).toHaveBeenCalledWith('/api/account/update-domain-context', {
        domain: 'b.example.com',
      }, { timeout: 10_000 });

      // A sibling of a pool member is not a member: the server would reject it,
      // so nothing is persisted (setContext also rejects it as unavailable).
      mockApiPost.mockClear();
      await setContext('c.example.com');

      expect(mockApiPost).not.toHaveBeenCalled();
      expect(mockSessionStorage.getItem('domainContext')).toBe('b.example.com');
    });
  });

  describe('setContext error handling (sync failures)', () => {
    let mockApiPost: ReturnType<typeof vi.fn>;
    let mockApi: { post: ReturnType<typeof vi.fn> };

    beforeEach(() => {
      mockApiPost = vi.fn().mockResolvedValue({ data: {} });
      mockApi = { post: mockApiPost };
    });

    async function importWithMockApi() {
      const vue = await import('vue');
      const originalInject = vue.inject;
      vi.spyOn(vue, 'inject').mockImplementation((key: any, ...args: any[]) => {
        if (key === 'api') return mockApi;
        return (originalInject as any)(key, ...args);
      });
      return import('@/shared/composables/useDomainContext');
    }

    it('catches network errors from syncDomainContextToServer without throwing', async () => {
      mockApiPost.mockRejectedValue(new Error('Network Error'));

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});

      const { useDomainContext } = await importWithMockApi();
      const { setContext } = useDomainContext();

      await waitForInit();

      // Should not throw
      await expect(setContext('acme.example.com')).resolves.toBeUndefined();

      expect(warnSpy).toHaveBeenCalledWith('[useDomainContext] Failed to sync to server');

      warnSpy.mockRestore();
    });

    it('catches 422 responses gracefully and still updates local state', async () => {
      mockApiPost.mockRejectedValue({
        response: { status: 422, data: { message: 'Invalid domain' } },
      });

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com']);

      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();

      await setContext('acme.example.com');

      expect(currentContext.value.domain).toBe('acme.example.com');
      expect(mockSessionStorage.getItem('domainContext')).toBe('acme.example.com');

      warnSpy.mockRestore();
    });

    it('sync failure does not revert currentDomain', async () => {
      mockApiPost.mockRejectedValue(new Error('500 Internal Server Error'));

      setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
        custom_domains: ['acme.example.com', 'widgets.example.com'],
      });

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});

      const { useDomainContext } = await importWithMockApi();
      const { setContext, currentContext } = useDomainContext();

      await waitForInit();

      await setContext('widgets.example.com');

      expect(currentContext.value.domain).toBe('widgets.example.com');

      warnSpy.mockRestore();
    });
  });

  describe('ghost domain fallback', () => {
    it('falls back to preferred domain when serverDomainContext is not in available domains', async () => {
      const { bootstrapStore } = setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });

      // Server references a domain that was removed (ghost domain)
      bootstrapStore.domain_context = 'deleted-domain.example.com';

      setMockDomains('org-ext-test-123', ['acme.example.com', 'widgets.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      // Should skip the ghost domain and fall back to preferred (first custom)
      expect(currentContext.value.domain).not.toBe('deleted-domain.example.com');
      expect(currentContext.value.domain).toBe('acme.example.com');
    });

    it('falls back when both serverDomainContext and sessionStorage reference removed domain', async () => {
      mockSessionStorage.setItem('domainContext', 'removed-domain.example.com');

      const { bootstrapStore } = setupBootstrapStore({
        domains_enabled: true,
        site_host: 'onetimesecret.com',
        display_domain: 'onetimesecret.com',
      });
      bootstrapStore.domain_context = 'removed-domain.example.com';

      setMockDomains('org-ext-test-123', ['surviving.example.com']);

      const { useDomainContext } = await import('@/shared/composables/useDomainContext');
      const { currentContext } = useDomainContext();

      await waitForInit();

      expect(currentContext.value.domain).toBe('surviving.example.com');
      expect(currentContext.value.domain).not.toBe('removed-domain.example.com');
    });
  });
});

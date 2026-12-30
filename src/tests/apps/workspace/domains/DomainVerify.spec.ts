// src/tests/apps/workspace/domains/DomainVerify.spec.ts

import { mount, flushPromises, type VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';
import DomainVerify from '@/apps/workspace/domains/DomainVerify.vue';
import { ref } from 'vue';
import { createTestI18n } from '@tests/setup';
import { setDomainValidationStrategy } from '@tests/support/domainValidationStrategy';

// The install-level strategy (bootstrap), read only when the response carries
// no cluster. Real `*Of` predicates evaluate against the spec's choice.
vi.mock('@/utils/features', async (importOriginal) => {
  const { featuresForStrategy } = await import('@tests/support/domainValidationStrategy');
  return featuresForStrategy(await importOriginal<typeof import('@/utils/features')>());
});

// Mock route params
const mockRouteParams = { extid: 'dm-test-extid' };

vi.mock('vue-router', () => ({
  useRoute: () => ({
    params: mockRouteParams,
  }),
  useRouter: () => ({
    push: vi.fn(),
    replace: vi.fn(),
    back: vi.fn(),
  }),
}));

// Mock child components
vi.mock('@/apps/workspace/components/domains/DnsWidget.vue', () => ({
  default: {
    name: 'DnsWidget',
    template: '<div class="dns-widget" data-testid="dns-widget"><slot /></div>',
    props: ['domain', 'targetAddress', 'isApex', 'txtValidationHost', 'txtValidationValue'],
    emits: ['records-verified'],
  },
}));

vi.mock('@/apps/workspace/components/domains/DomainVerificationInfo.vue', () => ({
  default: {
    name: 'DomainVerificationInfo',
    template: '<div class="domain-verification-info" data-testid="domain-verification-info" />',
    props: ['domain', 'mode'],
  },
}));

vi.mock('@/shared/components/ui/MoreInfoText.vue', () => ({
  default: {
    name: 'MoreInfoText',
    template: '<div class="more-info-text"><slot /></div>',
    props: ['textColor', 'bgColor'],
  },
}));

vi.mock('@/apps/workspace/components/domains/VerifyDomainDetails.vue', () => ({
  default: {
    name: 'VerifyDomainDetails',
    template: '<div class="verify-domain-details" data-testid="verify-domain-details" />',
    props: [
      'domain',
      'cluster',
      'withVerifyCTA',
      'txtOwnershipConfirmedAt',
      'verifyResult',
      'checkInProgress',
    ],
    emits: ['domain-verify'],
  },
}));

// Mock useDomain composable (used by DomainVerify for domain data)
const mockDomain = ref<any>(null);
const mockDetails = ref<any>(null);
const mockInitialize = vi.fn();
const mockRefresh = vi.fn();
const mockUseDomainIsLoading = ref(false);
const mockLoadError = ref<Error | null>(null);

vi.mock('@/shared/composables/useDomain', () => ({
  useDomain: () => ({
    domain: mockDomain,
    details: mockDetails,
    initialize: mockInitialize,
    refresh: mockRefresh,
    isLoading: mockUseDomainIsLoading,
    isInitialized: ref(true),
    error: mockLoadError,
  }),
}));

// Mock useDomainsManager (used by DomainVerify for verifyDomain)
const mockVerifyDomain = vi.fn();
const mockIsLoading = ref(false);
const mockError = ref(null);

vi.mock('@/shared/composables/useDomainsManager', () => ({
  useDomainsManager: () => ({
    verifyDomain: mockVerifyDomain,
    isLoading: mockIsLoading,
    error: mockError,
  }),
}));

// The link-domain picker snapshot (useDomainContext.refreshDomains)
const mockRefreshDomains = vi.fn();

vi.mock('@/shared/composables/useDomainContext', () => ({
  useDomainContext: () => ({
    refreshDomains: mockRefreshDomains,
  }),
}));

// Mock bootstrapStore with feature flags
const mockCust = ref({
  feature_flags: {
    dns_widget: true, // Enable DNS widget by default in tests
  },
});

// The install's own host: the address-record target when the domain does not
// point at the Approximated proxy (see useDomainDnsRecord).
const mockCanonicalDomain = ref('secrets.example.com');
const mockSiteHost = ref('secrets.example.com');

vi.mock('@/shared/stores/bootstrapStore', () => ({
  useBootstrapStore: () => ({
    cust: mockCust,
    canonical_domain: mockCanonicalDomain,
    site_host: mockSiteHost,
  }),
}));

vi.mock('pinia', async (importOriginal) => {
  const actual = await importOriginal<typeof import('pinia')>();
  return {
    ...actual,
    storeToRefs: (store: {
      cust?: typeof mockCust;
      canonical_domain?: typeof mockCanonicalDomain;
      site_host?: typeof mockSiteHost;
    }) => ({
      cust: store.cust ?? mockCust,
      canonical_domain: store.canonical_domain ?? mockCanonicalDomain,
      site_host: store.site_host ?? mockSiteHost,
    }),
  };
});

// i18n setup (pass-through; renders keys as-is per ADR-014)
const i18n = createTestI18n();

// Test fixtures
const createMockDomain = (overrides = {}) => ({
  extid: 'dm-test-extid',
  display_domain: 'test.example.com',
  is_apex: false,
  vhost: { last_monitored_unix: 0 },
  txt_validation_host: '_challenge.test',
  txt_validation_value: 'verify123',
  trd: 'test',
  ...overrides,
});

const createMockCluster = (overrides = {}) => ({
  validation_strategy: 'approximated',
  proxy_host: 'proxy.example.com',
  proxy_ip: '192.168.1.1',
  proxy_name: 'Proxy Server',
  ...overrides,
});

// What Features.safe_dump sends when no Approximated proxy is configured.
const createCaddyCluster = (overrides = {}) => ({
  type: 'caddy_on_demand',
  validation_strategy: 'caddy_on_demand',
  proxy_host: null,
  proxy_ip: null,
  proxy_name: null,
  vhost_target: null,
  ...overrides,
});

describe('DomainVerify', () => {
  const mountedWrappers: Array<Pick<VueWrapper, 'exists' | 'unmount'>> = [];

  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
    vi.useFakeTimers();

    // Reset feature flags to enabled state for tests
    mockCust.value = { feature_flags: { dns_widget: true } };
    mockCanonicalDomain.value = 'secrets.example.com';
    mockSiteHost.value = 'secrets.example.com';
    // Module state in the support helper; re-assert the default.
    setDomainValidationStrategy('approximated');

    mockUseDomainIsLoading.value = false;
    mockLoadError.value = null;

    // Default mock data for useDomain
    mockDomain.value = createMockDomain();
    mockDetails.value = { cluster: createMockCluster() };
    mockInitialize.mockResolvedValue(undefined);
    mockVerifyDomain.mockResolvedValue({ success: true });
  });

  afterEach(() => {
    for (const wrapper of mountedWrappers.splice(0)) {
      if (wrapper.exists()) wrapper.unmount();
    }
    vi.useRealTimers();
  });

  const mountComponent = async () => {
    const wrapper = mount(DomainVerify, {
      // Both are required props; the route supplies them in the app.
      props: { extid: 'dm-test-extid', orgid: 'on-test-orgid' },
      global: {
        plugins: [i18n, createPinia()],
        stubs: {
          RouterLink: { template: '<a><slot /></a>' },
        },
      },
    });
    mountedWrappers.push(wrapper);
    await flushPromises();
    return wrapper;
  };

  describe('mount and auto-verification', () => {
    it('initializes domain data on mount', async () => {
      await mountComponent();

      expect(mockInitialize).toHaveBeenCalled();
    });

    it('auto-triggers verification on mount when showDnsWidget is true', async () => {
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'approximated' }) };

      await mountComponent();

      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
    });

    it('does NOT auto-trigger verification when domain is already verified', async () => {
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 1704067200 } });
      mockDetails.value = { cluster: createMockCluster() };

      await mountComponent();

      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('runs the first check on mount under approximated with the DNS widget off', async () => {
      // The check is the page's, not the widget's: the widget is off by
      // default (feature flag), and the add page cannot schedule the check
      // (its composable is disposed on navigation).
      mockCust.value = { feature_flags: { dns_widget: false } };
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'approximated' }) };

      await mountComponent();

      expect(mockVerifyDomain).toHaveBeenCalledTimes(1);
      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
    });

    it('runs the check after the domain has loaded, not before', async () => {
      mockDomain.value = null;
      mockInitialize.mockImplementation(async () => {
        mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      });

      await mountComponent();

      expect(mockInitialize).toHaveBeenCalled();
      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
    });

    it('does NOT run a check on mount when the domain failed to load', async () => {
      mockDomain.value = null;
      mockDetails.value = null;

      await mountComponent();

      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('retries a failed load and waits for the first check before polling', async () => {
      mockDomain.value = null;
      mockDetails.value = null;
      mockLoadError.value = new Error('Unavailable');
      const wrapper = await mountComponent();
      await vi.advanceTimersByTimeAsync(32_000);

      expect(wrapper.get('[role="status"]').text()).toBe('web.domains.setup_load_failed');
      expect(wrapper.text()).not.toContain('web.domains.loading_domain_information');
      expect(mockVerifyDomain).not.toHaveBeenCalled();
      expect(mockRefresh).not.toHaveBeenCalled();

      let finishCheck!: () => void;
      mockVerifyDomain.mockReturnValueOnce(new Promise<void>((resolve) => {
        finishCheck = resolve;
      }));
      mockInitialize.mockImplementationOnce(async () => {
        mockDomain.value = createMockDomain();
        mockDetails.value = { cluster: createCaddyCluster() };
      });
      await wrapper.get('[data-testid="reload-domain"]').trigger('click');
      await flushPromises();

      expect(mockInitialize).toHaveBeenCalledTimes(2);
      expect(mockVerifyDomain).toHaveBeenCalledExactlyOnceWith('dm-test-extid');
      expect(wrapper.find('[data-testid="verify-domain-details"]').exists()).toBe(true);
      expect(wrapper.text()).not.toContain('web.domains.setup_load_failed');
      await vi.advanceTimersByTimeAsync(10_000);
      expect(mockRefresh).not.toHaveBeenCalled();

      finishCheck();
      await flushPromises();
      await vi.advanceTimersByTimeAsync(10_000);
      expect(mockRefresh).toHaveBeenCalledTimes(1);
    });

    it('does NOT auto-trigger verification under passthrough (no ownership check)', async () => {
      mockDomain.value = createMockDomain();
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'passthrough' }) };

      await mountComponent();

      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('does NOT auto-trigger verification for an unknown strategy', async () => {
      mockDomain.value = createMockDomain();
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'something_new' }) };

      await mountComponent();

      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    // The written steps show what a check learned (the inline notice). The
    // first check runs here, not from their button, so its result is handed
    // to them.
    describe('the result of the first check', () => {
      const details = () => wrapper.findComponent({ name: 'VerifyDomainDetails' });
      let wrapper: Awaited<ReturnType<typeof mountComponent>>;

      beforeEach(() => {
        // caddy_on_demand: the written steps are shown, not the DNS widget.
        mockDetails.value = { cluster: createCaddyCluster() };
      });

      it('is passed to the written steps', async () => {
        const result = {
          record: createMockDomain({ verified: true, vhost: { status: 'DNS_INCORRECT' } }),
          details: { dns_outcome: 'validated', dns_indeterminate: false },
        };
        mockVerifyDomain.mockResolvedValue(result);

        wrapper = await mountComponent();

        expect(mockVerifyDomain).toHaveBeenCalledTimes(1);
        expect(details().props('verifyResult')).toEqual(result);
      });

      it('is absent when the check did not complete', async () => {
        mockVerifyDomain.mockResolvedValue(undefined);

        wrapper = await mountComponent();

        expect(mockVerifyDomain).toHaveBeenCalledTimes(1);
        expect(details().props('verifyResult')).toBeNull();
      });

      it('is absent when no check ran on arrival', async () => {
        mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 1704067200 } });

        wrapper = await mountComponent();

        expect(mockVerifyDomain).not.toHaveBeenCalled();
        expect(details().props('verifyResult')).toBeNull();
      });

      // Their button starts a check too. Until this one is done, it must not.
      it('is announced to the written steps while the check runs', async () => {
        let finishCheck!: (result: unknown) => void;
        mockVerifyDomain.mockReturnValueOnce(new Promise((r) => (finishCheck = r)));

        wrapper = await mountComponent();
        expect(details().props('checkInProgress')).toBe(true);

        finishCheck({ record: createMockDomain(), details: { dns_outcome: 'failed' } });
        await flushPromises();
        expect(details().props('checkInProgress')).toBe(false);
      });
    });

    describe('with no cluster in the response', () => {
      // The strategy then comes from the bootstrap snapshot.
      beforeEach(() => {
        mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
        mockDetails.value = {};
      });

      it('runs the first check when the install checks ownership', async () => {
        setDomainValidationStrategy('caddy_on_demand');

        await mountComponent();

        expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
      });

      it('does NOT run a check under passthrough', async () => {
        setDomainValidationStrategy('passthrough');

        await mountComponent();

        expect(mockVerifyDomain).not.toHaveBeenCalled();
      });
    });
  });

  describe('background status refresh', () => {
    beforeEach(() => {
      mockDetails.value = { cluster: createCaddyCluster() };
      mockDomain.value = createMockDomain({
        vhost: { last_monitored_unix: 1704067200, status: 'DNS_INCORRECT' },
      });
    });

    afterEach(() => {
      vi.restoreAllMocks();
    });

    it('shows the issuance event while the stored TLS probe is still pending', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      mockRefresh.mockImplementationOnce(async () => {
        mockDetails.value = { cluster: createCaddyCluster(), certificate_obtained_since_probe: true };
        mockDomain.value = createMockDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: 1704067201, status: 'PENDING_SSL' },
        });
      });

      await vi.advanceTimersByTimeAsync(10_000);

      expect(wrapper.get('[role="status"]').text()).toBe('web.domains.certificate_issued_awaiting_probe');
      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('shows the active certificate from a background read and stops polling', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      const activeDomain = createMockDomain({
        verified: true,
        vhost: { last_monitored_unix: 1704067201, status: 'ACTIVE_SSL', has_ssl: true },
      });
      mockRefresh.mockImplementationOnce(async () => {
        mockDomain.value = activeDomain;
      });

      await vi.advanceTimersByTimeAsync(10_000);

      expect(wrapper.findComponent({ name: 'DomainVerificationInfo' }).props('domain')).toEqual(activeDomain);
      expect(mockVerifyDomain).not.toHaveBeenCalled();
      await vi.advanceTimersByTimeAsync(20_000);
      expect(mockRefresh).toHaveBeenCalledTimes(1);
      wrapper.unmount();
    });

    it('keeps reading while the latest TLS check could not tell', async () => {
      // An inconclusive probe keeps the last known ACTIVE_SSL and has_ssl.
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      mockDomain.value = createMockDomain({
        verified: true,
        vhost: {
          last_monitored_unix: 1704067200,
          status: 'ACTIVE_SSL',
          has_ssl: true,
          ssl_inconclusive: true,
        },
      });
      const wrapper = await mountComponent();

      await vi.advanceTimersByTimeAsync(10_000);

      expect(mockRefresh).toHaveBeenCalledTimes(1);
      expect(mockVerifyDomain).not.toHaveBeenCalled();
      wrapper.unmount();
    });

    it('refreshes the link-domain picker when a background read sees ownership verified', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      mockRefreshDomains.mockClear();
      mockRefresh.mockImplementationOnce(async () => {
        mockDomain.value = createMockDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: 1704067201, status: 'PENDING_SSL' },
        });
        return true;
      });

      await vi.advanceTimersByTimeAsync(10_000);

      expect(mockRefreshDomains).toHaveBeenCalledTimes(1);
      expect(mockVerifyDomain).not.toHaveBeenCalled();
      wrapper.unmount();
    });

    // RISK-2026-09-19-04: nobody asked for the timer's reads, so they must
    // not count as session activity. useDomain.refresh declares its own read
    // passive; the picker re-read is declared here.
    it('reads on the timer with passive requests only', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      expect(mockInitialize).toHaveBeenCalledTimes(1);
      mockRefreshDomains.mockClear();
      mockRefresh.mockImplementationOnce(async () => {
        mockDomain.value = createMockDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: 1704067201, status: 'PENDING_SSL' },
        });
        return true;
      });

      await vi.advanceTimersByTimeAsync(10_000);

      expect(mockRefresh).toHaveBeenCalledTimes(1);
      expect(mockRefreshDomains.mock.calls).toEqual([[{ passive: true }]]);
      // The foreground load ran once, on arrival, and not again from the timer.
      expect(mockInitialize).toHaveBeenCalledTimes(1);
      wrapper.unmount();
    });

    it('retries a failed picker refresh even after the domain has active TLS', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      mockRefreshDomains.mockClear().mockResolvedValueOnce(false).mockResolvedValueOnce(true);
      mockRefresh
        .mockImplementationOnce(async () => {
          mockDomain.value = createMockDomain({
            verified: true,
            resolving: true,
            vhost: { last_monitored_unix: 1704067201, status: 'ACTIVE_SSL', has_ssl: true },
          });
          return true;
        })
        .mockResolvedValueOnce(true);

      await vi.advanceTimersByTimeAsync(10_000);
      expect(mockRefreshDomains).toHaveBeenCalledTimes(1);

      await vi.advanceTimersByTimeAsync(20_000);
      expect(mockRefreshDomains).toHaveBeenCalledTimes(2);
      expect(mockRefresh).toHaveBeenCalledTimes(2);
      wrapper.unmount();
    });

    it('keeps a slow picker refresh from overlapping the next poll', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      let finishRefresh!: (success: boolean) => void;
      const pendingRefresh = new Promise<boolean>((resolve) => { finishRefresh = resolve; });
      mockRefreshDomains.mockClear().mockReturnValueOnce(pendingRefresh).mockResolvedValueOnce(true);
      mockRefresh
        .mockImplementationOnce(async () => {
          mockDomain.value = createMockDomain({
            verified: true,
            resolving: true,
            vhost: { last_monitored_unix: 1704067201, status: 'ACTIVE_SSL', has_ssl: true },
          });
          return true;
        })
        .mockResolvedValueOnce(true);

      await vi.advanceTimersByTimeAsync(30_000);
      expect(mockRefreshDomains).toHaveBeenCalledTimes(1);
      expect(mockRefresh).toHaveBeenCalledTimes(1);

      finishRefresh(false);
      await flushPromises();
      await vi.advanceTimersByTimeAsync(20_000);
      expect(mockRefreshDomains).toHaveBeenCalledTimes(2);
      expect(mockRefresh).toHaveBeenCalledTimes(2);
      wrapper.unmount();
    });

    it('leaves the picker alone when ownership did not change', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      mockRefreshDomains.mockClear();
      mockRefresh.mockImplementationOnce(async () => {
        mockDomain.value = createMockDomain({
          vhost: { last_monitored_unix: 1704067201, status: 'DNS_INCORRECT' },
        });
        return true;
      });

      await vi.advanceTimersByTimeAsync(10_000);

      expect(mockRefresh).toHaveBeenCalledTimes(1);
      expect(mockRefreshDomains).not.toHaveBeenCalled();
      wrapper.unmount();
    });

    it('leaves the picker alone when the background read did not land', async () => {
      vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
      const wrapper = await mountComponent();
      mockRefreshDomains.mockClear();
      mockRefresh.mockResolvedValueOnce(undefined);

      await vi.advanceTimersByTimeAsync(10_000);

      expect(mockRefresh).toHaveBeenCalledTimes(1);
      expect(mockRefreshDomains).not.toHaveBeenCalled();
      wrapper.unmount();
    });

    // A page left open should not keep asking at the starting rate.
    describe('poll rate', () => {
      it('slows down the longer setup stays pending', async () => {
        vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
        const wrapper = await mountComponent();

        // Every 10 seconds for the first two minutes.
        await vi.advanceTimersByTimeAsync(120_000);
        expect(mockRefresh).toHaveBeenCalledTimes(12);

        // Then every 30 seconds until ten minutes.
        await vi.advanceTimersByTimeAsync(20_000);
        expect(mockRefresh).toHaveBeenCalledTimes(12);
        await vi.advanceTimersByTimeAsync(10_000);
        expect(mockRefresh).toHaveBeenCalledTimes(13);
        await vi.advanceTimersByTimeAsync(450_000);
        expect(mockRefresh).toHaveBeenCalledTimes(28);

        // Then once a minute.
        await vi.advanceTimersByTimeAsync(30_000);
        expect(mockRefresh).toHaveBeenCalledTimes(28);
        await vi.advanceTimersByTimeAsync(30_000);
        expect(mockRefresh).toHaveBeenCalledTimes(29);
        await vi.advanceTimersByTimeAsync(3_600_000);
        expect(mockRefresh).toHaveBeenCalledTimes(89);
        wrapper.unmount();
      });

      it('returns to the starting rate when the tab becomes visible again', async () => {
        const visibility = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
        const wrapper = await mountComponent();
        await vi.advanceTimersByTimeAsync(120_000);
        expect(mockRefresh).toHaveBeenCalledTimes(12);

        visibility.mockReturnValue('hidden');
        document.dispatchEvent(new Event('visibilitychange'));
        await flushPromises();
        visibility.mockReturnValue('visible');
        document.dispatchEvent(new Event('visibilitychange'));
        await flushPromises();

        await vi.advanceTimersByTimeAsync(10_000);
        expect(mockRefresh).toHaveBeenCalledTimes(13);
        await vi.advanceTimersByTimeAsync(10_000);
        expect(mockRefresh).toHaveBeenCalledTimes(14);
        wrapper.unmount();
      });

      it('returns to the starting rate after a check made from this page', async () => {
        vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
        const wrapper = await mountComponent();
        await vi.advanceTimersByTimeAsync(125_000);
        expect(mockRefresh).toHaveBeenCalledTimes(12);

        await wrapper.findComponent({ name: 'VerifyDomainDetails' }).vm.$emit('domain-verify', {});
        await flushPromises();

        // Ten seconds after the check, not at the next 30-second mark.
        await vi.advanceTimersByTimeAsync(9_000);
        expect(mockRefresh).toHaveBeenCalledTimes(12);
        await vi.advanceTimersByTimeAsync(1_000);
        expect(mockRefresh).toHaveBeenCalledTimes(13);
        await vi.advanceTimersByTimeAsync(10_000);
        expect(mockRefresh).toHaveBeenCalledTimes(14);
        wrapper.unmount();
      });

      // The restart follows an awaited refetch. Leaving the page during it
      // must not start a timer that nothing stops any more.
      it('does not start again when the page is left during the refetch after a check', async () => {
        vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('visible');
        const wrapper = await mountComponent();
        let finishRefetch!: () => void;
        mockInitialize.mockReturnValueOnce(new Promise<void>((r) => (finishRefetch = r)));
        await wrapper.findComponent({ name: 'VerifyDomainDetails' }).vm.$emit('domain-verify', {});

        wrapper.unmount();
        finishRefetch();
        await flushPromises();

        await vi.advanceTimersByTimeAsync(600_000);
        expect(mockRefresh).not.toHaveBeenCalled();
      });
    });

    it('pauses reads in a hidden tab and cancels them on unmount', async () => {
      const visibility = vi.spyOn(document, 'visibilityState', 'get').mockReturnValue('hidden');
      const wrapper = await mountComponent();
      await vi.advanceTimersByTimeAsync(10_000);
      expect(mockRefresh).not.toHaveBeenCalled();

      visibility.mockReturnValue('visible');
      document.dispatchEvent(new Event('visibilitychange'));
      await flushPromises();
      await vi.advanceTimersByTimeAsync(10_000);
      expect(mockRefresh).toHaveBeenCalledTimes(1);

      wrapper.unmount();
      await vi.advanceTimersByTimeAsync(10_000);
      expect(mockRefresh).toHaveBeenCalledTimes(1);
    });
  });

  describe('DNS widget event handling', () => {
    it('triggers backend verification when @records-verified fires', async () => {
      const wrapper = await mountComponent();
      vi.clearAllMocks(); // Clear auto-verification call

      // Advance time past cooldown to allow verification
      vi.advanceTimersByTime(11000);

      const dnsWidget = wrapper.findComponent({ name: 'DnsWidget' });
      await dnsWidget.vm.$emit('records-verified');
      await flushPromises();

      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
    });

    it('refreshes domain data after successful widget verification', async () => {
      const wrapper = await mountComponent();
      vi.clearAllMocks();

      // Advance time past cooldown to allow verification
      vi.advanceTimersByTime(11000);

      const dnsWidget = wrapper.findComponent({ name: 'DnsWidget' });
      await dnsWidget.vm.$emit('records-verified');
      await flushPromises();

      // initialize called once after verification to refresh domain data
      expect(mockInitialize).toHaveBeenCalled();
    });
  });

  describe('manual verify button', () => {
    it('renders verify button when DNS widget is shown', async () => {
      const wrapper = await mountComponent();

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      expect(button.exists()).toBe(true);
      expect(button.text()).toContain('web.domains.verify_domain');
    });

    it('triggers verification on button click', async () => {
      const wrapper = await mountComponent();
      vi.clearAllMocks();

      // Advance time past cooldown
      vi.advanceTimersByTime(11000);

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      await button.trigger('click');
      await flushPromises();

      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
    });

    it('button is disabled during verification', async () => {
      // Make verifyDomain hang to simulate in-progress state
      mockVerifyDomain.mockImplementation(() => new Promise(() => {}));

      const wrapper = await mountComponent();

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      expect(button.attributes('disabled')).toBeDefined();
    });

    it('button shows processing text during verification', async () => {
      mockVerifyDomain.mockImplementation(() => new Promise(() => {}));

      const wrapper = await mountComponent();

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      expect(button.text()).toContain('web.COMMON.processing');
    });

    it('button re-enables after verification completes', async () => {
      mockVerifyDomain.mockResolvedValue({ success: true });

      const wrapper = await mountComponent();
      await flushPromises();

      // Advance time past cooldown
      vi.advanceTimersByTime(11000);

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      expect(button.attributes('disabled')).toBeUndefined();
    });
  });

  describe('rate limiting', () => {
    it('prevents rapid verification attempts within cooldown period', async () => {
      const wrapper = await mountComponent();
      vi.clearAllMocks();

      // First click (should be rate-limited since auto-verification just happened)
      const button = wrapper.find('[data-testid="verify-domain-button"]');
      await button.trigger('click');
      await flushPromises();

      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('allows verification after cooldown period expires', async () => {
      const wrapper = await mountComponent();
      vi.clearAllMocks();

      // Advance time past the 10-second cooldown
      vi.advanceTimersByTime(11000);

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      await button.trigger('click');
      await flushPromises();

      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
    });
  });

  // Note: Inline error handling tests removed - errors are now handled via
  // global notifications in useDomainsManager.wrap(), not inline BasicFormAlerts

  describe('conditional rendering', () => {
    it('shows DnsWidget when domain unverified + approximated strategy', async () => {
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'approximated' }) };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="dns-widget"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="verify-domain-details"]').exists()).toBe(false);
    });

    it('shows VerifyDomainDetails when domain unverified + non-approximated', async () => {
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'manual' }) };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="dns-widget"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="verify-domain-details"]').exists()).toBe(true);
    });

    it('shows DomainVerificationInfo when domain is verified', async () => {
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 1704067200 } });
      mockDetails.value = { cluster: createMockCluster() };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="domain-verification-info"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="dns-widget"]').exists()).toBe(false);
    });

    // The failed badge links here, and a certificate failure can be
    // reported before the first status check has run.
    it('shows DomainVerificationInfo for a certificate failure before the first check', async () => {
      mockDomain.value = createMockDomain({
        verified: true,
        vhost: null,
        certificate_issuance_failure: { failed_at: 1704067200, reason: 'caa', renewal: false, failures: 2 },
      });
      mockDetails.value = { cluster: createMockCluster() };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="domain-verification-info"]').exists()).toBe(true);
    });

    it('shows loading while waiting for the first response', async () => {
      mockUseDomainIsLoading.value = true;
      mockDomain.value = null;
      mockDetails.value = null;

      const wrapper = await mountComponent();

      expect(wrapper.text()).toContain('web.domains.loading_domain_information');
    });

    it('hides DnsWidget when dns_widget feature flag is disabled', async () => {
      // Disable the feature flag
      mockCust.value = { feature_flags: { dns_widget: false } };

      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'approximated' }) };

      const wrapper = await mountComponent();

      // Should show VerifyDomainDetails instead of DnsWidget
      expect(wrapper.find('[data-testid="dns-widget"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="verify-domain-details"]').exists()).toBe(true);
    });

    it('shows DnsWidget when dns_widget feature flag is enabled', async () => {
      // Enable the feature flag
      mockCust.value = { feature_flags: { dns_widget: true } };

      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createMockCluster({ validation_strategy: 'approximated' }) };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="dns-widget"]').exists()).toBe(true);
    });
  });

  describe('DNS target address computation', () => {
    it('returns proxy_ip for apex domains', async () => {
      mockDomain.value = createMockDomain({ is_apex: true });
      mockDetails.value = { cluster: createMockCluster({ proxy_ip: '10.0.0.1', proxy_host: 'proxy.test.com' }) };

      const wrapper = await mountComponent();

      const dnsWidget = wrapper.findComponent({ name: 'DnsWidget' });
      expect(dnsWidget.props('targetAddress')).toBe('10.0.0.1');
    });

    it('returns proxy_host for non-apex domains', async () => {
      mockDomain.value = createMockDomain({ is_apex: false });
      mockDetails.value = { cluster: createMockCluster({ proxy_ip: '10.0.0.1', proxy_host: 'proxy.test.com' }) };

      const wrapper = await mountComponent();

      const dnsWidget = wrapper.findComponent({ name: 'DnsWidget' });
      expect(dnsWidget.props('targetAddress')).toBe('proxy.test.com');
    });
  });

  describe('caddy_on_demand strategy', () => {
    beforeEach(() => {
      mockDomain.value = createMockDomain({ vhost: { last_monitored_unix: 0 } });
      mockDetails.value = { cluster: createCaddyCluster() };
    });

    it('renders the written steps (TXT record + verify action) with the verify CTA on', async () => {
      const wrapper = await mountComponent();

      const details = wrapper.findComponent({ name: 'VerifyDomainDetails' });
      expect(details.exists()).toBe(true);
      expect(details.props('withVerifyCTA')).toBe(true);
      expect(details.props('domain')).toMatchObject({
        txt_validation_host: '_challenge.test',
        txt_validation_value: 'verify123',
      });
      expect(details.props('cluster')).toMatchObject({ validation_strategy: 'caddy_on_demand' });
    });

    it('never shows the Approximated DNS widget, even with the feature flag on', async () => {
      mockCust.value = { feature_flags: { dns_widget: true } };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="dns-widget"]').exists()).toBe(false);
    });

    it('runs the first check on mount for a domain that has never been checked', async () => {
      // This is the post-add check. The add page used to schedule it two
      // seconds out, but navigation disposed that composable's scope and
      // cleared the timer, so under caddy_on_demand nothing ran until the
      // customer clicked Verify.
      await mountComponent();

      expect(mockVerifyDomain).toHaveBeenCalledTimes(1);
      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
      // The page refetches the domain once the check has run.
      expect(mockInitialize).toHaveBeenCalledTimes(2);
    });

    it('does NOT run a check on mount once the domain has been checked', async () => {
      mockDomain.value = createMockDomain({
        verified: false,
        vhost: { status: 'PENDING_SSL', last_monitored_unix: 1704067200 },
      });

      await mountComponent();

      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('points the written instructions at the canonical domain, not a proxy host', async () => {
      // A stale Approximated proxy config must not leak into this strategy.
      mockDetails.value = {
        cluster: createCaddyCluster({ proxy_host: 'proxy.example.com', proxy_ip: '192.168.1.1' }),
      };

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="manual-dns-target"]').text()).toBe('secrets.example.com');
      expect(wrapper.text()).not.toContain('proxy.example.com');
      expect(wrapper.text()).not.toContain('192.168.1.1');
    });

    it('falls back to the site host when no canonical domain is set', async () => {
      mockCanonicalDomain.value = '';
      mockSiteHost.value = 'ots.internal.example';

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="manual-dns-target"]').text()).toBe('ots.internal.example');
    });

    it('shows the ALIAS/ANAME notice for an apex domain', async () => {
      mockDomain.value = createMockDomain({ is_apex: true, vhost: { last_monitored_unix: 0 } });

      const wrapper = await mountComponent();

      expect(wrapper.text()).toContain('web.domains.dns.apex_notice');
      expect(wrapper.text()).not.toContain('web.domains.please_note_that_for_apex_domains');
    });

    it('shows A-record instructions for an apex domain with a configured IPv4 target', async () => {
      mockDomain.value = createMockDomain({ is_apex: true });
      mockDetails.value = { cluster: createCaddyCluster({ dns_target_ip: '198.51.100.7' }) };
      const wrapper = await mountComponent();

      expect(wrapper.text()).toContain('web.domains.a_cname_record_is_not_allowed_instead_youll_need');
      expect(wrapper.find('[data-testid="manual-dns-target"]').exists()).toBe(false);
    });

    it('keeps the written steps next to the status table once the probe has run', async () => {
      mockDomain.value = createMockDomain({
        verified: false,
        vhost: { status: 'PENDING_SSL', last_monitored_unix: 1704067200 },
      });

      const wrapper = await mountComponent();

      expect(wrapper.find('[data-testid="domain-verification-info"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="verify-domain-details"]').exists()).toBe(true);
    });
  });

  describe('accessibility', () => {
    it('button has aria-busy attribute during verification', async () => {
      mockVerifyDomain.mockImplementation(() => new Promise(() => {}));

      const wrapper = await mountComponent();

      const button = wrapper.find('[data-testid="verify-domain-button"]');
      expect(button.attributes('aria-busy')).toBe('true');
    });

    // Note: error alerts aria-live test removed - inline errors replaced by global notifications
  });
});

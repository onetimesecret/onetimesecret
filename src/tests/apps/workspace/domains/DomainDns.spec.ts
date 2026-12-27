// src/tests/apps/workspace/domains/DomainDns.spec.ts

import { mount, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import DomainDns from '@/apps/workspace/domains/DomainDns.vue';
import { ref } from 'vue';
import { createTestI18n } from '@tests/setup';

const mockRouterPush = vi.fn();

vi.mock('vue-router', () => ({
  useRoute: () => ({ params: { extid: 'dm-test-extid', orgid: 'org-123' } }),
  useRouter: () => ({
    push: mockRouterPush,
    replace: vi.fn(),
    back: vi.fn(),
  }),
}));

// Stub DomainHeader — its own behaviour is covered by DomainHeader.spec.ts.
vi.mock('@/apps/workspace/components/dashboard/DomainHeader.vue', () => ({
  default: {
    name: 'DomainHeader',
    template: '<div data-testid="domain-header" />',
    props: ['domain', 'hasUnsavedChanges', 'orgid', 'externalPath'],
  },
}));

// Stub DetailField so we can read its props without the CopyButton/clipboard.
vi.mock('@/shared/components/ui/DetailField.vue', () => ({
  default: {
    name: 'DetailField',
    template:
      '<div class="detail-field" :data-label="label" :data-value="value" :data-appendix="appendix" />',
    props: ['label', 'value', 'appendix'],
  },
}));

// Mock useDomain composable (used by DomainDns for domain data)
const mockDomain = ref<any>(null);
const mockDetails = ref<any>(null);
const mockInitialize = vi.fn();
const mockLoading = ref(false);
const mockLoadError = ref<Error | null>(null);

vi.mock('@/shared/composables/useDomain', () => ({
  useDomain: () => ({
    domain: mockDomain,
    details: mockDetails,
    initialize: mockInitialize,
    isLoading: mockLoading,
    error: mockLoadError,
  }),
}));

// Mock bootstrapStore for the canonical CNAME target
const mockCanonicalDomain = ref('secrets.example.com');
const mockSiteHost = ref('secrets.example.com');

vi.mock('@/shared/stores/bootstrapStore', () => ({
  useBootstrapStore: () => ({
    canonical_domain: mockCanonicalDomain,
    site_host: mockSiteHost,
  }),
}));

vi.mock('pinia', async (importOriginal) => {
  const actual = await importOriginal<typeof import('pinia')>();
  return {
    ...actual,
    storeToRefs: (store: any) => ({
      canonical_domain: store.canonical_domain,
      site_host: store.site_host,
    }),
  };
});

const i18n = createTestI18n();
const t = (key: string): string => i18n.global.t(key);

const createMockDomain = (overrides = {}) => ({
  extid: 'dm-test-extid',
  display_domain: 'test.example.com',
  base_domain: 'example.com',
  trd: 'test',
  is_apex: false,
  ...overrides,
});

function findFieldByLabel(wrapper: ReturnType<typeof mount>, label: string) {
  return wrapper.findAll('.detail-field').find((f) => f.attributes('data-label') === label);
}

describe('DomainDns', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockDomain.value = createMockDomain();
    mockDetails.value = null;
    mockCanonicalDomain.value = 'secrets.example.com';
    mockSiteHost.value = 'secrets.example.com';
    mockLoading.value = false;
    mockLoadError.value = null;
    mockInitialize.mockResolvedValue(undefined);
  });

  const mountComponent = async () => {
    const wrapper = mount(DomainDns, {
      props: { extid: 'dm-test-extid', orgid: 'org-123' },
      global: {
        plugins: [i18n],
        stubs: { OIcon: true },
      },
    });
    await flushPromises();
    return wrapper;
  };

  it('initializes the domain on mount', async () => {
    await mountComponent();
    expect(mockInitialize).toHaveBeenCalled();
  });

  it('renders a CNAME record pointing at the canonical domain', async () => {
    const wrapper = await mountComponent();

    // Type: CNAME
    const type = findFieldByLabel(wrapper, t('web.COMMON.type'));
    expect(type?.attributes('data-value')).toBe('CNAME');

    // Host: subdomain + base-domain appendix
    const host = findFieldByLabel(wrapper, t('web.COMMON.host'));
    expect(host?.attributes('data-value')).toBe('test');
    expect(host?.attributes('data-appendix')).toBe('.example.com');

    // Value: the canonical domain the record must point at
    const value = findFieldByLabel(wrapper, t('web.COMMON.value'));
    expect(value?.attributes('data-value')).toBe('secrets.example.com');
  });

  // features.domains.dns_target: where the install says custom domains
  // point. It reaches this page through the domain response's cluster.
  describe('with a configured dns_target', () => {
    const clusterWith = (overrides = {}) => ({
      cluster: {
        type: 'passthrough',
        validation_strategy: 'passthrough',
        dns_target_host: 'edge.example.net',
        dns_target_ip: '198.51.100.7',
        ...overrides,
      },
    });
    const apex = () =>
      createMockDomain({ display_domain: 'example.com', trd: '', is_apex: true });

    it('points a subdomain at the configured host with a CNAME', async () => {
      mockDetails.value = clusterWith();
      const wrapper = await mountComponent();

      expect(findFieldByLabel(wrapper, t('web.COMMON.type'))?.attributes('data-value')).toBe(
        'CNAME'
      );
      expect(findFieldByLabel(wrapper, t('web.COMMON.value'))?.attributes('data-value')).toBe(
        'edge.example.net'
      );
      expect(wrapper.text()).toContain(t('web.domains.dns.cname_heading'));
    });

    it('points an apex at the configured address with an A record, without the ALIAS notice', async () => {
      mockDomain.value = apex();
      mockDetails.value = clusterWith();
      const wrapper = await mountComponent();

      expect(findFieldByLabel(wrapper, t('web.COMMON.type'))?.attributes('data-value')).toBe('A');
      expect(findFieldByLabel(wrapper, t('web.COMMON.value'))?.attributes('data-value')).toBe(
        '198.51.100.7'
      );
      expect(wrapper.text()).toContain(t('web.domains.dns.a_heading'));
      expect(wrapper.text()).not.toContain(t('web.domains.dns.apex_heading'));
      expect(wrapper.text()).not.toContain(t('web.domains.dns.apex_notice'));
    });

    it('points an apex at the configured host with ALIAS / ANAME when no address is set', async () => {
      mockDomain.value = apex();
      mockDetails.value = clusterWith({ dns_target_ip: null });
      const wrapper = await mountComponent();

      expect(findFieldByLabel(wrapper, t('web.COMMON.type'))?.attributes('data-value')).toBe(
        'ALIAS / ANAME'
      );
      expect(findFieldByLabel(wrapper, t('web.COMMON.value'))?.attributes('data-value')).toBe(
        'edge.example.net'
      );
      expect(wrapper.text()).toContain(t('web.domains.dns.apex_heading'));
      expect(wrapper.text()).toContain(t('web.domains.dns.apex_notice'));
    });

    it('keeps the canonical domain when the response has no cluster', async () => {
      mockDomain.value = apex();
      const wrapper = await mountComponent();

      expect(findFieldByLabel(wrapper, t('web.COMMON.type'))?.attributes('data-value')).toBe(
        'ALIAS / ANAME'
      );
      expect(findFieldByLabel(wrapper, t('web.COMMON.value'))?.attributes('data-value')).toBe(
        'secrets.example.com'
      );
    });
  });

  // The record is created under the A-label form of the name
  // (display_domain_ascii); the typed spelling is a hint below the record.
  describe('A-label record name', () => {
    const hint = '[data-testid="address-record-display-name"]';

    it('Unicode subdomain: the A-label host, with the typed spelling as a hint', async () => {
      mockDomain.value = createMockDomain({
        display_domain: 'bücher.example.com',
        display_domain_ascii: 'xn--bcher-kva.example.com',
        trd: 'bücher',
      });
      const wrapper = await mountComponent();

      const host = findFieldByLabel(wrapper, t('web.COMMON.host'));
      expect(host?.attributes('data-value')).toBe('xn--bcher-kva');
      expect(host?.attributes('data-appendix')).toBe('.example.com');
      expect(wrapper.find(`${hint} span`).text()).toBe('bücher.example.com');
    });

    it('ASCII name: no hint', async () => {
      mockDomain.value = createMockDomain({ display_domain_ascii: 'test.example.com' });
      const wrapper = await mountComponent();

      expect(findFieldByLabel(wrapper, t('web.COMMON.host'))?.attributes('data-value')).toBe(
        'test'
      );
      expect(wrapper.find(hint).exists()).toBe(false);
    });

    it('no display_domain_ascii: the typed trd, no hint', async () => {
      mockDomain.value = createMockDomain({
        display_domain: 'bücher.example.com',
        display_domain_ascii: null,
        trd: 'bücher',
      });
      const wrapper = await mountComponent();

      expect(findFieldByLabel(wrapper, t('web.COMMON.host'))?.attributes('data-value')).toBe(
        'bücher'
      );
      expect(wrapper.find(hint).exists()).toBe(false);
    });
  });

  it('falls back to site_host when canonical_domain is empty', async () => {
    mockCanonicalDomain.value = '';
    mockSiteHost.value = 'fallback.example.com';

    const wrapper = await mountComponent();

    const value = findFieldByLabel(wrapper, t('web.COMMON.value'));
    expect(value?.attributes('data-value')).toBe('fallback.example.com');
  });

  it('renders an apex-appropriate record (ALIAS/ANAME, "@" host, no leading dot) with the apex notice', async () => {
    mockDomain.value = createMockDomain({ is_apex: true, trd: null });

    const wrapper = await mountComponent();

    // Apex zones can't CNAME — type must not say "CNAME".
    const type = findFieldByLabel(wrapper, t('web.COMMON.type'));
    expect(type?.attributes('data-value')).toBe('ALIAS / ANAME');

    const host = findFieldByLabel(wrapper, t('web.COMMON.host'));
    expect(host?.attributes('data-value')).toBe('@');
    // No leading dot at the apex: "@" + "example.com", matching VerifyDomainDetails.
    expect(host?.attributes('data-appendix')).toBe('example.com');

    expect(wrapper.text()).toContain(t('web.domains.dns.apex_heading'));
    expect(wrapper.text()).toContain(t('web.domains.dns.apex_notice'));
  });

  it('keeps host "@" for apex even when trd is unexpectedly populated', async () => {
    mockDomain.value = createMockDomain({ is_apex: true, trd: 'ignored' });

    const wrapper = await mountComponent();

    const host = findFieldByLabel(wrapper, t('web.COMMON.host'));
    expect(host?.attributes('data-value')).toBe('@');
  });

  it('does not show the apex notice for non-apex domains', async () => {
    const wrapper = await mountComponent();
    expect(wrapper.text()).not.toContain(t('web.domains.dns.apex_notice'));
  });

  it('keeps a failed load retryable and ignores repeated clicks during a reload', async () => {
    mockDomain.value = null;
    mockLoadError.value = new Error('Unavailable');
    const wrapper = await mountComponent();
    expect(wrapper.get('[role="status"]').text()).toBe(t('web.domains.setup_load_failed'));
    expect(wrapper.text()).not.toContain(t('web.domains.loading_domain_information'));
    const reload = wrapper.get('[data-testid="reload-domain"]');
    expect(reload.text()).toBe(t('web.LABELS.reload'));

    mockInitialize.mockImplementationOnce(() => {
      mockLoading.value = true;
    });
    await reload.trigger('click');
    expect(wrapper.get('[role="status"]').text()).toBe(t('web.domains.loading_domain_information'));
    expect(reload.attributes('aria-disabled')).toBe('true');
    await reload.trigger('click');
    expect(mockInitialize).toHaveBeenCalledTimes(2);

    mockLoading.value = false;
    await flushPromises();
    expect(wrapper.get('[role="status"]').text()).toBe(t('web.domains.setup_load_failed'));
    mockInitialize.mockImplementationOnce(() => {
      mockDomain.value = createMockDomain();
    });
    await reload.trigger('click');
    expect(mockInitialize).toHaveBeenCalledTimes(3);
    expect(wrapper.text()).not.toContain(t('web.domains.setup_load_failed'));
    expect(findFieldByLabel(wrapper, t('web.COMMON.type'))?.attributes('data-value')).toBe('CNAME');
  });

  it('shows a loading message while the domain request is pending', async () => {
    mockLoading.value = true;
    mockDomain.value = null;
    const wrapper = await mountComponent();
    expect(wrapper.text()).toContain(t('web.domains.loading_domain_information'));
  });
});

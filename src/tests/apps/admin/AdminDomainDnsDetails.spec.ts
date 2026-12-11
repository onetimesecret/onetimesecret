// src/tests/apps/admin/AdminDomainDnsDetails.spec.ts

import AdminDomainDnsDetails from '@/apps/admin/components/AdminDomainDnsDetails.vue';
import type {
  ColonelDomainCluster,
  ColonelDomainDetailRecord,
} from '@/schemas/api/internal/responses/colonel-domains';
import {
  colonelDomainClusterSchema,
  colonelDomainDetailRecordSchema,
} from '@/schemas/api/internal/responses/colonel-domains';
import { setDomainValidationStrategy } from '@tests/support/domainValidationStrategy';
import { mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

// The Colonel DNS panel is what an operator reads out to a customer, so its
// address record has to match the customer pages: the Approximated proxy only
// when the strategy routes through it. The proxy fields stay configured after
// a move to caddy_on_demand (the orphaned-vhost chore needs them), which is
// exactly when showing them would send a new domain to the wrong place.

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: (key: string) => key }),
}));

const mockCanonicalDomain = ref('secrets.example.com');
const mockSiteHost = ref('host.example.com');

vi.mock('@/shared/stores/bootstrapStore', () => ({
  useBootstrapStore: () => ({
    canonical_domain: mockCanonicalDomain,
    site_host: mockSiteHost,
  }),
}));

vi.mock('pinia', async (importOriginal) => ({
  ...(await importOriginal<typeof import('pinia')>()),
  storeToRefs: (store: Record<string, unknown>) => store,
}));

// Bootstrap-level strategy, read only when the response carries no cluster.
vi.mock('@/utils/features', async (importOriginal) => {
  const { featuresForStrategy } = await import('@tests/support/domainValidationStrategy');
  return featuresForStrategy(await importOriginal<typeof import('@/utils/features')>());
});

const PROXY_IP = '192.0.2.10';
const PROXY_HOST = 'proxy.approximated.example';

// Parsed through the real schema, as the Colonel API client does.
const cluster = (validation_strategy: string, overrides: object = {}): ColonelDomainCluster =>
  colonelDomainClusterSchema.parse({
    type: validation_strategy,
    proxy_ip: PROXY_IP,
    proxy_host: PROXY_HOST,
    proxy_name: 'proxy',
    vhost_target: 'target.example.net',
    validation_strategy,
    ...overrides,
  });

const record = (overrides: Partial<ColonelDomainDetailRecord> = {}) =>
  ({
    extid: 'dm-test-extid',
    display_domain: 'secrets.customer.example',
    base_domain: 'customer.example',
    trd: 'secrets',
    is_apex: false,
    txt_validation_host: '_onetime-challenge-abc.secrets',
    txt_validation_value: 'challenge-value',
    ...overrides,
  }) as ColonelDomainDetailRecord;

const apexRecord = () => record({ display_domain: 'customer.example', trd: '', is_apex: true });

function mountPanel(r: ColonelDomainDetailRecord, c: ColonelDomainCluster) {
  const wrapper = mount(AdminDomainDnsDetails, {
    props: { record: r, cluster: c },
    global: {
      stubs: {
        OIcon: true,
        DetailField: {
          name: 'DetailField',
          props: ['label', 'value', 'appendix'],
          template:
            '<div class="detail-field" :data-label="label" :data-value="value" :data-appendix="appendix" />',
        },
      },
    },
  });
  const step = wrapper.find('[data-testid="dns-address-step"]');
  const field = (label: string) => step.find(`[data-label="${label}"]`);
  return {
    wrapper,
    heading: wrapper.find('[data-testid="dns-address-heading"]').text(),
    type: field('web.COMMON.type').attributes('data-value'),
    host: field('web.COMMON.host').attributes('data-value'),
    appendix: field('web.COMMON.host').attributes('data-appendix'),
    target: field('web.COMMON.value').attributes('data-value'),
    apexNote: wrapper.find('[data-testid="dns-apex-note"]').exists(),
  };
}

describe('AdminDomainDnsDetails', () => {
  beforeEach(() => {
    mockCanonicalDomain.value = 'secrets.example.com';
    mockSiteHost.value = 'host.example.com';
    setDomainValidationStrategy('approximated');
  });

  it('always shows the TXT ownership record', () => {
    const { wrapper } = mountPanel(record(), cluster('caddy_on_demand'));
    const values = wrapper.findAll('.detail-field').map((f) => f.attributes('data-value'));

    expect(values).toContain('TXT');
    expect(values).toContain('_onetime-challenge-abc.secrets');
    expect(values).toContain('challenge-value');
  });

  // The record name is txt_validation_record, the A-label name the server
  // queries, as a host relative to the zone (the value is what gets copied).
  describe('TXT record name', () => {
    const idnRecord = (overrides: Partial<ColonelDomainDetailRecord> = {}) =>
      record({
        display_domain: 'bücher.customer.example',
        trd: 'bücher',
        txt_validation_host: '_onetime-challenge-abc1234.xn--bcher-kva',
        txt_validation_record: '_onetime-challenge-abc1234.xn--bcher-kva.customer.example',
        txt_validation_record_display: '_onetime-challenge-abc1234.bücher.customer.example',
        ...overrides,
      });
    const txtHost = (wrapper: ReturnType<typeof mountPanel>['wrapper']) => {
      const field = wrapper.findAll('[data-label="web.COMMON.host"]')[0];
      return { host: field.attributes('data-value'), zone: field.attributes('data-appendix') };
    };
    const hint = '[data-testid="dns-txt-display-name"]';

    it('Unicode subdomain: the A-label host, with the display spelling as a hint', () => {
      const { wrapper } = mountPanel(idnRecord(), cluster('caddy_on_demand'));

      expect(txtHost(wrapper)).toEqual({
        host: '_onetime-challenge-abc1234.xn--bcher-kva',
        zone: '.customer.example',
      });
      expect(wrapper.find(hint).text()).toContain('web.admin.domains.dns.displayNameHint');
      expect(wrapper.find(`${hint} span`).text()).toBe(
        '_onetime-challenge-abc1234.bücher.customer.example'
      );
    });

    it('a host stored as typed by an earlier version: still the A-label host', () => {
      const { wrapper } = mountPanel(
        idnRecord({ txt_validation_host: '_onetime-challenge-abc1234.bücher' }),
        cluster('approximated')
      );

      expect(txtHost(wrapper).host).toBe('_onetime-challenge-abc1234.xn--bcher-kva');
    });

    it('ASCII name: no hint', () => {
      const { wrapper } = mountPanel(
        record({
          txt_validation_record: '_onetime-challenge-abc.secrets.customer.example',
          txt_validation_record_display: '_onetime-challenge-abc.secrets.customer.example',
        }),
        cluster('approximated')
      );

      expect(txtHost(wrapper)).toEqual({
        host: '_onetime-challenge-abc.secrets',
        zone: '.customer.example',
      });
      expect(wrapper.find(hint).exists()).toBe(false);
    });

    it('no txt_validation_record: the stored host and base domain, no hint', () => {
      const { wrapper } = mountPanel(
        idnRecord({ txt_validation_record: null }),
        cluster('approximated')
      );

      expect(txtHost(wrapper)).toEqual({
        host: '_onetime-challenge-abc1234.xn--bcher-kva',
        zone: '.customer.example',
      });
      expect(wrapper.find(hint).exists()).toBe(false);
    });

    it('no base domain and no record name: no zone', () => {
      const { wrapper } = mountPanel(record({ base_domain: null }), cluster('approximated'));

      expect(txtHost(wrapper)).toEqual({ host: '_onetime-challenge-abc.secrets', zone: undefined });
    });
  });

  // ADR-015: the record says when the domain has its own strategy.
  describe('own-strategy note', () => {
    const note = '[data-testid="dns-own-strategy-note"]';

    it('is shown for a domain with its own strategy', () => {
      const parsed = colonelDomainDetailRecordSchema.parse({
        domain_id: 'd1',
        extid: 'dm-test-extid',
        display_domain: 'secrets.customer.example',
        verification_state: 'verified',
        verified: true,
        resolving: true,
        ready: true,
        validation_strategy: 'caddy_on_demand',
        validation_strategy_overridden: true,
      });
      const { wrapper } = mountPanel(
        { ...record(), ...parsed } as ColonelDomainDetailRecord,
        cluster('caddy_on_demand')
      );

      expect(parsed.validation_strategy).toBe('caddy_on_demand');
      expect(parsed.validation_strategy_overridden).toBe(true);
      expect(wrapper.find(note).exists()).toBe(true);
    });

    it('is not shown otherwise', () => {
      expect(mountPanel(record(), cluster('approximated')).wrapper.find(note).exists()).toBe(false);
    });
  });

  it('ignores dns_target under approximated', () => {
    const target = { dns_target_host: 'edge.example.net', dns_target_ip: '198.51.100.7' };

    expect(mountPanel(record(), cluster('approximated', target)).target).toBe(PROXY_HOST);
    expect(mountPanel(apexRecord(), cluster('approximated', target)).target).toBe(PROXY_IP);
  });

  describe('approximated', () => {
    it('points a subdomain at the proxy host with a CNAME', () => {
      const panel = mountPanel(record(), cluster('approximated'));

      expect(panel.heading).toBe('web.admin.domains.dns.cnameStep');
      expect(panel.type).toBe('CNAME');
      expect(panel.host).toBe('secrets');
      expect(panel.appendix).toBe('.customer.example');
      expect(panel.target).toBe(PROXY_HOST);
      expect(panel.apexNote).toBe(false);
    });

    it('points an apex at the proxy IP with an A record', () => {
      const panel = mountPanel(apexRecord(), cluster('approximated'));

      expect(panel.heading).toBe('web.admin.domains.dns.aStep');
      expect(panel.type).toBe('A');
      expect(panel.host).toBe('@');
      expect(panel.target).toBe(PROXY_IP);
      expect(panel.apexNote).toBe(false);
    });
  });

  // Proxy fields populated on purpose: the state right after a cutover.
  describe.each(['caddy_on_demand', 'passthrough'])('%s', (strategy) => {
    it('points a subdomain at this install with a CNAME', () => {
      const panel = mountPanel(record(), cluster(strategy));

      expect(panel.heading).toBe('web.admin.domains.dns.cnameStepInstall');
      expect(panel.type).toBe('CNAME');
      expect(panel.host).toBe('secrets');
      expect(panel.target).toBe('secrets.example.com');
    });

    it('points an apex at this install with ALIAS / ANAME and explains the alternative', () => {
      const panel = mountPanel(apexRecord(), cluster(strategy));

      expect(panel.heading).toBe('web.admin.domains.dns.aliasStepInstall');
      expect(panel.type).toBe('ALIAS / ANAME');
      expect(panel.host).toBe('@');
      expect(panel.target).toBe('secrets.example.com');
      expect(panel.apexNote).toBe(true);
    });

    it('points at the configured dns_target: CNAME to the host, A record to the address', () => {
      const target = { dns_target_host: 'edge.example.net', dns_target_ip: '198.51.100.7' };
      const sub = mountPanel(record(), cluster(strategy, target));
      const apex = mountPanel(apexRecord(), cluster(strategy, target));

      expect(sub.type).toBe('CNAME');
      expect(sub.target).toBe('edge.example.net');
      expect(apex.heading).toBe('web.admin.domains.dns.aStepInstall');
      expect(apex.type).toBe('A');
      expect(apex.target).toBe('198.51.100.7');
      expect(apex.apexNote).toBe(false);
    });

    it('uses ALIAS / ANAME to the configured host for an apex when no address is set', () => {
      const panel = mountPanel(apexRecord(), cluster(strategy, { dns_target_host: 'edge.example.net' }));

      expect(panel.heading).toBe('web.admin.domains.dns.aliasStepInstall');
      expect(panel.target).toBe('edge.example.net');
    });

    it('never renders the Approximated proxy IP or host, or the proxy wording', () => {
      for (const r of [record(), apexRecord()]) {
        const { wrapper, heading } = mountPanel(r, cluster(strategy));

        expect(wrapper.html()).not.toContain(PROXY_IP);
        expect(wrapper.html()).not.toContain(PROXY_HOST);
        expect(['web.admin.domains.dns.aStep', 'web.admin.domains.dns.cnameStep']).not.toContain(
          heading
        );
      }
    });

    it('falls back to the site host when there is no canonical domain', () => {
      mockCanonicalDomain.value = '';

      expect(mountPanel(record(), cluster(strategy)).target).toBe('host.example.com');
    });
  });

  it('does not show an empty proxy value on a fresh caddy_on_demand install', () => {
    const panel = mountPanel(
      apexRecord(),
      cluster('caddy_on_demand', { proxy_ip: null, proxy_host: null })
    );

    expect(panel.target).toBe('secrets.example.com');
  });

  it('uses the bootstrap strategy when the response has no cluster', () => {
    setDomainValidationStrategy('caddy_on_demand');

    expect(mountPanel(record(), null).target).toBe('secrets.example.com');
  });

  it('keeps validation_strategy through the cluster schema', () => {
    expect(cluster('caddy_on_demand')?.validation_strategy).toBe('caddy_on_demand');
  });
});

// The address record name in A-label form (display_domain_ascii), as on the
// customer page; the typed spelling is a hint below it.
describe('AdminDomainDnsDetails address record name', () => {
  beforeEach(() => {
    mockCanonicalDomain.value = 'secrets.example.com';
    mockSiteHost.value = 'host.example.com';
    setDomainValidationStrategy('approximated');
  });

  const hint = '[data-testid="dns-address-display-name"]';

  it('Unicode subdomain: the A-label host, with the typed spelling as a hint', () => {
    const panel = mountPanel(
      record({
        display_domain: 'bücher.customer.example',
        display_domain_ascii: 'xn--bcher-kva.customer.example',
        trd: 'bücher',
      }),
      cluster('approximated')
    );

    expect(panel.host).toBe('xn--bcher-kva');
    expect(panel.appendix).toBe('.customer.example');
    expect(panel.wrapper.find(hint).text()).toContain('web.admin.domains.dns.displayNameHint');
    expect(panel.wrapper.find(`${hint} span`).text()).toBe('bücher.customer.example');
  });

  it("Unicode apex: '@' and the A-label zone", () => {
    const panel = mountPanel(
      record({
        display_domain: 'bücher.de',
        display_domain_ascii: 'xn--bcher-kva.de',
        base_domain: 'bücher.de',
        trd: '',
        is_apex: true,
      }),
      cluster('caddy_on_demand')
    );

    expect(panel.host).toBe('@');
    expect(panel.appendix).toBe('xn--bcher-kva.de');
    expect(panel.wrapper.find(`${hint} span`).text()).toBe('bücher.de');
  });

  it('ASCII name: no hint', () => {
    const panel = mountPanel(
      record({ display_domain_ascii: 'secrets.customer.example' }),
      cluster('approximated')
    );

    expect(panel.host).toBe('secrets');
    expect(panel.wrapper.find(hint).exists()).toBe(false);
  });

  it('no display_domain_ascii: the typed trd and base domain, no hint', () => {
    const panel = mountPanel(
      record({ display_domain: 'bücher.customer.example', trd: 'bücher' }),
      cluster('approximated')
    );

    expect(panel.host).toBe('bücher');
    expect(panel.appendix).toBe('.customer.example');
    expect(panel.wrapper.find(hint).exists()).toBe(false);
  });
});

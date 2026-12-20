// src/tests/apps/admin/useAdminDomains.spec.ts

import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const mockApi = {
  get: vi.fn(),
  post: vi.fn(),
  put: vi.fn(),
  delete: vi.fn(),
};

vi.mock('@/shared/composables/useApi', () => ({
  useApi: () => mockApi,
}));

import { useAdminDomains } from '@/apps/admin/stores/useAdminDomains';

function domainRow(overrides: Record<string, unknown> = {}) {
  return {
    domain_id: 'cd1',
    extid: 'cd_abc123',
    display_domain: 'secrets.example.com',
    base_domain: 'example.com',
    subdomain: 'secrets',
    status: null,
    verified: true,
    resolving: true,
    verification_state: 'verified',
    ready: true,
    created: 1700000000,
    updated: 1700003600,
    org_id: 'org1',
    org_name: 'Acme',
    brand: { name: 'Acme', tagline: null, homepage_url: null },
    homepage_config: null,
    api_config: null,
    has_logo: false,
    has_icon: false,
    logo_url: null,
    icon_url: null,
    ...overrides,
  };
}

function domainsPayload() {
  return {
    shrimp: '',
    record: {},
    details: {
      domains: [domainRow()],
      pagination: { page: 1, per_page: 50, total_count: 1, total_pages: 1 },
    },
  };
}

describe('useAdminDomains', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
  });

  afterEach(() => {
    vi.clearAllMocks();
  });

  it('uses a unique store id', () => {
    expect(useAdminDomains().$id).toBe('adminDomains');
  });

  it('fetches the domains endpoint and maps the page via its own selector', async () => {
    mockApi.get.mockResolvedValue({ data: domainsPayload() });
    const store = useAdminDomains();

    await store.fetchPage(1);

    expect(mockApi.get).toHaveBeenCalledWith('/api/colonel/domains', {
      params: { page: 1, per_page: 50 },
    });
    expect(store.domains).toHaveLength(1);
    expect(store.domains[0].display_domain).toBe('secrets.example.com');
    expect(store.domains[0].created).toBeInstanceOf(Date);
    expect(store.pagination?.total_count).toBe(1);
  });

  it('clears rows and rethrows on a network failure', async () => {
    mockApi.get.mockRejectedValue(new Error('Network Error'));
    const store = useAdminDomains();

    await expect(store.fetchPage(1)).rejects.toThrow('Network Error');
    expect(store.domains).toEqual([]);
    expect(store.pagination).toBeNull();
    expect(store.error).toBeInstanceOf(Error);
  });

  it('$reset restores initial state', async () => {
    mockApi.get.mockResolvedValue({ data: domainsPayload() });
    const store = useAdminDomains();
    await store.fetchPage(1);
    expect(store.domains).toHaveLength(1);

    store.$reset();

    expect(store.domains).toEqual([]);
    expect(store.pagination).toBeNull();
    expect(store.page).toBe(1);
  });

  it('preserves unknown SSL and resolving values from a verify response', async () => {
    mockApi.post.mockResolvedValue({
      data: {
        shrimp: '',
        record: {
          domain_id: 'cd1',
          extid: 'cd_abc123',
          display_domain: 'secrets.example.com',
          verification_state: 'verified',
          verified: true,
          verified_by_override: false,
          resolving: true,
          ready: true,
          updated: 1700003600,
        },
        details: {
          previous_state: 'verified',
          current_state: 'verified',
          changed: false,
          dns_validated: true,
          dns_indeterminate: false,
          dns_message: 'TXT record validated',
          dns_outcome: 'validated',
          ssl_ready: null,
          is_resolving: null,
          error: null,
          message: 'Domain verification completed',
        },
      },
    });
    const store = useAdminDomains();

    const details = await store.verify('cd_abc123');

    expect(details?.ssl_ready).toBeNull();
    expect(details?.is_resolving).toBeNull();
  });

  describe('per-domain config operations', () => {
    const EXTID = 'cd_abc123';
    const CONFIGS_URL = `/api/colonel/domains/${EXTID}/configs`;

    const envelopeRecord = () => ({
      domain_id: 'cd1',
      extid: EXTID,
      display_domain: 'secrets.example.com',
    });

    const signinConfig = () => ({
      domain_id: 'cd1',
      enabled: true,
      signin_enabled: true,
      email_auth_enabled: false,
      sso_enabled: false,
      restrict_to: null,
      related_origins: [],
      created: 1700000000,
      updated: 1700003600,
    });

    function configsPayload() {
      return {
        shrimp: '',
        record: envelopeRecord(),
        details: {
          configs: {
            signin: { exists: true, config: signinConfig() },
            signup: { exists: false, config: null },
            homepage: { exists: false, config: null },
            api: { exists: false, config: null },
            incoming: { exists: false, config: null },
            sso: { exists: false, config: null },
            mailer: { exists: false, config: null },
          },
        },
      };
    }

    it('fetchConfigs GETs the configs subresource and returns the details', async () => {
      mockApi.get.mockResolvedValue({ data: configsPayload() });
      const store = useAdminDomains();

      const details = await store.fetchConfigs(EXTID);

      expect(mockApi.get).toHaveBeenCalledWith(CONFIGS_URL);
      expect(details?.configs.signin.exists).toBe(true);
      expect(details?.configs.signin.config?.signin_enabled).toBe(true);
      expect(details?.configs.signup.config).toBeNull();
    });

    it('upsertConfig PUTs the kind with the caller-provided body verbatim', async () => {
      mockApi.put.mockResolvedValue({
        data: {
          shrimp: '',
          record: envelopeRecord(),
          details: { kind: 'signin', outcome: 'updated', config: signinConfig() },
        },
      });
      const store = useAdminDomains();

      const details = await store.upsertConfig(
        EXTID,
        'signin',
        { enabled: true, restrict_to: null },
        'example.com:signin'
      );

      // The composed confirmation token rides X-OTS-Confirm (#4326), never the
      // URL: the hostname half is what a scraped-URL replay does not have.
      expect(mockApi.put).toHaveBeenCalledWith(
        `${CONFIGS_URL}/signin`,
        { enabled: true, restrict_to: null },
        { headers: { 'X-OTS-Confirm': encodeURIComponent('example.com:signin') } }
      );
      expect(details?.outcome).toBe('updated');
      expect(details?.kind).toBe('signin');
    });

    it('deleteConfig DELETEs the kind and returns the ack details', async () => {
      mockApi.delete.mockResolvedValue({
        data: {
          shrimp: '',
          record: envelopeRecord(),
          details: { kind: 'mailer', deleted: true },
        },
      });
      const store = useAdminDomains();

      const details = await store.deleteConfig(EXTID, 'mailer', 'example.com:mailer');

      expect(mockApi.delete).toHaveBeenCalledWith(`${CONFIGS_URL}/mailer`, {
        headers: { 'X-OTS-Confirm': encodeURIComponent('example.com:mailer') },
      });
      expect(details?.deleted).toBe(true);
    });

    it('ensureConfigs POSTs dry_run explicitly from the options', async () => {
      mockApi.post.mockResolvedValue({
        data: {
          shrimp: '',
          record: envelopeRecord(),
          details: {
            dry_run: true,
            created: ['signup', 'api'],
            existing: ['signin'],
            skipped: [
              { kind: 'sso', reason: 'requires_credentials' },
              { kind: 'mailer', reason: 'requires_credentials' },
            ],
          },
        },
      });
      const store = useAdminDomains();

      const details = await store.ensureConfigs(EXTID, { dryRun: true });

      expect(mockApi.post).toHaveBeenCalledWith(`${CONFIGS_URL}/ensure`, { dry_run: true });
      expect(details?.dry_run).toBe(true);
      expect(details?.created).toEqual(['signup', 'api']);
    });

    it('resolves null when a 2xx config ack fails the contract', async () => {
      mockApi.put.mockResolvedValue({
        data: { shrimp: '', record: envelopeRecord(), details: { bogus: true } },
      });
      const store = useAdminDomains();

      const details = await store.upsertConfig(EXTID, 'api', { enabled: true });

      expect(details).toBeNull();
    });

    // The kind fields are z.enum tripwires (not bare strings): a backend
    // regression echoing an unexpected slug must fail gracefulParse, not flow
    // into UI logic silently.

    it('resolves null when an ensure ack carries an unknown kind slug', async () => {
      mockApi.post.mockResolvedValue({
        data: {
          shrimp: '',
          record: envelopeRecord(),
          details: { dry_run: true, created: ['telemetry'], existing: [], skipped: [] },
        },
      });
      const store = useAdminDomains();

      const details = await store.ensureConfigs(EXTID, { dryRun: true });

      expect(details).toBeNull();
    });

    it('resolves null when a delete ack carries an unknown kind slug', async () => {
      mockApi.delete.mockResolvedValue({
        data: {
          shrimp: '',
          record: envelopeRecord(),
          details: { kind: 'telemetry', deleted: true },
        },
      });
      const store = useAdminDomains();

      const details = await store.deleteConfig(EXTID, 'mailer');

      expect(details).toBeNull();
    });

    it('resolves null when an upsert ack echoes a non-editable kind', async () => {
      // PUT is gated to the five editable kinds server-side (sso/mailer 422),
      // so an sso echo can only be a backend regression.
      mockApi.put.mockResolvedValue({
        data: {
          shrimp: '',
          record: envelopeRecord(),
          details: { kind: 'sso', outcome: 'updated', config: signinConfig() },
        },
      });
      const store = useAdminDomains();

      const details = await store.upsertConfig(EXTID, 'signin', { enabled: true });

      expect(details).toBeNull();
    });
  });

  describe('validation strategy', () => {
    const EXTID = 'cd_abc123';
    const DETAIL_URL = `/api/colonel/domains/${EXTID}`;
    const STRATEGY_URL = `${DETAIL_URL}/strategy`;

    const detailRecord = () => ({
      domain_id: 'cd1',
      extid: EXTID,
      display_domain: 'secrets.example.com',
      verification_state: 'verified',
      verified: true,
      resolving: true,
      ready: true,
      validation_strategy: 'approximated',
      validation_strategy_overridden: false,
    });

    const validation = () => ({
      strategy: {
        effective: 'approximated',
        source: 'install',
        override: null,
        stored: null,
        stored_ignored: false,
        install: 'approximated',
        install_allows_override: true,
        choices: ['approximated', 'caddy_on_demand'],
      },
      ownership: {
        verified: true,
        by_override: false,
        txt_pass_at: 1700000000,
        unconfirmed_since: null,
      },
      routing: {
        resolving: true,
        vhost_status: 'ACTIVE_SSL',
        vhost_status_message: null,
        vhost_fetch_failed_at: null,
      },
      certificate: { ready: true, certificate_obtained_since_probe: null },
    });

    const strategyDetails = (overrides: Record<string, unknown> = {}) => ({
      status: 'planned',
      refused: false,
      previous: null,
      requested: 'caddy_on_demand',
      effective_before: 'approximated',
      effective_after: 'caddy_on_demand',
      install_strategy: 'approximated',
      dry_run: true,
      cluster: { proxy_ip: '203.0.113.5' },
      validation: validation(),
      ...overrides,
    });

    it('fetchDetail returns the validation read-out', async () => {
      mockApi.get.mockResolvedValue({
        data: {
          shrimp: '',
          record: detailRecord(),
          details: { cluster: { proxy_ip: '203.0.113.5' }, validation: validation() },
        },
      });
      const store = useAdminDomains();

      const detail = await store.fetchDetail(EXTID);

      expect(mockApi.get).toHaveBeenCalledWith(DETAIL_URL);
      expect(detail?.validation?.strategy.effective).toBe('approximated');
      expect(detail?.validation?.ownership.txt_pass_at).toBe(1700000000);
    });

    it('fetchDetail reports a null validation when an older server omits it', async () => {
      mockApi.get.mockResolvedValue({
        data: { shrimp: '', record: detailRecord(), details: { cluster: null } },
      });
      const store = useAdminDomains();

      const detail = await store.fetchDetail(EXTID);

      expect(detail).not.toBeNull();
      expect(detail?.validation).toBeNull();
    });

    it('setStrategy previews with an explicit dry run and no confirm header', async () => {
      mockApi.post.mockResolvedValue({
        data: { shrimp: '', record: detailRecord(), details: strategyDetails() },
      });
      const store = useAdminDomains();

      const details = await store.setStrategy(EXTID, { strategy: 'caddy_on_demand', dryRun: true });

      expect(mockApi.post).toHaveBeenCalledWith(
        STRATEGY_URL,
        { strategy: 'caddy_on_demand', dry_run: true },
        undefined
      );
      expect(details?.status).toBe('planned');
      expect(details?.effective_after).toBe('caddy_on_demand');
    });

    it('setStrategy applies with the confirm header and allow_unconfirmed when set', async () => {
      mockApi.post.mockResolvedValue({
        data: {
          shrimp: '',
          record: detailRecord(),
          details: strategyDetails({ status: 'changed', dry_run: false }),
        },
      });
      const store = useAdminDomains();

      const details = await store.setStrategy(EXTID, {
        strategy: 'caddy_on_demand',
        dryRun: false,
        allowUnconfirmed: true,
        confirm: 'secrets.example.com',
      });

      expect(mockApi.post).toHaveBeenCalledWith(
        STRATEGY_URL,
        { strategy: 'caddy_on_demand', dry_run: false, allow_unconfirmed: true },
        { headers: { 'X-OTS-Confirm': 'secrets.example.com' } }
      );
      expect(details?.status).toBe('changed');
      expect(details?.dry_run).toBe(false);
    });

    it('setStrategy sends a null strategy to clear the override', async () => {
      mockApi.post.mockResolvedValue({
        data: {
          shrimp: '',
          record: detailRecord(),
          details: strategyDetails({ requested: null, effective_after: 'approximated' }),
        },
      });
      const store = useAdminDomains();

      await store.setStrategy(EXTID, { strategy: null, dryRun: true });

      expect(mockApi.post).toHaveBeenCalledWith(
        STRATEGY_URL,
        { strategy: null, dry_run: true },
        undefined
      );
    });

    it('setStrategy returns a refusal as data', async () => {
      mockApi.post.mockResolvedValue({
        data: {
          shrimp: '',
          record: detailRecord(),
          details: strategyDetails({ status: 'unconfirmed', refused: true }),
        },
      });
      const store = useAdminDomains();

      const details = await store.setStrategy(EXTID, { strategy: 'caddy_on_demand', dryRun: true });

      expect(details?.status).toBe('unconfirmed');
      expect(details?.refused).toBe(true);
    });

    it('setStrategy resolves null when a 2xx ack fails the contract', async () => {
      mockApi.post.mockResolvedValue({
        data: { shrimp: '', record: detailRecord(), details: { bogus: true } },
      });
      const store = useAdminDomains();

      const details = await store.setStrategy(EXTID, { strategy: 'caddy_on_demand', dryRun: true });

      expect(details).toBeNull();
    });
  });
});

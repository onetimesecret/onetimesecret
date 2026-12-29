// src/tests/stores/domainsStore.spec.ts

import { requestInterceptor, SESSION_ACTIVITY_HEADER } from '@/plugins/axios/interceptors';
import { useDomainsStore } from '@/shared/stores/domainsStore';
import type { AxiosInstance } from 'axios';
import AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { mockCustomBrandingRed as mockCustomBranding } from '../fixtures/domainBranding.fixture';
import {
  mockDomains,
  mockDomainsRaw,
  newDomainData,
  newDomainDataRaw,
} from '../fixtures/domains.fixture';
import { setupTestPinia } from '../setup';

describe('domainsStore', () => {
  let api: AxiosInstance;
  let axiosMock: AxiosMockAdapter;
  let store: ReturnType<typeof useDomainsStore>;

  beforeEach(async () => {
    const { api: instance, axiosMock: mock } = await setupTestPinia();
    api = instance;
    axiosMock = mock!;
    store = useDomainsStore();
  });

  afterEach(() => {
    axiosMock.reset();
    vi.clearAllMocks();
  });

  it('distinguishes a malformed sender confirmation from an absent configuration', async () => {
    const url = '/api/domains/dm-ext-123/email-config';
    axiosMock.onGet(url).replyOnce(200, { record: {} }).onGet(url).replyOnce(404);
    await expect(store.getEmailConfig('dm-ext-123', { strict: true })).rejects.toThrow();
    await expect(store.getEmailConfig('dm-ext-123', { strict: true })).resolves.toBeNull();
  });

  describe('Initialization', () => {
    // V3 wire format: Unix epoch seconds for timestamps
    const mockNewDomainRaw = {
      created: 1735681545,     // Unix epoch seconds
      updated: 1735681545,
      domainid: 'domain-123',
      extid: 'dm-ext-123',
      custid: 'cust-123',
      display_domain: 'example.com',
      base_domain: 'example.com',
      subdomain: '',
      trd: '',
      tld: 'com',
      sld: 'example',
      txt_validation_host: '_validate.example.com',
      txt_validation_value: 'validate123',
      is_apex: false,
      verified: false,
      brand: {
        primary_color: '#3B82F6',
        font_family: 'sans',
        corner_style: 'rounded',
        button_text_light: false,
        locale: 'en',
        notify_enabled: false,
        passphrase_required: false,
      },
      vhost: {},
    };

    it('should add a new domain', async () => {
      axiosMock.onPost('/api/domains/add').reply(200, {
        record: mockNewDomainRaw,
        details: { domain_context: 'example.com' },
      });

      const result = await store.addDomain('example.com');

      // After parse, timestamps become Dates — check structural match
      expect(result.record.domainid).toBe('domain-123');
      expect(result.record.created).toBeInstanceOf(Date);
      expect(result.details?.domain_context).toBe('example.com');

      expect(store.domains).toHaveLength(1);
      expect(store.domains[0].domainid).toBe('domain-123');

      expect(JSON.parse(axiosMock.history.post[0].data)).toEqual({
        domain: 'example.com',
      });
    });
  });

  describe('Domain Operations', () => {
    it('should add a new domain (schema validation issues)', async () => {
      axiosMock.onPost('/api/domains/add').reply(200, {
        record: newDomainDataRaw,
        details: { domain_context: newDomainData.display_domain },
      });

      const result = await store.addDomain(newDomainData.display_domain);
      expect(result.record.domainid).toBe(newDomainData.domainid);
      expect(result.record.created).toBeInstanceOf(Date);
      expect(result.details?.domain_context).toBe(newDomainData.display_domain);
    });

    it('should refresh domain records (schema validation issues)', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords();

      expect(store.records).toHaveLength(Object.keys(mockDomainsRaw).length);
      expect(store.recordCount()).toBe(Object.keys(mockDomainsRaw).length);

      // After parse, timestamps are Dates
      expect(store.domains[0].created).toBeInstanceOf(Date);
    });

    // RISK-2026-09-19-04: a read no person asked for (the verify page's
    // status poll) must not count as session activity. The app's request
    // interceptor writes the header from the per-request `passive` option.
    describe('getDomain session activity', () => {
      const domainRaw = mockDomainsRaw['domain-1'];
      const url = `/api/domains/${domainRaw.extid}`;
      let interceptorId: number;

      const declarations = () =>
        axiosMock.history.get.map(
          (request) =>
            (request.headers as Record<string, unknown> | undefined)?.[SESSION_ACTIVITY_HEADER]
        );

      beforeEach(() => {
        interceptorId = api.interceptors.request.use(requestInterceptor);
        axiosMock.onGet(url).reply(200, { record: domainRaw, details: {} });
      });

      afterEach(() => {
        api.interceptors.request.eject(interceptorId);
      });

      it('reads a domain with an ordinary request by default', async () => {
        const result = await store.getDomain(domainRaw.extid as string);

        expect(result.record.extid).toBe(domainRaw.extid);
        expect(declarations()).toEqual([undefined]);
      });

      it('declares a background read passive, for that request only', async () => {
        await store.getDomain(domainRaw.extid as string, { passive: true });
        await store.getDomain(domainRaw.extid as string);

        expect(declarations()).toEqual(['passive', undefined]);
      });
    });

    it('should update domain branding', async () => {
      const domain = mockDomains['domain-1'];
      const domainRaw = mockDomainsRaw['domain-1'];
      const brandUpdate = { brand: mockCustomBranding };

      // Mock response uses raw wire format
      axiosMock.onPut(`/api/domains/${domain.extid}/brand`).reply(200, {
        record: {
          ...domainRaw,
          brand: mockCustomBranding,
        },
      });

      store.records = [domain];

      await store.updateDomainBrand(domain.extid, brandUpdate);
    });

    it('should delete a domain', async () => {
      const domain = mockDomains['domain-1'];
      store.records = [domain];

      // Fix: Use extid instead of display_domain
      axiosMock.onPost(`/api/domains/${domain.extid}/remove`).reply(200);

      await store.deleteDomain(domain.extid);
      expect(store.domains).toHaveLength(0);
    });

    it('should update brand settings and validate response format', async () => {
      const domain = mockDomains['domain-1'];
      const newSettings = {
        primary_color: '#ff0000',
        font_family: 'sans',
      } as const;

      // Mock the exact response format expected by the brandSettings schema
      axiosMock.onPut(`/api/domains/${domain.extid}/brand`).reply(200, {
        // This shape matches what the schema expects directly
        record: {
          ...mockCustomBranding,
          ...newSettings,
        },
      });

      const result = await store.updateBrandSettings(domain.extid, newSettings);

      // Update assertion to match actual response shape
      expect(result.record).toMatchObject(newSettings);
    });

    /**
     * The issue here is that `updateBrandSettings` doesn't update the store state -
     * it only makes the API call and returns the result. Looking at the store
     * implementation, there are two different functions:
     *
     * 1. `updateBrandSettings` - makes API call, returns result, doesn't update store
     * 2. `updateDomainBrand` - makes API call AND updates the store state
     *
     * There are a few problems with this test:
     *
     * 1. `store.domains = [domain]` doesn't work (should be `store.records = [domain]`)
     * 2. `updateBrandSettings` doesn't update the store state
     * 3. The mock response format is wrong for `updateBrandSettings`
     *
     * Looking at the test name "should update brand settings in store state", it seems like either:
     * - The test should use `updateDomainBrand` instead of `updateBrandSettings`
     * - Or the test shouldn't expect store state to be updated
     *
     */
    it.skip('should update brand settings in store state', async () => {
      const domain = mockDomains['domain-1'];
      const newSettings = {
        primary_color: '#ff0000',
        font_family: 'sans',
      } as const;

      store.records = [domain]; // Set initial state

      axiosMock.onPut(`/api/domains/${domain.extid}/brand`).reply(200, {
        record: {
          ...domain,
          brand: {
            ...mockCustomBranding,
            ...newSettings,
          },
        },
      });

      await store.updateBrandSettings(domain.extid, newSettings);

      // Verify store state was updated
      const updatedDomain = store.domains.find((d) => d.extid === domain.extid);
      expect(updatedDomain?.brand).toMatchObject(newSettings);
    });
  });

  describe('Error Handling', () => {
    it('should handle network errors gracefully', async () => {
      axiosMock.onGet('/api/domains').networkError();

      // refreshRecords catches errors internally (does not throw)
      await expect(store.refreshRecords()).resolves.toBeUndefined();

      // A failed fetch does not count as loaded, so the next refresh retries.
      expect(store.isLoaded).toBe(false);
      await store.refreshRecords();
      expect(axiosMock.history.get).toHaveLength(2);
    });

    it('should handle validation errors gracefully', async () => {
      const consoleSpy = vi.spyOn(console, 'error').mockImplementation(() => {});

      axiosMock.onGet('/api/domains').reply(200, {
        records: [{ invalid_field: true }],
      });

      // refreshRecords completes without throwing
      await expect(store.refreshRecords()).resolves.toBeUndefined();

      // Store degrades to empty state on parse failure
      expect(store.records).toEqual([]);
      expect(store.recordCount()).toBe(0);

      // gracefulParse reports via console.error in test env
      expect(consoleSpy).toHaveBeenCalledWith(
        expect.stringContaining('Schema validation failed'),
        expect.any(Array)
      );

      consoleSpy.mockRestore();
    });

    it('should handle permission errors', async () => {
      const domain = mockDomains['domain-1'];
      axiosMock.onPost(`/api/domains/${domain.extid}/remove`).reply(403);

      // Expect raw AxiosError, not ApplicationError
      await expect(store.deleteDomain(domain.extid)).rejects.toThrow();
    });

    it('should maintain state consistency during errors', async () => {
      const domain = mockDomains['domain-1'];
      store.records = [domain];

      axiosMock.onPut(`/api/domains/${domain.extid}/brand`).networkError();

      await expect(
        store.updateDomainBrand(domain.extid, { brand: mockCustomBranding })
      ).rejects.toThrow();

      expect(store.records).toEqual([domain]);
    });
  });

  describe('State Management', () => {
    it('should prevent duplicate refreshes when initialized', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords();
      expect(axiosMock.history.get).toHaveLength(1);

      await store.refreshRecords();
      expect(axiosMock.history.get).toHaveLength(1);
    });
  });

  describe('Organization Context Tracking', () => {
    it('should trigger refetch when orgId changes', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      // Initialize with org1
      await store.refreshRecords({ orgId: 'on_org1' });
      expect(axiosMock.history.get).toHaveLength(1);
      expect(store._currentOrgId).toBe('on_org1');

      // Call with different org (no force) - should trigger new fetch
      await store.refreshRecords({ orgId: 'on_org2' });
      expect(axiosMock.history.get).toHaveLength(2);
      expect(store._currentOrgId).toBe('on_org2');
    });

    it('should skip fetch when same orgId and initialized', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      // Initialize with org1
      await store.refreshRecords({ orgId: 'on_org1' });
      expect(axiosMock.history.get).toHaveLength(1);

      // Call again with same orgId (no force) - should NOT fetch
      await store.refreshRecords({ orgId: 'on_org1' });
      expect(axiosMock.history.get).toHaveLength(1); // Still 1
    });

    it('should force fetch even with same orgId when force=true', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      // Initialize with org1
      await store.refreshRecords({ orgId: 'on_org1' });
      expect(axiosMock.history.get).toHaveLength(1);

      // Call with same orgId but force=true - should fetch again
      await store.refreshRecords({ orgId: 'on_org1', force: true });
      expect(axiosMock.history.get).toHaveLength(2);
    });

    it('should clear org tracking on $reset', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      // Initialize with org1
      await store.refreshRecords({ orgId: 'on_org1' });
      expect(store._currentOrgId).toBe('on_org1');

      // Reset the store
      store.$reset();

      // Verify state is cleared
      expect(store._currentOrgId).toBeNull();
      expect(store.records).toBeNull();
      expect(store.isLoaded).toBe(false);

      // Next refreshRecords should fetch fresh data
      await store.refreshRecords({ orgId: 'on_org1' });
      expect(axiosMock.history.get).toHaveLength(2); // New fetch after reset
    });

    it('fetches again after $reset when no orgId is given', async () => {
      // $reset used to leave `records = []`, which reads as "loaded, no
      // domains": with no org change to force it, the next refresh was skipped.
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords();
      store.$reset();
      await store.refreshRecords();

      expect(axiosMock.history.get).toHaveLength(2);
      expect(store.isLoaded).toBe(true);
    });

    /**
     * Security regression test: Prevents cross-organization data leakage
     *
     * Bug scenario: User loads domains for Org A (which has domains),
     * then navigates to Org B (which has no domains). Without proper
     * org tracking, the store would return cached Org A data.
     */
    it('should prevent cross-org data leakage when navigating between orgs', async () => {
      const orgADomains = Object.values(mockDomainsRaw);
      const orgBDomains: typeof orgADomains = []; // Org B has no domains

      // First request: Org A with domains
      axiosMock.onGet('/api/domains').replyOnce(200, {
        records: orgADomains,
        count: orgADomains.length,
      });

      await store.refreshRecords({ orgId: 'on_orgA' });
      expect(axiosMock.history.get).toHaveLength(1);
      expect(store._currentOrgId).toBe('on_orgA');
      expect(store.records).toHaveLength(orgADomains.length);

      // Second request: Navigate to Org B (no domains)
      axiosMock.onGet('/api/domains').replyOnce(200, {
        records: orgBDomains,
        count: 0,
      });

      await store.refreshRecords({ orgId: 'on_orgB' });

      // CRITICAL: Must have made a NEW API call
      expect(axiosMock.history.get).toHaveLength(2);
      // CRITICAL: Org context must be updated
      expect(store._currentOrgId).toBe('on_orgB');
      // CRITICAL: Store should now show Org B's empty domain list
      expect(store.records).toHaveLength(0);
    });
  });

  describe('refreshRecords options object pattern', () => {
    it('should accept no options (default behavior)', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords();

      expect(axiosMock.history.get).toHaveLength(1);
      // When no orgId provided, params is empty object (no org_id key)
      expect(axiosMock.history.get[0].params).toEqual({});
      expect(store.records).toHaveLength(Object.keys(mockDomainsRaw).length);
    });

    it('should accept empty options object', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords({});

      expect(axiosMock.history.get).toHaveLength(1);
      expect(axiosMock.history.get[0].params).toEqual({});
    });

    it('should force refresh when force: true even if initialized', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      // First call initializes
      await store.refreshRecords();
      expect(axiosMock.history.get).toHaveLength(1);

      // Second call without force should skip
      await store.refreshRecords();
      expect(axiosMock.history.get).toHaveLength(1);

      // Third call with force: true should fetch again
      await store.refreshRecords({ force: true });
      expect(axiosMock.history.get).toHaveLength(2);
    });

    it('should pass orgId to fetchList when provided', async () => {
      const testOrgId = 'org-test-123';
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords({ orgId: testOrgId });

      expect(axiosMock.history.get).toHaveLength(1);
      expect(axiosMock.history.get[0].params).toEqual({ org_id: testOrgId });
    });

    it('should pass both orgId and force options together', async () => {
      const testOrgId = 'org-combined-456';
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      // First call to initialize
      await store.refreshRecords({ orgId: testOrgId });
      expect(axiosMock.history.get).toHaveLength(1);

      // Second call with same orgId but no force - should skip
      await store.refreshRecords({ orgId: testOrgId });
      expect(axiosMock.history.get).toHaveLength(1);

      // Third call with orgId and force: true - should fetch again
      await store.refreshRecords({ orgId: testOrgId, force: true });
      expect(axiosMock.history.get).toHaveLength(2);
      expect(axiosMock.history.get[1].params).toEqual({ org_id: testOrgId });
    });

    it('should not include org_id param when orgId is undefined', async () => {
      axiosMock.onGet('/api/domains').reply(200, {
        records: Object.values(mockDomainsRaw),
        count: Object.keys(mockDomainsRaw).length,
      });

      await store.refreshRecords({ orgId: undefined, force: true });

      expect(axiosMock.history.get).toHaveLength(1);
      // params should be empty object when orgId is undefined
      expect(axiosMock.history.get[0].params).toEqual({});
    });
  });

  describe('Favicon refresh (#3780)', () => {
    it('POSTs a forced re-fetch to the icon/refresh endpoint', async () => {
      const extid = 'dm-ext-123';
      // The endpoint returns a queued success (no domain record); the store
      // resolves void and never parses the body.
      axiosMock.onPost(`/api/domains/${extid}/icon/refresh`).reply(200, {
        record: null,
        details: { msg: 'Favicon refresh queued' },
      });

      await expect(store.refreshFavicon(extid)).resolves.toBeUndefined();

      expect(axiosMock.history.post).toHaveLength(1);
      expect(axiosMock.history.post[0].url).toBe(`/api/domains/${extid}/icon/refresh`);
    });

    it('propagates HTTP errors so the caller (wrap) can toast', async () => {
      const extid = 'dm-ext-403';
      axiosMock.onPost(`/api/domains/${extid}/icon/refresh`).reply(403);

      await expect(store.refreshFavicon(extid)).rejects.toThrow();
    });
  });

  describe('Favicon upload (#3780)', () => {
    // The icon (favicon) trio mirrors the logo trio against the /:extid/icon
    // endpoints. Uploading stamps favicon_source='user_upload' server-side; the
    // store just posts the multipart body and returns the imageProps-parsed
    // record. fetchIcon is the quiet-404 read; removeIcon is a plain DELETE.
    const extid = 'dm-ext-icon';
    const iconRecord = {
      encoded: 'QUJD',
      content_type: 'image/x-icon',
      filename: 'favicon.ico',
      width: 32,
      height: 32,
      ratio: 1,
      bytes: 1234,
    };

    it('uploadIcon POSTs a multipart body (field "image") to the icon endpoint and returns the parsed record', async () => {
      axiosMock.onPost(`/api/domains/${extid}/icon`).reply(200, { record: iconRecord });
      const file = new File(['ABC'], 'favicon.ico', { type: 'image/x-icon' });

      const record = await store.uploadIcon(extid, file);

      expect(axiosMock.history.post).toHaveLength(1);
      const req = axiosMock.history.post[0];
      expect(req.url).toBe(`/api/domains/${extid}/icon`);
      // Multipart: the picked file rides under the `image` field name (the same
      // field the logo endpoint uses — the backend UpdateDomainImage reads it).
      expect(req.data).toBeInstanceOf(FormData);
      expect((req.data as FormData).get('image')).toBe(file);
      expect(String((req.headers as Record<string, unknown>)?.['Content-Type'] ?? '')).toContain(
        'multipart/form-data'
      );
      // Parsed through responseSchemas.imageProps → returns just the record.
      expect(record).toMatchObject({ content_type: 'image/x-icon', filename: 'favicon.ico' });
    });

    it('fetchIcon returns the parsed record on a 200', async () => {
      axiosMock.onGet(`/api/domains/${extid}/icon`).reply(200, { record: iconRecord });

      const record = await store.fetchIcon(extid);

      expect(record).toMatchObject({ content_type: 'image/x-icon', filename: 'favicon.ico' });
      expect(axiosMock.history.get[0].url).toBe(`/api/domains/${extid}/icon`);
    });

    it('fetchIcon returns null (quietly) on a 404 — no icon stored yet', async () => {
      axiosMock.onGet(`/api/domains/${extid}/icon`).reply(404);

      await expect(store.fetchIcon(extid)).resolves.toBeNull();
    });

    it('fetchIcon rethrows non-404 errors (e.g. 500) so the caller can surface them', async () => {
      axiosMock.onGet(`/api/domains/${extid}/icon`).reply(500);

      await expect(store.fetchIcon(extid)).rejects.toThrow();
    });

    it('removeIcon issues a DELETE to the icon endpoint', async () => {
      axiosMock.onDelete(`/api/domains/${extid}/icon`).reply(200);

      await expect(store.removeIcon(extid)).resolves.toBeUndefined();
      expect(axiosMock.history.delete).toHaveLength(1);
      expect(axiosMock.history.delete[0].url).toBe(`/api/domains/${extid}/icon`);
    });
  });

  describe('Homepage configuration (putHomepageConfig)', () => {
    const extid = 'dm-hp-1';

    function homepageRecord(overrides: Record<string, unknown> = {}) {
      return {
        domain_id: 'domain-hp-1',
        enabled: true,
        secrets_mode: 'create',
        signup_enabled: false,
        signin_enabled: false,
        disabled_homepage_variant: null,
        created_at: 1700000000,
        updated_at: 1700000001,
        ...overrides,
      };
    }

    async function seedDomainRecord(overrides: Record<string, unknown> = {}) {
      // Seed one domain record via the list endpoint so putHomepageConfig can
      // read incoming_ready off it (parsed through the real schema).
      const raw = {
        created: 1735681545,
        updated: 1735681545,
        domainid: 'domain-hp-1',
        extid,
        custid: 'cust-123',
        display_domain: 'hp.example.com',
        base_domain: 'example.com',
        subdomain: '',
        trd: '',
        tld: 'com',
        sld: 'example',
        txt_validation_host: '_validate.hp.example.com',
        txt_validation_value: 'validate123',
        is_apex: false,
        verified: true,
        brand: null,
        vhost: {},
        ...overrides,
      };
      axiosMock.onGet('/api/domains').reply(200, { records: [raw], count: 1 });
      await store.refreshRecords({ orgId: 'org-1', force: true });
    }

    it('sends the update payload and returns the parsed record', async () => {
      await seedDomainRecord();
      axiosMock.onPut(`/api/domains/${extid}/homepage-config`).reply(200, {
        user_id: 'u_1',
        record: homepageRecord({ secrets_mode: 'incoming' }),
      });

      const result = await store.putHomepageConfig(extid, {
        enabled: true,
        secrets_mode: 'incoming',
      });

      expect(JSON.parse(axiosMock.history.put[0].data)).toEqual({
        enabled: true,
        secrets_mode: 'incoming',
      });
      expect(result.record?.secrets_mode).toBe('incoming');
      // Domain record in the store is updated with the stored values.
      expect(store.records?.[0].homepage_config?.secrets_mode).toBe('incoming');
    });

    it('patches bootstrap with the server-computed effective enabled (drift downgrade)', async () => {
      await seedDomainRecord();
      axiosMock.onPut(`/api/domains/${extid}/homepage-config`).reply(200, {
        user_id: 'u_1',
        record: homepageRecord({
          enabled: true,
          secrets_mode: 'incoming',
          effective_enabled: false,
        }),
      });

      await store.putHomepageConfig(extid, { enabled: true, secrets_mode: 'incoming' });

      // The bootstrap slot carries the server-computed EFFECTIVE enabled
      // (mirrors the backend serializer downgrade) so the admin's own
      // session renders the same trust card the next visitor gets, while
      // the workspace record keeps the STORED flag for editing.
      const { useBootstrapStore } = await import('@/shared/stores/bootstrapStore');
      const bootstrapStore = useBootstrapStore();
      expect(bootstrapStore.homepage_config?.enabled).toBe(false);
      expect(bootstrapStore.homepage_config?.secrets_mode).toBe('incoming');
      expect(store.records?.[0].homepage_config?.enabled).toBe(true);
    });

    it('patches bootstrap with enabled=true when the server reports incoming available', async () => {
      await seedDomainRecord();
      axiosMock.onPut(`/api/domains/${extid}/homepage-config`).reply(200, {
        user_id: 'u_1',
        record: homepageRecord({
          enabled: true,
          secrets_mode: 'incoming',
          effective_enabled: true,
        }),
      });

      await store.putHomepageConfig(extid, { enabled: true, secrets_mode: 'incoming' });

      const { useBootstrapStore } = await import('@/shared/stores/bootstrapStore');
      const bootstrapStore = useBootstrapStore();
      expect(bootstrapStore.homepage_config?.enabled).toBe(true);
      expect(bootstrapStore.homepage_config?.secrets_mode).toBe('incoming');
    });

    it('preserves resolver-computed auth links in bootstrap (deprecated stored echoes ignored)', async () => {
      await seedDomainRecord();
      const { useBootstrapStore } = await import('@/shared/stores/bootstrapStore');
      const bootstrapStore = useBootstrapStore();
      // Live bootstrap values: resolver-computed from SigninConfig/
      // SignupConfig (SSO carve-out included). The PUT response echoes the
      // deprecated stored HomepageConfig fields — false since the 2026-07-03
      // migration — which must not clobber these (#3672, ADR-030).
      bootstrapStore.$patch({
        homepage_config: {
          domain_id: 'domain-hp-1',
          enabled: true,
          secrets_mode: 'create',
          signup_enabled: true,
          signin_enabled: true,
          disabled_homepage_variant: null,
          created_at: 1700000000,
          updated_at: 1700000001,
        },
      });

      axiosMock.onPut(`/api/domains/${extid}/homepage-config`).reply(200, {
        user_id: 'u_1',
        record: homepageRecord({
          secrets_mode: 'incoming',
          signin_enabled: false,
          signup_enabled: false,
          effective_enabled: true,
        }),
      });

      await store.putHomepageConfig(extid, { enabled: true, secrets_mode: 'incoming' });

      // Masthead auth links keep the live resolver values...
      expect(bootstrapStore.homepage_config?.signin_enabled).toBe(true);
      expect(bootstrapStore.homepage_config?.signup_enabled).toBe(true);
      // ...while the rest of the slot still updates from the PUT.
      expect(bootstrapStore.homepage_config?.secrets_mode).toBe('incoming');
      expect(bootstrapStore.homepage_config?.enabled).toBe(true);
      // The workspace record keeps the full stored echo (admin edit truth).
      expect(store.records?.[0].homepage_config?.signin_enabled).toBe(false);
    });

    it('falls back to the stored enabled flag when effective_enabled is absent (older backend)', async () => {
      await seedDomainRecord();
      axiosMock.onPut(`/api/domains/${extid}/homepage-config`).reply(200, {
        user_id: 'u_1',
        record: homepageRecord({ enabled: true, secrets_mode: 'create' }),
      });

      await store.putHomepageConfig(extid, { enabled: true });

      const { useBootstrapStore } = await import('@/shared/stores/bootstrapStore');
      const bootstrapStore = useBootstrapStore();
      expect(bootstrapStore.homepage_config?.enabled).toBe(true);
      expect(bootstrapStore.homepage_config?.secrets_mode).toBe('create');
    });
  });
});

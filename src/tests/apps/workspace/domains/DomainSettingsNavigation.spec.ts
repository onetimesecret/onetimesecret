import DomainBrand from '@/apps/workspace/domains/DomainBrand.vue';
import DomainEmail from '@/apps/workspace/domains/DomainEmail.vue';
import DomainSignup from '@/apps/workspace/domains/DomainSignup.vue';
import { brandSettingsSchema } from '@/schemas/shapes/v3/custom-domain';
import { SignupConfigService } from '@/services/signup-config.service';
import { useBrandStore } from '@/shared/stores/brandStore';
import { useDomainsStore } from '@/shared/stores/domainsStore';
import { mockDefaultBranding } from '@/tests/fixtures/domainBranding.fixture';
import { mockDomains } from '@/tests/fixtures/domains.fixture';
import { useRealRouter } from '@/tests/utils/routerSetup';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
afterEach(() => vi.restoreAllMocks());

describe('domain settings unsaved edits', () => {
  it.each([
    {
      section: 'brand',
      page: DomainBrand,
      field: 'select:has(option[value="serif"])',
      value: 'serif',
    },
    { section: 'email', page: DomainEmail, field: '#email-from-name', value: 'New sender' },
    { section: 'signup', page: DomainSignup, field: '#signup-domain-enabled', value: 'true' },
  ])('$section prompts only while the form has unsaved edits', async ({ section, page, field, value }) => {
    const domain = structuredClone(mockDomains['domain-2']);
    const orgid = 'org_example';
    const pinia = createTestingPinia({
      initialState: { bootstrap: { billing_enabled: false }, domains: { records: [domain] } },
    });
    const domainsStore = useDomainsStore(pinia);
    vi.mocked(domainsStore.getDomain).mockResolvedValue({ record: domain, shrimp: 'test' });
    vi.mocked(domainsStore.fetchIcon).mockResolvedValue(null);
    vi.mocked(domainsStore.getEmailConfig).mockResolvedValue(null);
    const brandStore = useBrandStore(pinia);
    const branding = brandSettingsSchema.parse(mockDefaultBranding);
    vi.mocked(brandStore.getSettings).mockReturnValue({ ...branding });
    vi.mocked(brandStore.fetchSettings).mockResolvedValue(branding);
    vi.mocked(brandStore.fetchLogo).mockResolvedValue(null);
    vi.spyOn(SignupConfigService, 'getConfigForDomain').mockResolvedValue({
      record: null,
      details: { global_enabled: true, effective_enabled: false },
    });

    const domainPath = `/org/${orgid}/domains/${domain.extid}`;
    const settingsPath = `${domainPath}/${section}`;
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [
        { path: settingsPath, component: page, props: { orgid, extid: domain.extid } },
        { path: domainPath, component: { template: '<div>Domain details</div>' } },
      ],
    });
    await router.push(settingsPath);
    const wrapper = mount(RouterView, {
      global: { plugins: [pinia, router, createTestI18n()], stubs: { BrandPreviewColumn: true } },
    });

    try {
      await flushPromises();
      const input = wrapper.get<HTMLInputElement | HTMLSelectElement>(field);
      const initialValue = input.element.value;
      await input.setValue(value);

      const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
      await router.push(domainPath);

      expect(confirm).toHaveBeenCalledOnce();
      expect(router.currentRoute.value.path).toBe(settingsPath);

      await input.setValue(initialValue);
      await router.push(domainPath);

      expect(confirm).toHaveBeenCalledOnce();
      expect(router.currentRoute.value.path).toBe(domainPath);
    } finally {
      wrapper.unmount();
    }
  });
});

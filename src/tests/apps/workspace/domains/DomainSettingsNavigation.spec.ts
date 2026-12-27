import DomainHeader from '@/apps/workspace/components/dashboard/DomainHeader.vue';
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
import type { Component } from 'vue';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
afterEach(() => vi.restoreAllMocks());

describe('domain settings unsaved edits', () => {
  async function mountSettings(section: string, page: Component) {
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
      attachTo: document.body,
      global: { plugins: [pinia, router, createTestI18n()], stubs: { BrandPreviewColumn: true } },
    });

    await flushPromises();
    return { wrapper, router, settingsPath, domainPath, brandStore, domain };
  }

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
    const { wrapper, router, settingsPath, domainPath } = await mountSettings(section, page);
    try {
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

  it.each(['pre', 'post'] as const)('keeps 500 code points %s-reveal', async (side) => {
    const { wrapper, brandStore, domain } = await mountSettings('brand', DomainBrand);
    const key = `instructions_${side}_reveal` as const;
    const exact = '🔔' + 'a'.repeat(488) + ' Case 12345';
    const expected = { ...brandSettingsSchema.parse(mockDefaultBranding), [key]: exact };
    vi.mocked(brandStore.updateSettings).mockResolvedValue(expected);
    try {
      const [brand, delivery] = wrapper.findAll('[role="tab"]');
      await delivery.trigger('click');
      const index = side === 'pre' ? 0 : 1;
      const instruction = () => wrapper.findAll<HTMLInputElement>('label input[type="text"]')[index];
      // setValue bypasses the browser's UTF-16 maxlength clipping.
      expect(instruction().attributes('maxlength')).toBeUndefined();
      await instruction().setValue(exact);
      expect(instruction().attributes('aria-invalid')).not.toBe('true');
      await instruction().setValue('x' + exact);
      expect(instruction().attributes('aria-invalid')).toBe('true');
      expect(wrapper.get('#' + instruction().attributes('aria-describedby')).text()).toBeTruthy();

      await brand.trigger('click');
      const update = wrapper.getComponent(DomainHeader);
      update.vm.$emit('save');
      await flushPromises();
      expect(brandStore.updateSettings).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(instruction().element);
      expect(instruction().element.value).toBe('x' + exact);

      await instruction().setValue(exact);
      expect(instruction().attributes('aria-describedby')).toBeUndefined();
      expect(update.props('saveDisabled')).toBe(false);
      update.vm.$emit('save');
      await flushPromises();
      expect(brandStore.updateSettings).toHaveBeenCalledExactlyOnceWith(
        domain.extid,
        expect.objectContaining({ [key]: exact })
      );
    } finally {
      wrapper.unmount();
    }
  });
});

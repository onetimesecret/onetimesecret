import DomainHeader from '@/apps/workspace/components/dashboard/DomainHeader.vue';
import DomainBrand from '@/apps/workspace/domains/DomainBrand.vue';
import DomainEmail from '@/apps/workspace/domains/DomainEmail.vue';
import DomainSignup from '@/apps/workspace/domains/DomainSignup.vue';
import { organizationSchema } from '@/schemas/shapes/organizations/organization';
import { brandSettingsSchema } from '@/schemas/shapes/v3/custom-domain';
import { SignupConfigService } from '@/services/signup-config.service';
import { useBrandStore } from '@/shared/stores/brandStore';
import { useDomainsStore } from '@/shared/stores/domainsStore';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import { createMockOrganization } from '@/tests/fixtures/billing.fixture';
import { mockDefaultBranding } from '@/tests/fixtures/domainBranding.fixture';
import { mockDomains } from '@/tests/fixtures/domains.fixture';
import { captureAppLogs } from '@/tests/utils/appLogs';
import { useRealRouter } from '@/tests/utils/routerSetup';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Component } from 'vue';
import { createMemoryHistory, createRouter, RouterView } from 'vue-router';

useRealRouter();
afterEach(() => vi.restoreAllMocks());

function deferred() {
  let release!: () => void;
  const promise = new Promise<void>((resolve) => {
    release = resolve;
  });
  return { promise, release };
}

async function mountSettings(
  section: string,
  page: Component,
  options: { billingEnabled?: boolean; pendingDomain?: Promise<void> } = {}
) {
  const domain = structuredClone(mockDomains['domain-2']);
  const orgid = 'org_example';
  const pinia = createTestingPinia({
    initialState: { bootstrap: { billing_enabled: options.billingEnabled ?? false }, domains: { records: [domain] } },
  });
  const domainsStore = useDomainsStore(pinia);
  vi.mocked(domainsStore.getDomain).mockImplementation(async () => {
    await options.pendingDomain;
    return { record: domain, shrimp: 'test' };
  });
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
  return {
    wrapper, router, settingsPath, domainPath, brandStore, domain, orgid, domainsStore,
    organizationStore: useOrganizationStore(pinia),
  };
}

describe('domain settings unsaved edits', () => {
  it.each(['reset', 'changed flags'])('clears pending signup actions on discard after %s', async (change) => {
    const pendingDomain = deferred();
    const { wrapper, domain } = await mountSettings('signup', DomainSignup, {
      pendingDomain: pendingDomain.promise,
    });
    try {
      const record = {
        domain_id: domain.extid, validation_strategy: 'domain_allowlist' as const,
        allowed_signup_domains: ['a.example'], allow_base_domain: false, enabled: true,
        signup_enabled: true, autoverify: false, network_validation: false,
        created_at: new Date(), updated_at: new Date(),
      };
      const get = vi.mocked(SignupConfigService.getConfigForDomain);
      get.mockResolvedValueOnce({ record, details: { global_enabled: true, effective_enabled: true } });
      get.mockResolvedValue({
        record: change === 'reset' ? null : { ...record, signup_enabled: false },
        details: { global_enabled: true, effective_enabled: false },
      });
      pendingDomain.release();
      await flushPromises();

      const input = () => wrapper.get<HTMLInputElement>('#signup-domain-input');
      await input().setValue('unfinished');
      await input().trigger('keydown.enter');
      expect(wrapper.find('#signup-domain-input-error').exists()).toBe(true);
      const action = (key: string) => {
        const label = wrapper.getComponent(DomainSignup).vm.$t(key);
        return wrapper.findAll('button').find((button) => button.text() === label);
      };
      await action('web.domains.signup.delete_config')!.trigger('click');
      expect(action('web.COMMON.yes_delete')).toBeDefined();

      wrapper.getComponent(DomainHeader).vm.$emit('save');
      await flushPromises();
      await wrapper.get('[role="alert"] button').trigger('click');
      expect(action('web.COMMON.yes_delete')).toBeUndefined();
      expect(wrapper.find('#signup-domain-input-error').exists()).toBe(false);
      if (change === 'reset') {
        expect(action('web.domains.signup.delete_config')).toBeUndefined();
      } else {
        expect(input().element.value).toBe('');
        expect(action('web.domains.signup.delete_config')).toBeDefined();
      }
    } finally {
      wrapper.unmount();
    }
  });

  it.each([
    { section: 'signup', page: DomainSignup, field: '#signup-domain-enabled', value: 'true' },
    { section: 'email', page: DomainEmail, field: '#email-reply-to', value: 'desk@example.com' },
  ])('keeps the $section edit when entitlements arrive before the domain', async (test) => {
    const { section, page, field, value } = test;
    const domainLoad = deferred();
    const { wrapper, organizationStore, domainsStore, orgid, domain } = await mountSettings(
      section, page, { billingEnabled: true, pendingDomain: domainLoad.promise }
    );
    try {
      // A read started before the domain arrives would return after the first edit.
      const earlyRead = deferred();
      const signup = { record: null, details: { global_enabled: true, effective_enabled: false } };
      const getSignup = vi.mocked(SignupConfigService.getConfigForDomain);
      const getEmail = vi.mocked(domainsStore.getEmailConfig);
      getSignup.mockReturnValue(earlyRead.promise.then(() => signup));
      getEmail.mockReturnValue(earlyRead.promise.then(() => null));
      const org = createMockOrganization({
        extid: orgid,
        entitlements: ['custom_signup_validation', 'custom_mail_sender'],
      });
      organizationStore.organizations = [organizationSchema.parse(org)];
      await flushPromises();

      getSignup.mockResolvedValue(signup);
      getEmail.mockResolvedValue(null);
      domainLoad.release();
      await flushPromises();
      const input = () => wrapper.get<HTMLInputElement | HTMLSelectElement>(field);
      await input().setValue(value);
      earlyRead.release();
      await flushPromises();

      expect(input().element.value).toBe(value);
      expect(wrapper.getComponent(DomainHeader).props('hasUnsavedChanges')).toBe(true);
      const read = section === 'signup' ? getSignup : getEmail;
      expect(read).toHaveBeenCalledExactlyOnceWith(domain.extid);
    } finally {
      wrapper.unmount();
    }
  });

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

  it('waits for a successful sender read before accepting edits after a failure', async () => {
    const domainLoad = deferred();
    const { wrapper, domainsStore } = await mountSettings('email', DomainEmail, {
      pendingDomain: domainLoad.promise,
    });
    const logs = captureAppLogs();
    const read = vi.mocked(domainsStore.getEmailConfig);
    const retry = deferred();
    read.mockRejectedValueOnce(new Error('Offline')).mockImplementationOnce(async () => {
      await retry.promise;
      return null;
    });
    const name = '#email-from-name';
    const button = '[data-testid="email-load-retry"]';
    try {
      domainLoad.release();
      await flushPromises();
      expect(logs.error).toHaveBeenCalledWith(expect.objectContaining({ message: 'Offline' }));
      expect(wrapper.find(name).exists()).toBe(false);
      expect(wrapper.get('[role="alert"]').text()).toBeTruthy();
      await wrapper.get(button).trigger('click');
      expect(wrapper.find(button).exists()).toBe(false);
      expect(wrapper.find(name).exists()).toBe(false);

      retry.release();
      await flushPromises();
      expect(read).toHaveBeenCalledTimes(2);
      expect(domainsStore.putEmailConfig).not.toHaveBeenCalled();
      expect(domainsStore.patchEmailConfig).not.toHaveBeenCalled();
      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(wrapper.text()).not.toContain('Offline');
      await wrapper.get(name).setValue('Recovered sender');
      expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(false);
    } finally {
      retry.release();
      wrapper.unmount();
    }
  });

  it('warns before reload only while Email Sending has unsaved changes', async () => {
    const { wrapper } = await mountSettings('email', DomainEmail);
    const canReload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));
    try {
      const enable = wrapper.get('#email-enabled');
      expect(canReload()).toBe(true);
      await enable.trigger('click');
      expect(canReload()).toBe(false);
      await enable.trigger('click');
      expect(canReload()).toBe(true);

      await wrapper.get('#email-from-name').setValue('New sender');
      expect(canReload()).toBe(false);
    } finally {
      wrapper.unmount();
    }
    expect(canReload()).toBe(true);
  });

  it.each([
    { draft: 'AABBQ0', fromDelivery: false },
    { draft: '', fromDelivery: true },
    { draft: '12', fromDelivery: false },
  ])('blocks Update for "$draft" and saves the corrected color', async ({ draft, fromDelivery }) => {
    const { wrapper, brandStore, domain } = await mountSettings('brand', DomainBrand);
    const color = () => wrapper.get<HTMLInputElement>('input[name="brand[primary_color]"]');
    const update = wrapper.getComponent(DomainHeader);
    const expected = { ...brandSettingsSchema.parse(mockDefaultBranding), primary_color: '#ABCDEF' };
    vi.mocked(brandStore.updateSettings).mockResolvedValue(expected);
    try {
      await color().setValue('112233');
      await color().setValue(draft);
      if (fromDelivery) {
        await wrapper.findAll('[role="tab"]')[1].trigger('click');
        await wrapper.get('label input[type="text"]').setValue('Read this first');
      }
      update.vm.$emit('save');
      await flushPromises();
      expect(brandStore.updateSettings).not.toHaveBeenCalled();
      expect(document.activeElement).toBe(color().element);
      expect(color().element.value).toBe(draft);
      expect(color().attributes('aria-invalid')).toBe('true');
      expect(wrapper.get('#' + color().attributes('aria-describedby')).text()).toBeTruthy();

      await color().setValue('AbCdEf');
      expect(color().attributes('aria-describedby')).toBeUndefined();
      update.vm.$emit('save');
      await flushPromises();
      expect(brandStore.updateSettings).toHaveBeenCalledExactlyOnceWith(
        domain.extid,
        expect.objectContaining({
          primary_color: '#ABCDEF',
          ...(fromDelivery ? { instructions_pre_reveal: 'Read this first' } : {}),
        }),
        brandSettingsSchema.parse(mockDefaultBranding)
      );
    } finally {
      wrapper.unmount();
    }
  });

  it('treats an incomplete color alone as an unsaved edit until corrected', async () => {
    const { wrapper, router, domainPath } = await mountSettings('brand', DomainBrand);
    try {
      const color = wrapper.get<HTMLInputElement>('input[name="brand[primary_color]"]');
      const original = color.element.value;
      const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
      await color.setValue('');
      await router.push(domainPath);
      expect(confirm).toHaveBeenCalledOnce();
      await color.setValue(original);
      await router.push(domainPath);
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
        expect.objectContaining({ [key]: exact }),
        brandSettingsSchema.parse(mockDefaultBranding)
      );
    } finally {
      wrapper.unmount();
    }
  });
});

describe('Brand editor during an update', () => {
  it.each(['conflict', 'unavailable'] as const)('keeps Delivery edits after %s', async (reason) => {
    const { wrapper, brandStore, domain } = await mountSettings('brand', DomainBrand);
    vi.mocked(brandStore.updateSettings).mockResolvedValueOnce(reason);
    try {
      await wrapper.findAll('[role="tab"]')[1].trigger('click');
      const input = wrapper.get<HTMLInputElement>('label input[type="text"]');
      await input.setValue('Check in here');
      const update = wrapper.getComponent(DomainHeader);
      update.vm.$emit('save');
      await flushPromises();
      expect(brandStore.updateSettings).toHaveBeenCalledExactlyOnceWith(
        domain.extid,
        expect.objectContaining({ instructions_pre_reveal: 'Check in here' }),
        brandSettingsSchema.parse(mockDefaultBranding)
      );
      expect(input.element.value).toBe('Check in here');
      expect(update.props('saveDisabled')).toBe(false);
    } finally {
      wrapper.unmount();
    }
  });

  it('keeps the Brand editor covered until the Delivery save finishes', async () => {
    const { wrapper, brandStore, domainsStore } = await mountSettings('brand', DomainBrand);
    const saving = deferred();
    vi.mocked(brandStore.updateSettings).mockImplementationOnce(async (_, settings) => {
      await saving.promise;
      return brandSettingsSchema.parse(settings);
    });
    try {
      const [brand, delivery] = wrapper.findAll('[role="tab"]');
      await delivery.trigger('click');
      await wrapper.get('label input[type="text"]').setValue('First');
      await brand.trigger('click');
      const header = wrapper.getComponent(DomainHeader);
      const update = header.findAll<HTMLButtonElement>('button').at(-1)!;
      update.element.focus();
      await update.trigger('click');
      await flushPromises();

      const refresh = wrapper.get('[data-testid="domain-favicon-refresh"]');
      expect(refresh.element.closest('[inert]')).not.toBeNull();
      expect(header.element.closest('[inert]')).not.toBeNull();
      const alert = wrapper.get('[role="alert"][aria-busy="true"]');
      expect(alert.element.closest('[inert]')).toBeNull();
      expect(alert.attributes('aria-label')).toBe(update.text());

      // Synthetic events bypass native inert. Even if a refresh completes,
      // it cannot unlock Update or start another save under the overlay.
      await refresh.trigger('click');
      await flushPromises();
      expect(domainsStore.refreshFavicon).toHaveBeenCalledOnce();
      expect(header.props('saveDisabled')).toBe(true);
      expect(header.props('saveLoading')).toBe(true);
      header.vm.$emit('save');
      expect(brandStore.updateSettings).toHaveBeenCalledOnce();

      saving.release();
      await flushPromises();
      expect(refresh.element.closest('[inert]')).toBeNull();
      expect(header.props('saveLoading')).toBe(false);
      expect(document.activeElement).toBe(brand.element);
      expect(header.props('saveDisabled')).toBe(true);
      await delivery.trigger('click');
      await wrapper.get('label input[type="text"]').setValue('Latest');
      expect(header.props('saveDisabled')).toBe(false);
    } finally {
      saving.release();
      wrapper.unmount();
    }
  });

  it('returns keyboard focus after a favicon refresh unless it moved elsewhere', async () => {
    const { wrapper, domainsStore } = await mountSettings('brand', DomainBrand);
    const refresh = wrapper.get<HTMLButtonElement>('[data-testid="domain-favicon-refresh"]');
    const outside = document.createElement('button');
    document.body.append(outside);
    try {
      for (const moveFocus of [false, true]) {
        const pending = deferred();
        vi.mocked(domainsStore.refreshFavicon).mockReturnValueOnce(pending.promise);
        refresh.element.focus();
        await refresh.trigger('click');
        if (moveFocus) outside.focus();
        pending.release();
        await flushPromises();
        expect(document.activeElement).toBe(moveFocus ? outside : refresh.element);
      }
    } finally {
      outside.remove();
      wrapper.unmount();
    }
  });
});

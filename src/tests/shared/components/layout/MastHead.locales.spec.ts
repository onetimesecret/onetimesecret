// Check the resolved names in real rendered headers, including the fallback SVG.
import { readdirSync } from 'node:fs';
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import BrandedHeader from '@/apps/secret/components/layout/BrandedHeader.vue';
import { createI18nInstance } from '@/i18n';
import MastHead from '@/shared/components/layout/MastHead.vue';
import TransactionalHeader from '@/shared/components/layout/TransactionalHeader.vue';
import { DEFAULT_LOGO_COMPONENT } from '@/shared/constants/brand';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useProductIdentity } from '@/shared/stores/identityStore';

enableAutoUnmount(afterEach);

const locales = readdirSync('generated/locales')
  .filter(file => file.endsWith('.json'))
  .map(file => file.slice(0, -5))
  .sort();
const operator = 'Harbor Desk';
const tenant = 'Lakeside Portal';
const custom = {
  domain_strategy: 'custom',
  domain_branding: { description: tenant, primary_color: '#445566' },
  brand_product_name: operator,
};
const signIn = '[data-testid="header-signin-link"]';

function headerState(bootstrap: Record<string, unknown> = {}) {
  const i18n = createI18nInstance();
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        domain_strategy: 'canonical',
        domains_enabled: true,
        display_domain: 'vault.example',
        domain_logo: null,
        domain_branding: null,
        brand_product_name: null,
        brand_logo_url: null,
        brand_logo_alt: null,
        ui: { header: { enabled: true, navigation: { enabled: true }, logo: { show_name: null } } },
        authentication: { enabled: true, signin: true, signup: false },
        homepage_config: { signin_enabled: true, signup_enabled: false },
        ...bootstrap,
      },
    },
  });
  const global = {
    plugins: [i18n.instance, pinia],
    stubs: { RouterLink: { template: '<a><slot /></a>', props: ['to'] } },
  };
  return { ...i18n, pinia, global };
}

describe('header identity with compiled locale messages', () => {
  it('has generated locale data', () => {
    expect(locales).toContain('en');
    expect(locales.length).toBeGreaterThan(1);
  });

  it.each(locales)('renders neutral and configured labels in %s', async code => {
    const { setLocale, pinia, global } = headerState();
    await setLocale(code);
    const page = mount(MastHead, { global });
    const bootstrap = useBootstrapStore(pinia);
    const identity = useProductIdentity(pinia);
    for (const [setting, name] of [[null, 'Secure Links'], ['', 'Secure Links'], [operator, operator]] as const) {
      bootstrap.brand_product_name = setting;
      await flushPromises();
      expect(identity.productName).toBe(name);
      expect(page.get('#logo .font-brand').text()).toBe(name);
      expect(page.get('#logo svg').attributes('aria-label')).toBe(name);
      expect(page.get(signIn).attributes('title')).toContain(name);
    }
    bootstrap.brand_logo_url = '/synthetic.svg';
    await flushPromises();
    expect(page.get('img#logo').attributes('alt')).toBe(operator);
    expect(page.get('[data-testid="header-logo-link"]').attributes('aria-label')).toBe(operator);
    bootstrap.brand_logo_alt = 'Custom logo';
    await flushPromises();
    expect(page.get('img#logo').attributes('alt')).toBe('Custom logo');
  });

  it('honors explicit caller labels', async () => {
    const { global } = headerState(custom);
    const page = mount(MastHead, {
      props: {
        logo: { ariaLabel: 'Caller mark', siteName: 'Caller name', showSiteName: true, isUserPresent: false },
      },
      global,
    });
    await flushPromises();
    expect(page.get('#logo svg').attributes('aria-label')).toBe('Caller mark');
    expect(page.get('#logo .font-brand').text()).toBe('Caller name');
  });

  it('keeps the accessible name paired with the displayed asset across caller changes', async () => {
    const { global } = headerState({
      brand_product_name: operator,
      brand_logo_url: '/operator.svg',
      brand_logo_alt: 'Operator picture',
    });
    const page = mount(MastHead, { global });
    await flushPromises();
    expect(page.get('img#logo').attributes('alt')).toBe('Operator picture');

    const logo = { url: DEFAULT_LOGO_COMPONENT, isUserPresent: false };
    await page.setProps({ logo });
    await flushPromises();
    expect.soft(page.get('#logo svg').attributes('aria-label')).toBe(operator);
    await page.setProps({ logo: { ...logo, ariaLabel: 'Caller mark' } });
    expect(page.get('#logo svg').attributes('aria-label')).toBe('Caller mark');

    await page.setProps({ logo: { ...logo, url: '/caller.svg' } });
    await flushPromises();
    expect.soft(page.get('img#logo').attributes('alt')).toBe(operator);
    expect.soft(page.get('[data-testid="header-logo-link"]').attributes('aria-label')).toBe(operator);
    await page.setProps({ logo: { ...logo, url: '/caller.svg', alt: 'Caller image' } });
    expect(page.get('img#logo').attributes('alt')).toBe('Caller image');
    await page.setProps({ logo: { ...logo, url: '/operator.svg' } });
    expect(page.get('img#logo').attributes('alt')).toBe('Operator picture');
  });

  it.each([
    { state: custom, name: tenant },
    { state: { ...custom, domain_branding: null }, name: 'vault.example' },
    { state: { ...custom, domain_branding: { ...custom.domain_branding, description: '   ' } }, name: 'vault.example' },
    { state: { ...custom, domain_branding: null, display_domain: '   ' }, name: 'Secure Links' },
    { state: { ...custom, domain_strategy: 'invalid', domain_branding: null, display_domain: '' }, name: 'Secure Links' },
  ])('uses $name on the fallback mark and sign-in title (case $#)', async ({ state, name }) => {
    const { global } = headerState(state);
    const page = mount(MastHead, { global });
    await flushPromises();
    expect.soft(page.get('#logo svg').attributes('aria-label')).toBe(name);
    expect.soft(page.get(signIn).attributes('title')).toBe('Log in to ' + name);
    expect(page.find('#logo .font-brand').exists()).toBe(false);
  });

  it('pairs an uploaded tenant logo with the same sign-in name', async () => {
    const { global } = headerState({ ...custom, domain_logo: '/tenant.svg' });
    const page = mount(MastHead, { global });
    await flushPromises();
    expect(page.get('img#logo').attributes('alt')).toBe(tenant);
    expect(page.get(signIn).attributes('title')).toBe('Log in to ' + tenant);
  });

  it('interpolates the tenant name in the branded header across locale changes', async () => {
    const { global, setLocale } = headerState(custom);
    const page = mount(BrandedHeader, { global });
    for (const code of locales) {
      await setLocale(code);
      await flushPromises();
      expect.soft(page.get('[data-testid="branded-signin-link"]').attributes('title'), code).toContain(tenant);
    }
  });

  it.each([
    { state: custom, name: tenant },
    { state: { ...custom, domain_branding: null }, name: 'vault.example' },
    { state: { brand_product_name: operator }, name: operator },
    { state: {}, name: 'Secure Links' },
  ])('interpolates $name in the minimal header across locale changes', async ({ state, name }) => {
    const { global, setLocale } = headerState(state);
    const page = mount(TransactionalHeader, {
      props: { displayMasthead: false, displayNavigation: true },
      global,
    });
    for (const code of locales) {
      await setLocale(code);
      await flushPromises();
      expect.soft(page.get(signIn).attributes('title'), code).toContain(name);
    }
  });
});

// Observe the operator's header switches through the real header branches.
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';
import BrandedHeader from '@/apps/secret/components/layout/BrandedHeader.vue';
import { createI18nInstance } from '@/i18n';
import TransactionalHeader from '@/shared/components/layout/TransactionalHeader.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';

enableAutoUnmount(afterEach);

function headerFixture(custom: boolean) {
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        authenticated: false,
        domain_strategy: custom ? 'custom' : 'canonical',
        domains_enabled: true,
        display_domain: 'vault.example',
        domain_logo: custom ? '/tenant.svg' : null,
        domain_branding: custom ? { description: 'Harbor Desk' } : null,
        brand_logo_url: '/operator.svg',
        homepage_config: custom ? { signin_enabled: true, signup_enabled: true } : null,
        authentication: { enabled: true, signin: true, signup: true },
        ui: { header: { enabled: true, logo: { href: '/welcome' } } },
      },
    },
  });
  const global = {
    plugins: [createI18nInstance().instance, pinia],
    stubs: { RouterLink: { props: ['to'], template: '<a :href="to"><slot /></a>' } },
  };
  const bootstrap = useBootstrapStore(pinia);
  const setHeader = async (navigation: boolean, enabled = true) => {
    bootstrap.$patch({ ui: { header: { enabled, navigation: { enabled: navigation } } } });
    await flushPromises();
  };
  return { global, setHeader };
}

it('keeps the canonical logo and its configured link when navigation is off', async () => {
  const { global, setHeader } = headerFixture(false);
  const page = mount(TransactionalHeader, { global });
  await flushPromises();
  expect(page.find('nav').exists()).toBe(true);
  await setHeader(false);
  expect(page.find('nav').exists()).toBe(false);
  expect(page.get('[data-testid="header-logo-link"]').attributes('href')).toBe('/welcome');
  await setHeader(true, false);
  expect(page.find('header').exists()).toBe(false);
});

it('removes the custom homepage navigation-only header when navigation is off', async () => {
  const { global, setHeader } = headerFixture(true);
  const page = mount(TransactionalHeader, {
    props: { displayMasthead: false, displayNavigation: true },
    global,
  });
  await flushPromises();
  expect(page.findAll('nav a')).toHaveLength(2);
  await setHeader(false);
  expect(page.findAll('nav a')).toHaveLength(0);
  expect(page.find('header').exists()).toBe(false);
  await setHeader(true);
  expect(page.findAll('nav a')).toHaveLength(2);
  await setHeader(true, false);
  expect(page.find('header').exists()).toBe(false);
});

it('keeps the custom receipt logo without links when navigation is off', async () => {
  const { global, setHeader } = headerFixture(true);
  const page = mount(BrandedHeader, {
    props: { displayMasthead: true, displayNavigation: false },
    global,
  });
  await flushPromises();
  expect(page.find('img').exists()).toBe(true);
  expect(page.findAll('nav a')).toHaveLength(2);
  await setHeader(false);
  expect(page.findAll('nav a')).toHaveLength(0);
  expect(page.find('nav').exists()).toBe(false);
  expect(page.get('img').attributes('src')).toBe('/tenant.svg');

  // Restore the installation setting with the receipt's route prop still false.
  await setHeader(true);
  expect(page.findAll('nav a')).toHaveLength(2);

  await page.setProps({ displayNavigation: true });
  expect(page.findAll('nav a')).toHaveLength(2);
  await setHeader(true, false);
  expect(page.find('header').exists()).toBe(false);
});

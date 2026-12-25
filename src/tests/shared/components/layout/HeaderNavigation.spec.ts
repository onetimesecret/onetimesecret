// Observe the operator's header switches through the real header branches.
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';
import BrandedHeader from '@/apps/secret/components/layout/BrandedHeader.vue';
import { createI18nInstance } from '@/i18n';
import TransactionalHeader from '@/shared/components/layout/TransactionalHeader.vue';
import { useAuthStore } from '@/shared/stores/authStore';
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
  const setState = async (state: Record<string, unknown>) => {
    bootstrap.$patch(state);
    await flushPromises();
  };
  return { global, setHeader, setState };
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

// Without a masthead the header only contains the sign-up and sign-in links.
// Its padding would otherwise leave an empty band above the page.
it.each([
  ['authentication off', { authentication: { enabled: false, signin: true, signup: true } }],
  ['both links off', { authentication: { enabled: true, signin: false, signup: false } }],
  [
    'both links off for the domain',
    { homepage_config: { signin_enabled: false, signup_enabled: false } },
  ],
])('removes the navigation-only header with %s', async (_name, state) => {
  const { global, setState } = headerFixture(true);
  const page = mount(TransactionalHeader, {
    props: { displayMasthead: false, displayNavigation: true },
    global,
  });
  await flushPromises();
  expect(page.find('header').exists()).toBe(true);

  await setState(state);
  expect(page.find('header').exists()).toBe(false);
});

it('removes the navigation-only header for a visitor who is signed in', async () => {
  const { global } = headerFixture(true);
  const page = mount(TransactionalHeader, {
    props: { displayMasthead: false, displayNavigation: true },
    global,
  });
  await flushPromises();
  expect(page.find('header').exists()).toBe(true);

  // The testing Pinia makes getters writable.
  (useAuthStore() as unknown as { isUserPresent: boolean }).isUserPresent = true;
  await flushPromises();
  expect(page.find('header').exists()).toBe(false);
});

it('keeps the navigation-only header while one link is on', async () => {
  const { global, setState } = headerFixture(true);
  const page = mount(TransactionalHeader, {
    props: { displayMasthead: false, displayNavigation: true },
    global,
  });
  await setState({ homepage_config: { signin_enabled: true, signup_enabled: false } });
  expect(page.findAll('nav a')).toHaveLength(1);
});

it('removes the header on a route that shows neither masthead nor navigation', async () => {
  const { global } = headerFixture(true);
  const page = mount(TransactionalHeader, {
    props: { displayMasthead: false, displayNavigation: false },
    global,
  });
  await flushPromises();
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

// D029 independent controls. Synthetic bootstrap values, real MastHead and logo components.
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createI18nInstance } from '@/i18n';
import MastHead from '@/shared/components/layout/MastHead.vue';
import { DEFAULT_LOGO_COMPONENT } from '@/shared/constants/brand';

enableAutoUnmount(afterEach);

const operator = 'Harbor Desk';
const installAlt = 'Operator picture';
const domain = 'vault.example';

async function display(overrides: Record<string, unknown>, logo: { url: string; alt?: string; ariaLabel?: string } | undefined = undefined) {
  const i18n = createI18nInstance();
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        domain_strategy: 'canonical',
        domains_enabled: true,
        display_domain: domain,
        domain_logo: null,
        domain_branding: null,
        brand_product_name: operator,
        brand_logo_url: '/operator.svg',
        brand_logo_alt: installAlt,
        ui: { header: { enabled: true, navigation: { enabled: true }, logo: { show_name: null } } },
        authentication: { enabled: true, signin: true, signup: false },
        homepage_config: { signin_enabled: true, signup_enabled: false },
        ...overrides,
      },
    },
  });
  const page = mount(MastHead, {
    props: logo ? { logo: { ...logo, isUserPresent: false } } : {},
    global: {
      plugins: [i18n.instance, pinia],
      stubs: { RouterLink: { template: '<a><slot /></a>', props: ['to'] } },
    },
  });
  await flushPromises();
  return page;
}

describe('BR-R1 caller override of an install asset', () => {
  it('uses the product on a caller-selected fallback SVG without the displaced image alt', async () => {
    const page = await display({}, { url: DEFAULT_LOGO_COMPONENT });
    expect(page.get('#logo svg').attributes('aria-label')).toBe(operator);
    expect(page.find('img#logo').exists()).toBe(false);
  });

  it('honors an explicit label on a caller-selected SVG', async () => {
    const page = await display({}, { url: DEFAULT_LOGO_COMPONENT, ariaLabel: 'Caller mark' });
    expect(page.get('#logo svg').attributes('aria-label')).toBe('Caller mark');
  });

  it('retains the operator alt when showing the operator image', async () => {
    const page = await display({});
    expect(page.get('img#logo').attributes('alt')).toBe(installAlt);
  });

  it('retains the caller alt when showing the caller image', async () => {
    const page = await display({}, { url: '/caller.svg', alt: 'Caller image' });
    expect(page.get('img#logo').attributes('alt')).toBe('Caller image');
  });
});

describe('BR-R2 empty tenant branding', () => {
  it.each(['', '   ', 'Lakeside Portal'])('chooses a nonblank name when given "%s"', async description => {
    const page = await display({
      domain_strategy: 'custom',
      domain_branding: { description, primary_color: '#445566' },
    });
    const expected = description.trim() || domain;
    expect.soft(page.get('#logo svg').attributes('aria-label')).toBe(expected);
    expect.soft(page.get('[data-testid="header-signin-link"]').attributes('title')).toBe('Log in to ' + expected);
  });
});

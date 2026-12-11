// src/tests/shared/components/billing/CustomNeeds.spec.ts
//
// The "Have questions or need something custom?" block on the pricing page
// and the plan selector. It links to PRICING_CONTACT_URL
// (ui.pricing_contact_url), falls back to the site contact URL (CONTACT_URL),
// and is not rendered when neither is set.

import CustomNeeds from '@/shared/components/billing/CustomNeeds.vue';
import { createTestingPinia } from '@pinia/testing';
import { mount, VueWrapper } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createTestI18n } from '@tests/setup';

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />' },
}));

const ui = (pricingContactUrl: string | null | undefined, contactUrl: string | null) => ({
  pricing_contact_url: pricingContactUrl,
  footer_links: {
    enabled: false,
    groups: [
      {
        name: 'support',
        links: [{ text: 'Contact', i18n_key: 'web.footer.contact', url: contactUrl }],
      },
    ],
  },
});

describe('CustomNeeds', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    wrapper?.unmount();
  });

  const mountBlock = (uiState?: Record<string, unknown>, props: Record<string, unknown> = {}) => {
    wrapper = mount(CustomNeeds, {
      props,
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: uiState ? { ui: uiState } : {} },
          }),
        ],
      },
    });
    return wrapper;
  };

  const block = () => wrapper.find('[data-testid="custom-needs"]');
  const link = () => wrapper.find('[data-testid="contact-link"]');

  it('is not rendered when neither URL is configured', () => {
    mountBlock();
    expect(block().exists()).toBe(false);

    mountBlock(ui('', null));
    expect(block().exists()).toBe(false);
  });

  it('links to the pricing contact URL when it is set', () => {
    mountBlock(ui(' https://example.com/intake/sales ', 'https://example.com/intake/support'));

    expect(block().text()).toContain('web.billing.plans.custom_needs_title');
    expect(block().text()).toContain('web.billing.plans.custom_needs_description');
    expect(link().attributes('href')).toBe('https://example.com/intake/sales');
    expect(link().attributes('target')).toBe('_blank');
  });

  it.each([
    ['empty', ''],
    ['blank', '  '],
    ['null', null],
    ['missing', undefined],
  ])('falls back to the site contact URL when the pricing one is %s', (_label, pricingUrl) => {
    mountBlock(ui(pricingUrl, 'https://example.com/intake/support'));

    expect(link().attributes('href')).toBe('https://example.com/intake/support');
  });

  it('renders the heading with the requested tag', () => {
    mountBlock(ui('/sales', null));
    expect(block().find('h2').exists()).toBe(true);

    mountBlock(ui('/sales', null), { headingTag: 'h3' });
    expect(block().find('h3').exists()).toBe(true);
    expect(block().find('h2').exists()).toBe(false);
  });
});

// src/tests/shared/components/layout/FooterContactLink.spec.ts
//
// One Contact link per footer. The toggle cluster of TransactionalFooter and
// ManagementFooter carries a ContactLink, and FooterLinks above it lists
// Contact in its Support group whenever the grouped links are shown
// (FOOTER_LINKS on and the layout shows them). The cluster link stands in
// only when the grouped one is not there.

import ManagementFooter from '@/shared/components/layout/ManagementFooter.vue';
import TransactionalFooter from '@/shared/components/layout/TransactionalFooter.vue';
import { createTestingPinia } from '@pinia/testing';
import { mount, VueWrapper } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createTestI18n } from '@tests/setup';

vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  useRoute: () => ({ path: '/', name: 'Home', params: {}, query: {} }),
}));

const stubs = {
  FooterLinks: true,
  JurisdictionToggle: true,
  LanguageToggle: true,
  ThemeToggle: true,
  OIcon: true,
  RouterLink: true,
};

const CONTACT_URL = 'https://example.com/intake/support';

const mountFooter = (
  component: typeof TransactionalFooter | typeof ManagementFooter,
  footerLinksEnabled: boolean,
  props: Record<string, unknown> = {}
) =>
  mount(component, {
    props: { displayPoweredBy: false, ...props },
    global: {
      plugins: [
        createTestI18n(),
        createTestingPinia({
          createSpy: vi.fn,
          stubActions: false,
          initialState: {
            bootstrap: {
              authenticated: false,
              domain_strategy: 'canonical',
              ot_version: '1.0.0',
              ot_version_long: '1.0.0-test',
              brand_product_name: null,
              regions_enabled: false,
              i18n_enabled: false,
              authentication: { enabled: true },
              ui: {
                show_version: true,
                footer_links: {
                  enabled: footerLinksEnabled,
                  groups: [
                    {
                      name: 'support',
                      links: [{ i18n_key: 'web.footer.contact', url: CONTACT_URL }],
                    },
                  ],
                },
              },
            },
          },
        }),
      ],
      stubs,
    },
  });

describe.each([
  ['TransactionalFooter', TransactionalFooter],
  ['ManagementFooter', ManagementFooter],
])('%s toggle-cluster Contact link', (_name, component) => {
  let wrapper: VueWrapper;

  afterEach(() => {
    wrapper?.unmount();
  });

  const clusterLink = () => wrapper.find('[data-testid="contact-link"]');

  it('is left out when the grouped footer links show Contact', () => {
    wrapper = mountFooter(component, true);

    expect(clusterLink().exists()).toBe(false);
  });

  it('shows when the grouped footer links are turned off', () => {
    wrapper = mountFooter(component, false);

    expect(clusterLink().attributes('href')).toBe(CONTACT_URL);
  });

  it('shows when the layout hides the grouped footer links', () => {
    wrapper = mountFooter(component, true, { displayFooterLinks: false });

    expect(clusterLink().attributes('href')).toBe(CONTACT_URL);
  });

  it('goes away with the rest of the toggle cluster', () => {
    wrapper = mountFooter(component, false, { displayToggles: false });

    expect(clusterLink().exists()).toBe(false);
  });
});

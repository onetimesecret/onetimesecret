// src/tests/shared/components/layout/FooterLinks.spec.ts

//
// FooterLinks hides any link whose URL is empty. The Contact link's URL comes
// from CONTACT_URL, which defaults to empty, so a stock install renders no
// Contact entry at all rather than a dead label.
//

import { mount, VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { createTestingPinia } from '@pinia/testing';
import FooterLinks from '@/shared/components/layout/FooterLinks.vue';
import { createTestI18n } from '@tests/setup';

const i18n = createTestI18n();

describe('FooterLinks', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  const mountComponent = (footerLinks: unknown) =>
    mount(FooterLinks, {
      global: {
        plugins: [
          i18n,
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: { ui: { footer_links: footerLinks } } },
          }),
        ],
      },
    });

  it('omits links with an empty or blank URL', () => {
    wrapper = mountComponent({
      enabled: true,
      groups: [
        {
          name: 'support',
          links: [
            { url: '/help', text: 'Help' },
            { url: '', text: 'Contact' },
            { url: '   ', text: 'Blank' },
          ],
        },
      ],
    });

    const items = wrapper.findAll('li');
    expect(items).toHaveLength(1);
    expect(items[0].text()).toBe('Help');
    expect(wrapper.text()).not.toContain('Contact');
    expect(wrapper.text()).not.toContain('Blank');
  });

  it('drops a group whose links all have empty URLs', () => {
    wrapper = mountComponent({
      enabled: true,
      groups: [
        { name: 'contact', i18n_key: 'web.footer.contact', links: [{ url: '', text: 'Contact' }] },
        { name: 'legal', links: [{ url: '/privacy', text: 'Privacy' }] },
      ],
    });

    expect(wrapper.findAll('ul')).toHaveLength(1);
    expect(wrapper.text()).toContain('Privacy');
    expect(wrapper.text()).not.toContain('Contact');
  });

  it('renders nothing when every link URL is empty', () => {
    wrapper = mountComponent({
      enabled: true,
      groups: [{ name: 'support', links: [{ url: '', text: 'Contact' }] }],
    });

    expect(wrapper.find('ul').exists()).toBe(false);
  });
});

// src/tests/shared/components/ui/ContactLink.spec.ts
//
// ContactLink stands where the feedback control used to (footer toggle
// clusters, the pricing "custom needs" blocks). It links to the operator's
// contact page (CONTACT_URL, carried as the footer Contact link) or to an
// explicit href, and renders nothing when there is no target.

import ContactLink from '@/shared/components/ui/ContactLink.vue';
import { createTestingPinia } from '@pinia/testing';
import { mount, VueWrapper } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createTestI18n } from '@tests/setup';

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />' },
}));

const footerUi = (contactUrl: string | null) => ({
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

describe('ContactLink', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    wrapper?.unmount();
  });

  const mountLink = (ui?: Record<string, unknown>, props: Record<string, unknown> = {}) => {
    wrapper = mount(ContactLink, {
      props,
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: ui ? { ui } : {} },
          }),
        ],
      },
    });
    return wrapper;
  };

  const link = () => wrapper.find('[data-testid="contact-link"]');

  it('renders nothing when no contact URL is configured', () => {
    mountLink();
    expect(link().exists()).toBe(false);

    mountLink(footerUi('  '));
    expect(link().exists()).toBe(false);
  });

  it('links an absolute contact URL in a new tab', () => {
    mountLink(footerUi('https://example.com/intake/support'));

    expect(link().attributes('href')).toBe('https://example.com/intake/support');
    expect(link().attributes('target')).toBe('_blank');
    expect(link().attributes('rel')).toBe('noopener noreferrer');
    expect(link().attributes('aria-label')).toBe('web.footer.contact');
    expect(link().text()).toBe('web.footer.contact');
  });

  it('links a relative contact URL in the same tab', () => {
    mountLink(footerUi('/contact'));

    expect(link().attributes('href')).toBe('/contact');
    expect(link().attributes('target')).toBeUndefined();
    expect(link().attributes('rel')).toBeUndefined();
  });

  it('keeps the accessible name when only the icon shows', () => {
    mountLink(footerUi('/contact'), { iconOnly: true });

    expect(link().text()).toBe('');
    expect(link().attributes('aria-label')).toBe('web.footer.contact');
  });

  it('uses an explicit href in place of the site contact URL', () => {
    mountLink(footerUi('/contact'), { href: 'https://example.com/intake/sales' });

    expect(link().attributes('href')).toBe('https://example.com/intake/sales');
  });

  it.each([
    ['blank', '  '],
    ['null', null],
  ])('renders nothing for a %s explicit href, without falling back', (_label, href) => {
    mountLink(footerUi('/contact'), { href });

    expect(link().exists()).toBe(false);
  });
});

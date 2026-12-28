// src/tests/apps/secret/support/Help.spec.ts
//
// The help page's "Still need help?" card links to the operator's contact
// page (CONTACT_URL, carried as the footer Contact link) and is hidden when
// no contact page is configured.

import { useJurisdictionStore } from '@/shared/stores/jurisdictionStore';
import Help from '@/apps/secret/support/Help.vue';
import { createTestingPinia } from '@pinia/testing';
import { mount, VueWrapper } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createTestI18n } from '@tests/setup';

const RouterLinkStub = {
  name: 'RouterLink',
  template: '<a :href="to"><slot /></a>',
  props: ['to'],
};

const footerUi = (contactUrl: string | null) => ({
  footer_links: {
    enabled: true,
    groups: [
      {
        name: 'support',
        i18n_key: 'web.footer.support',
        links: [
          { text: 'About', i18n_key: 'web.COMMON.about', url: 'https://example.com/about' },
          { text: 'Contact', i18n_key: 'web.footer.contact', url: contactUrl },
        ],
      },
    ],
  },
});

describe('Help', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    wrapper?.unmount();
  });

  const mountHelp = (ui?: Record<string, unknown>) => {
    wrapper = mount(Help, {
      global: {
        plugins: [
          createTestI18n(),
          createTestingPinia({
            createSpy: vi.fn,
            initialState: { bootstrap: ui ? { ui } : {} },
          }),
        ],
        stubs: { RouterLink: RouterLinkStub },
      },
    });
    return wrapper;
  };

  const contactCard = () => wrapper.find('[aria-labelledby="contact-support"]');
  const contactLink = () => wrapper.find('[data-testid="help-contact-support"]');

  it('always renders the sign-in troubleshooting card', () => {
    mountHelp();
    expect(wrapper.find('[aria-labelledby="signin-help"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="recovery-region-help"]').exists()).toBe(false);
  });

  it('puts regional sign-in before delivery advice and leaves the reset link available', async () => {
    mountHelp();
    const store = useJurisdictionStore();
    const sites = ['US', 'EU'].map((identifier) => ({
      identifier,
      display_name_i18n_key: identifier,
      domain: identifier.toLowerCase() + '.example.com',
    }));
    store.enabled = true;
    store.currentJurisdiction = sites[0];
    store.jurisdictions = sites;
    await wrapper.vm.$nextTick();

    const firstHeading = wrapper.get('h3');
    expect(firstHeading.text()).toBe('web.help.regions.title');
    const help = wrapper.get('[data-testid="recovery-region-help"]');
    expect(help.text()).toContain('web.help.regions.find_site');
    expect(help.get('a').text()).toContain('eu.example.com');
    expect(help.get('a').attributes('href')).toBe(
      'https://eu.example.com/signin'
    );
    expect(wrapper.find('a[href="/forgot"]').exists()).toBe(true);
  });

  it('links an absolute Contact URL as an external link', () => {
    mountHelp(footerUi('https://example.com/contact'));

    expect(contactCard().exists()).toBe(true);
    expect(contactCard().text()).toContain('web.help.still_need_help');
    expect(contactLink().text()).toBe('web.help.contact_support');
    expect(contactLink().attributes('href')).toBe('https://example.com/contact');
    expect(contactLink().attributes('target')).toBe('_blank');
    expect(contactLink().attributes('rel')).toBe('noopener noreferrer');
  });

  it('links a relative Contact URL in the same tab', () => {
    mountHelp(footerUi('/contact'));

    expect(contactLink().attributes('href')).toBe('/contact');
    expect(contactLink().attributes('target')).toBeUndefined();
    expect(contactLink().attributes('rel')).toBeUndefined();
  });

  it('shows the card when the footer link list is disabled but CONTACT_URL is set', () => {
    const ui = footerUi('https://example.com/contact');
    ui.footer_links.enabled = false;
    mountHelp(ui);

    expect(contactLink().attributes('href')).toBe('https://example.com/contact');
  });

  it.each([
    ['empty', ''],
    ['blank', '   '],
    ['null', null],
  ])('hides the card when the Contact URL is %s', (_label, url) => {
    mountHelp(footerUi(url));

    expect(contactCard().exists()).toBe(false);
    expect(wrapper.text()).not.toContain('web.help.still_need_help');
  });

  it('hides the card when footer_links is absent', () => {
    mountHelp();

    expect(contactCard().exists()).toBe(false);
  });

  it('has no link to the removed feedback page', () => {
    mountHelp(footerUi('https://example.com/contact'));

    expect(wrapper.find('a[href="/feedback"]').exists()).toBe(false);
  });
});

// src/tests/apps/secret/components/receipt/ReceiptFAQ.spec.ts

import ReceiptFAQ from '@/apps/secret/components/receipt/ReceiptFAQ.vue';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';

enableAutoUnmount(afterEach);

const burnKeys = [
  'web.receipt.what_happens_when_i_burn_a_secret',
  'web.receipt.whats_the_burn_feature',
];

const mountFaq = (
  showSecret: boolean,
  capabilities: Record<string, boolean>,
  ui: Record<string, unknown> = {}
) =>
  mount(ReceiptFAQ, {
    props: {
      record: { created: new Date(), expiration_in_seconds: 604800 } as never,
      details: { show_secret: showSecret, show_secret_link: true } as never,
    },
    global: {
      plugins: [
        createTestI18n(),
        createTestingPinia({
          createSpy: vi.fn,
          initialState: { bootstrap: { ui: { capabilities, ...ui } } },
        }),
      ],
      stubs: { RouterLink: true },
    },
  });

describe('ReceiptFAQ burn entries', () => {
  it.each([true, false])('explains burning when burn is enabled (show_secret=%s)', (showSecret) => {
    const html = mountFaq(showSecret, {}).html();
    expect(burnKeys.some((key) => html.includes(key))).toBe(true);
  });

  it.each([true, false])('says nothing about burning when burn is off (show_secret=%s)', (showSecret) => {
    const html = mountFaq(showSecret, { burn: false }).html();
    burnKeys.forEach((key) => expect(html).not.toContain(key));
  });
});

describe('ReceiptFAQ contact link', () => {
  const contactUi = (url: string) => ({
    footer_links: {
      enabled: false,
      groups: [{ name: 'support', links: [{ i18n_key: 'web.footer.contact', url }] }],
    },
  });
  const contactLink = (wrapper: ReturnType<typeof mountFaq>) =>
    wrapper.find('[data-testid="receipt-faq-contact-link"]');

  it('is absent when no contact URL is configured', () => {
    expect(contactLink(mountFaq(true, {})).exists()).toBe(false);
  });

  it('links to the configured contact URL', () => {
    const link = contactLink(mountFaq(true, {}, contactUi('https://example.com/intake/support')));

    expect(link.attributes('href')).toBe('https://example.com/intake/support');
    expect(link.attributes('target')).toBe('_blank');
    expect(link.attributes('rel')).toBe('noopener noreferrer');
    expect(link.text()).toBe('web.help.contact_support');
  });

  it('opens a relative contact URL in the same tab', () => {
    const link = contactLink(mountFaq(true, {}, contactUi('/contact')));

    expect(link.attributes('href')).toBe('/contact');
    expect(link.attributes('target')).toBeUndefined();
  });
});

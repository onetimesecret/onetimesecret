// src/tests/apps/secret/components/branded/BrandedHero.spec.ts
//
// Guards the shared branded hero (logo + headline + subline) that
// BrandedHomepage and BrandedMastHead render through:
//   1. Font tokens: the h1 binds headingFontClass (heading_font, falling back
//      to font_family) while the root binds the body fontFamilyClass — the
//      heading token must never degrade to the body font (the masthead
//      regression this component exists to prevent).
//   2. Logo behaviour: banner-friendly sizing (fixed height, natural width),
//      hidden entirely when absent or broken — no generic placeholder on a
//      branded page — and wrapped in a router-link only when the call site
//      asks for one.

import { mount, VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { createTestingPinia } from '@pinia/testing';
import { createTestI18n } from '@tests/setup';
import { nextTick } from 'vue';
import BrandedHero from '@/apps/secret/components/branded/BrandedHero.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';

const i18n = createTestI18n();

interface Overrides {
  domain_logo?: string | null;
  display_domain?: string;
  domain_branding?: Record<string, unknown>;
}

interface HeroProps {
  title?: string;
  subtitle?: string;
  logoLinkTo?: string;
}

const mountHero = (props: HeroProps = {}, overrides: Overrides = {}): VueWrapper => {
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        domain_strategy: 'custom',
        // `in` (not `??`) so an explicit null override reads as "no logo".
        domain_logo:
          'domain_logo' in overrides
            ? overrides.domain_logo
            : 'https://cdn.example/acme-logo.png',
        domains_enabled: true,
        display_domain: overrides.display_domain ?? 'secrets.acme.com',
        site_host: 'onetimesecret.com',
        canonical_domain: 'onetimesecret.com',
        domain_id: 'cd_acme',
        domain_branding: overrides.domain_branding ?? {
          description: 'Acme Corp',
          primary_color: '#36454F',
          corner_style: 'rounded',
          font_family: 'serif',
          heading_font: 'slab',
          button_text_light: true,
        },
      },
    },
  });

  return mount(BrandedHero, {
    props: {
      title: 'Send a secret',
      subtitle: 'Deliver sensitive information securely',
      ...props,
    },
    global: {
      plugins: [i18n, pinia],
      stubs: {
        RouterLink: { template: '<a><slot /></a>', props: ['to'] },
      },
    },
  });
};

describe('BrandedHero font tokens', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  it('binds the heading font token (not the body font) on the h1', async () => {
    wrapper = mountHero();
    await nextTick();

    const h1 = wrapper.find('h1');
    expect(h1.exists()).toBe(true);
    expect(h1.classes()).toContain('font-brand-slab');
    expect(h1.classes()).not.toContain('font-serif');
    expect(h1.text()).toBe('Send a secret');
  });

  it('binds the body font token on the root so the subtitle inherits it', async () => {
    wrapper = mountHero();
    await nextTick();

    expect(wrapper.classes()).toContain('font-serif');
    expect(wrapper.classes()).not.toContain('font-brand-slab');
    expect(wrapper.find('p').text()).toBe('Deliver sensitive information securely');
  });

  it('falls back to the body font on the h1 when heading_font is unset', async () => {
    wrapper = mountHero({}, {
      domain_branding: {
        description: 'Acme Corp',
        primary_color: '#36454F',
        font_family: 'serif',
      },
    });
    await nextTick();

    expect(wrapper.find('h1').classes()).toContain('font-serif');
  });
});

describe('BrandedHero logo', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  it('renders banner-friendly sizing classes (fixed height, natural width)', async () => {
    wrapper = mountHero();
    await nextTick();

    const img = wrapper.find('img');
    expect(img.exists()).toBe(true);
    expect(img.classes()).toContain('h-16');
    expect(img.classes()).toContain('w-auto');
    expect(img.classes()).toContain('max-w-full');
    expect(img.classes()).toContain('object-contain');
  });

  it('uses the brand display name as the logo alt', async () => {
    wrapper = mountHero();
    await nextTick();

    expect(wrapper.find('img').attributes('alt')).toBe('Acme Corp');
  });

  it.each([
    { description: 'Acme Corp', domain: 'vault.example', link: '/', name: 'Acme Corp' },
    { description: '', domain: 'vault.example', link: '/', name: 'vault.example' },
    { description: '   ', domain: 'vault.example', link: '/', name: 'vault.example' },
    { description: '\u00a0', domain: 'vault.example', link: '/', name: 'vault.example' },
    { description: '   ', domain: 'vault.example', link: undefined, name: 'vault.example' },
    { description: '   ', domain: '  ', link: '/', name: 'Secure Links' },
  ])('names both logo variants with $name (case $#)', async ({ description, domain, link, name }) => {
    wrapper = mountHero(
      { title: undefined, subtitle: undefined, logoLinkTo: link },
      {
        display_domain: domain,
        domain_branding: {
          description,
          primary_color: '#36454F',
          logo_dark_url: 'https://cdn.example/acme-logo-dark.png',
        },
      }
    );
    await nextTick();

    expect(wrapper.find('a').exists()).toBe(!!link);
    const images = wrapper.findAll(link ? 'a img' : 'img');
    expect(images.map((image) => image.attributes('alt'))).toEqual([name, name]);
  });

  it('hides the logo block entirely when no logo is configured', async () => {
    wrapper = mountHero({}, { domain_logo: null });
    await nextTick();

    expect(wrapper.find('img').exists()).toBe(false);
    // No placeholder either — the hero degrades to text-only.
    expect(wrapper.find('svg').exists()).toBe(false);
  });

  it('hides the logo block after the image fails to load', async () => {
    wrapper = mountHero();
    await nextTick();

    await wrapper.find('img').trigger('error');

    expect(wrapper.find('img').exists()).toBe(false);
    expect(wrapper.find('svg').exists()).toBe(false);
  });

  it('carries the logo→heading gap on the image, so a 404 leaves no phantom spacing', async () => {
    wrapper = mountHero();
    await nextTick();

    // The mb-8 gap rides on the image, not the surviving logoUri-gated wrapper.
    expect(wrapper.find('img').classes()).toContain('mb-8');

    await wrapper.find('img').trigger('error');

    // The image (and its margin) are gone; nothing keeps a 2rem gap above the
    // heading. The wrapper survives (logoUri is still non-null) but is empty.
    expect(wrapper.find('img').exists()).toBe(false);
    expect(wrapper.find('.mb-8').exists()).toBe(false);
  });

  it('wraps the logo in a router-link only when logoLinkTo is passed', async () => {
    wrapper = mountHero({ logoLinkTo: '/' });
    await nextTick();

    const link = wrapper.find('a');
    expect(link.exists()).toBe(true);
    expect(link.find('img').exists()).toBe(true);
  });

  it.each([
    ['/', 'web.layout.return_home'],
    ['/team', 'web.receipt.open_link'],
  ])('keeps the link to %s named after a failed load and retries a new URL', async (to, label) => {
    wrapper = mountHero({ logoLinkTo: to, title: undefined, subtitle: undefined });
    const link = wrapper.get('a').element;

    await wrapper.get('img').trigger('error');
    expect(wrapper.find('img').exists()).toBe(false);
    expect(wrapper.get('a').element).toBe(link);
    expect(wrapper.get('a').text()).toBe(label);

    useBootstrapStore().$patch({ domain_logo: '/replacement.svg' });
    await nextTick();
    expect(wrapper.get('a img').attributes('src')).toBe('/replacement.svg');
    expect(wrapper.get('a').text()).toBe('');
  });

  it('keeps a usable light logo linked after a dark error and labels a later light error', async () => {
    wrapper = mountHero(
      { logoLinkTo: '/' },
      {
        domain_branding: {
          description: 'Acme Corp',
          primary_color: '#36454F',
          logo_dark_url: 'https://cdn.example/acme-logo-dark.png',
        },
      }
    );
    await wrapper.get('[data-testid="logo-dark"]').trigger('error');
    expect(wrapper.get('a img').attributes('alt')).toBe('Acme Corp');
    expect(wrapper.get('a').text()).toBe('');

    await wrapper.get('img').trigger('error');
    expect(wrapper.get('a').text()).toBe('web.layout.return_home');
    expect(wrapper.get('h1').text()).toBe('Send a secret');
  });

  it('renders a bare img when logoLinkTo is absent', async () => {
    wrapper = mountHero();
    await nextTick();

    expect(wrapper.find('img').exists()).toBe(true);
    expect(wrapper.find('a').exists()).toBe(false);

    await wrapper.get('img').trigger('error');
    expect(wrapper.find('a').exists()).toBe(false);
    expect(wrapper.text()).not.toContain('web.layout.return_home');
  });
});

describe('BrandedHero dark logo variant', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  // The tenant's BrandSettings.logo_dark_url reaches the hero through the
  // identity resolver's logoDarkSource and BrandMark's class-based dark swap —
  // the same seam MastHead uses.
  it('renders the tenant dark logo (BrandMark dark swap) when configured', async () => {
    wrapper = mountHero(
      {},
      {
        domain_branding: {
          description: 'Acme Corp',
          primary_color: '#36454F',
          logo_dark_url: 'https://cdn.example/acme-logo-dark.png',
        },
      }
    );
    await nextTick();

    const dark = wrapper.find('[data-testid="logo-dark"]');
    expect(dark.exists()).toBe(true);
    expect(dark.attributes('src')).toBe('https://cdn.example/acme-logo-dark.png');
    expect(dark.classes()).toContain('hidden');
    expect(dark.classes()).toContain('dark:block');
    // The light logo is swapped out in dark mode.
    expect(wrapper.find('[data-testid="brand-logo"]').classes()).toContain('dark:hidden');
  });

  it('renders only the light logo when no dark variant is configured', async () => {
    wrapper = mountHero();
    await nextTick();

    expect(wrapper.find('[data-testid="logo-dark"]').exists()).toBe(false);
    expect(wrapper.findAll('img')).toHaveLength(1);
    // The lone light logo carries no dark:hidden — nothing to swap to.
    expect(wrapper.find('[data-testid="brand-logo"]').classes()).not.toContain('dark:hidden');
  });
});

describe('BrandedHero logo-only', () => {
  let wrapper: VueWrapper;

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  // The reveal/confirm case opens with the logo but supplies its own heading
  // + instructions, so the hero must render the logo alone — no empty h1/p.
  it('renders the logo alone when title and subtitle are omitted', async () => {
    wrapper = mountHero({ title: undefined, subtitle: undefined });
    await nextTick();

    expect(wrapper.find('img').exists()).toBe(true);
    expect(wrapper.find('h1').exists()).toBe(false);
    expect(wrapper.find('p').exists()).toBe(false);
  });

  it('still links the logo when logoLinkTo is passed without title/subtitle', async () => {
    wrapper = mountHero({ title: undefined, subtitle: undefined, logoLinkTo: '/' });
    await nextTick();

    const link = wrapper.find('a');
    expect(link.exists()).toBe(true);
    expect(link.find('img').exists()).toBe(true);
  });
});

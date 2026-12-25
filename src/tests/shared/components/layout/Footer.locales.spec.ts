// Exercise the footer links with the same compiled messages the app loads.
import { readdirSync } from 'node:fs';
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import WorkspaceFooter from '@/apps/workspace/components/layout/WorkspaceFooter.vue';
import { createI18nInstance } from '@/i18n';
import ManagementFooter from '@/shared/components/layout/ManagementFooter.vue';
import TransactionalFooter from '@/shared/components/layout/TransactionalFooter.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';

vi.mock('vue-router', () => ({ useRoute: () => ({ path: '/dashboard' }) }));
vi.mock('@/shared/stores', () => ({
  useDomainsStore: () => ({ count: 0 }),
  useReceiptListStore: () => ({ count: 0 }),
}));

enableAutoUnmount(afterEach);
const locales = readdirSync('generated/locales')
  .filter(file => file.endsWith('.json'))
  .map(file => file.slice(0, -5))
  .sort();
const release = 'a[href*="/releases/tag/v"]';
const attribution = 'span[title] > a:not([href*="/releases/tag/v"])';
const product = 'Harbor Desk';

describe.each([
  { name: 'transactional', component: TransactionalFooter },
  { name: 'management', component: ManagementFooter },
  { name: 'workspace', component: WorkspaceFooter },
])('$name footer', ({ component }) => {
  function render(state: Record<string, unknown> = {}, displayPoweredBy = false) {
    const i18n = createI18nInstance();
    const pinia = createTestingPinia({
      createSpy: vi.fn,
      stubActions: false,
      initialState: {
        bootstrap: {
          domain_strategy: 'canonical',
          brand_product_name: product,
          authenticated: true,
          ui: { show_version: true },
          ot_version: '1.0.0',
          ot_version_long: '1.0.0-test',
          ...state,
        },
      },
    });
    const page = mount(component, {
      props: { displayVersion: true, displayPoweredBy, displayToggles: false, displayFooterLinks: false },
      global: { plugins: [i18n.instance, pinia], stubs: { RouterLink: true, OIcon: true } },
    });
    return { ...i18n, page, bootstrap: useBootstrapStore(pinia) };
  }

  it('names the installation on release links and localizes both titles', async () => {
    expect(locales).toContain('en');
    expect(locales.length).toBeGreaterThan(1);
    const { page, setLocale, composer } = render({}, true);
    for (const code of locales) {
      await setLocale(code);
      await flushPromises();
      expect(composer.locale.value).toBe(code);
      const title = `${product} ${composer.t('web.COMMON.version')}`;
      expect(page.get(release).text()).toBe('v1.0.0-test');
      expect(page.get(release).attributes('aria-label')).toBe(composer.t('web.layout.release_notes'));
      expect.soft(page.get(release).element.parentElement?.title, code).toBe(title);
      // The attribution links to the product's website, not to a version.
      expect.soft(page.get(attribution).element.parentElement?.title, code).toBe(product);
      expect.soft(page.get(attribution).text(), code).toContain(product);
    }
  });

  it('opens both links in a new tab', () => {
    const { page } = render({}, true);

    for (const link of [release, attribution]) {
      expect.soft(page.get(link).attributes('target')).toBe('_blank');
      expect.soft(page.get(link).attributes('rel')).toBe('noopener noreferrer');
    }
  });

  it('separates the two with a mark that screen readers skip', async () => {
    const { page } = render({}, true);
    const cell = page.get(release).element.parentElement!.parentElement!;
    const between = [...cell.children].filter((child) => !child.querySelector('a'));

    expect(between.map((mark) => [mark.textContent?.trim(), mark.getAttribute('aria-hidden')]))
      .toEqual([['•', 'true']]);

    await page.setProps({ displayPoweredBy: false });
    expect(cell.children).toHaveLength(1);
  });

  it('updates the version-only title when the product changes', async () => {
    const { page, bootstrap } = render({ brand_product_name: null, domain_strategy: 'subdomain' });
    expect(page.find(attribution).exists()).toBe(false);
    for (const [setting, label] of [[null, 'Secure Links'], [product, product], ['', 'Secure Links']] as const) {
      bootstrap.brand_product_name = setting;
      await flushPromises();
      expect.soft(page.get(release).element.parentElement?.title).toBe(`${label} Version`);
    }
  });

  it.each([null, '', product])('names the fallback attribution with setting %j', async setting => {
    const { page, setLocale } = render({ authenticated: false, brand_product_name: setting });
    expect(page.find(release).exists()).toBe(false);
    const expected = setting || 'Secure Links';
    for (const code of locales) {
      await setLocale(code);
      await flushPromises();
      expect.soft(page.get(attribution).text(), code).toContain(expected);
      expect.soft(page.get(attribution).element.parentElement?.title, code).toBe(expected);
    }
  });

  it.each([
    { domain_strategy: 'custom' },
    { domain_strategy: 'invalid' },
    { domain_strategy: 'canonical', domain_logo: '/tenant.svg' },
  ])('keeps the version separate from the installation on %j', state => {
    const { page } = render(state);
    expect(page.find(attribution).exists()).toBe(false);
    expect(page.get(release).element.parentElement?.title.trim()).toBe('Version');
  });

  it('shows attribution on an anonymous custom domain only when requested', async () => {
    const { page } = render({ authenticated: false, domain_strategy: 'custom' });
    expect(page.find(release).exists()).toBe(false);
    expect(page.find(attribution).exists()).toBe(false);
    await page.setProps({ displayPoweredBy: true });
    expect(page.get(attribution).text()).toBe(`Powered by ${product}`);
    expect(page.get(attribution).element.parentElement?.title).toBe(product);
  });
});

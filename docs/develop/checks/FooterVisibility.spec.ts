// D043. Characterize current rendering without prescribing a branding rule.
import { createTestingPinia } from '@pinia/testing';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, expect, it, vi } from 'vitest';
import { createI18nInstance } from '@/i18n';
import TransactionalFooter from '@/shared/components/layout/TransactionalFooter.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useProductIdentity } from '@/shared/stores/identityStore';

enableAutoUnmount(afterEach);

it.each([
  { strategy: 'canonical', identity: true, automatic: true },
  { strategy: 'invalid', identity: false, automatic: true },
  { strategy: 'custom', identity: false, automatic: false },
])('observes attribution and version controls on $strategy', async ({ strategy, identity, automatic }) => {
  const i18n = createI18nInstance();
  const pinia = createTestingPinia({
    createSpy: vi.fn,
    stubActions: false,
    initialState: {
      bootstrap: {
        domain_strategy: strategy,
        domain_logo: null,
        brand_product_name: 'Harbor Desk',
        authenticated: false,
        ui: { show_version: true },
        ot_version: '1.0.0',
        ot_version_long: '1.0.0-test',
      },
    },
  });
  const page = mount(TransactionalFooter, {
    props: { displayVersion: true, displayPoweredBy: false, displayFooterLinks: false, displayToggles: false },
    global: { plugins: [i18n.instance, pinia], stubs: { RouterLink: true, OIcon: true } },
  });
  await i18n.setLocale('en');
  const bootstrap = useBootstrapStore(pinia);

  async function observe(version: boolean, attribution: boolean) {
    await flushPromises();
    const release = page.find('a[href*="/releases/tag/v"]');
    const credit = page.find('span[title] > a:not([href*="/releases/tag/v"])');
    expect(release.exists()).toBe(version);
    expect(credit.exists()).toBe(attribution);
    if (version) expect(release.text()).toBe('v1.0.0-test');
    if (attribution) expect(credit.text()).toBe('Powered by Harbor Desk');
  }

  await observe(false, automatic);
  expect(useProductIdentity(pinia).showPlatformIdentity).toBe(identity);
  await page.setProps({ displayPoweredBy: true });
  await observe(false, true);

  bootstrap.authenticated = true;
  await observe(true, true);
  await page.setProps({ displayPoweredBy: false });
  await observe(true, false);
  await page.setProps({ displayVersion: false });
  await observe(false, automatic);
  await page.setProps({ displayVersion: true });
  bootstrap.$patch({ ui: { show_version: false } });
  await observe(false, automatic);
});

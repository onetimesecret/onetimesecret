// src/tests/shared/components/modals/JurisdictionList.spec.ts

import { flushPromises, mount } from '@vue/test-utils';
import { describe, expect, it } from 'vitest';
import { createMemoryHistory, createRouter } from 'vue-router';
import { createRealI18n } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import JurisdictionList from '@/shared/components/modals/settings/JurisdictionList.vue';

useRealRouter();

const canada = { identifier: 'ca', display_name_i18n_key: 'region.ca', domain: 'ca.example.test' };
const europe = { identifier: 'eu', display_name_i18n_key: 'region.eu', domain: 'eu.example.test' };

async function openRegions(currentJurisdiction: typeof canada | null) {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/account/region/available', component: JurisdictionList },
      { path: '/account/region/current', name: 'Current Region', component: {} },
    ],
  });
  await router.push('/account/region/available');
  const i18n = createRealI18n({
    en: {
      region: { ca: 'Kanada', eu: 'Europa' },
      web: {
        regions: {
          current: 'Aktuell',
          jurisdiction_display_name_iscurrentjurisdiction_: '{0} {1}',
        },
      },
    },
  });
  const wrapper = mount(JurisdictionList, {
    props: { jurisdictions: [europe, canada], currentJurisdiction },
    global: { plugins: [router, i18n], stubs: { OIcon: true, RouterLink: false } },
  });
  return { router, wrapper };
}

describe('Available Regions', () => {
  it('opens the current region in account settings and keeps other sign-up links', async () => {
    const { router, wrapper } = await openRegions({ ...canada });
    const current = wrapper.get('a[aria-current="true"]');
    expect(current.attributes('href')).toBe('/account/region/current');
    expect(wrapper.get('a:not([aria-current])').attributes('href')).toBe(
      'https://eu.example.test/signup'
    );

    await current.trigger('click');
    await flushPromises();
    expect(router.currentRoute.value.path).toBe('/account/region/current');
    wrapper.unmount();
  });

  it('names the current link in the same language as its badge', async () => {
    const { wrapper } = await openRegions(canada);
    expect(wrapper.get('a[aria-current]').attributes('aria-label')).toBe('Kanada (Aktuell)');
    wrapper.unmount();
  });

  it('keeps every sign-up link when no current region is configured', async () => {
    const { wrapper } = await openRegions(null);
    expect(wrapper.find('[aria-current]').exists()).toBe(false);
    expect(wrapper.findAll('a').map((link) => link.attributes('href'))).toEqual([
      'https://eu.example.test/signup',
      'https://ca.example.test/signup',
    ]);
    wrapper.unmount();
  });
});

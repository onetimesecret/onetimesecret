// src/tests/apps/secret/conceal/IncomingFormAvailability.spec.ts

import IncomingForm from '@/apps/secret/conceal/IncomingForm.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { useRealRouter } from '@tests/utils/routerSetup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it } from 'vitest';
import { createMemoryHistory, createRouter } from 'vue-router';

useRealRouter();
enableAutoUnmount(afterEach);

describe('IncomingForm on the main site', () => {
  it.each([
    { enabled: false, recipients: [], unavailable: true },
    {
      enabled: true,
      recipients: [{ digest: 'abc', display_name: 'Support' }],
      unavailable: false,
    },
  ])('shows the unavailable state: $unavailable', async ({ enabled, recipients, unavailable }) => {
    const { pinia, api, axiosMock } = await setupTestPinia({ mountApp: false });
    useBootstrapStore().$patch({ domain_strategy: 'canonical' });
    axiosMock!.onGet('/api/incoming/config').reply(200, { config: { enabled, recipients } });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: '/incoming', component: { render: () => null } }],
    });
    await router.push('/incoming');
    const wrapper = mount(IncomingForm, {
      global: { plugins: [pinia, createTestI18n(), router], provide: { api } },
    });
    await flushPromises();

    expect(wrapper.find('[data-testid="incoming-feature-disabled"]').exists()).toBe(unavailable);
    expect(wrapper.find('form').exists()).toBe(!unavailable);
    expect(wrapper.find('textarea').exists()).toBe(!unavailable);
    expect(wrapper.find('[data-testid="incoming-form-submit"]').exists()).toBe(!unavailable);
    if (unavailable) {
      expect(wrapper.text()).toContain('incoming.feature_disabled_title');
      expect(wrapper.text()).toContain('incoming.feature_disabled_description');
    }
  });
});

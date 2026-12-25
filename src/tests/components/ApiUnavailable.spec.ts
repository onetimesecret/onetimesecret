// src/tests/components/ApiUnavailable.spec.ts

import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { createI18n } from 'vue-i18n';

import ApiUnavailable from '@/shared/components/errors/ApiUnavailable.vue';
import { useAuthStore } from '@/shared/stores/authStore';

describe('ApiUnavailable', () => {
  const i18n = createI18n({ legacy: false, locale: 'en', missingWarn: false, fallbackWarn: false });
  let wrapper: ReturnType<typeof mount>;

  async function mountNotice(isUserPresent: boolean) {
    const pinia = createTestingPinia({ createSpy: vi.fn });
    // @ts-expect-error createTestingPinia makes getters writable
    useAuthStore(pinia).isUserPresent = isUserPresent;
    wrapper = mount(ApiUnavailable, { attachTo: document.body, global: { plugins: [pinia, i18n] } });
    await flushPromises();
  }

  afterEach(() => wrapper.unmount());

  it('gives a visitor the reason, moves focus to it, and offers no sign-out', async () => {
    await mountNotice(false);
    const heading = wrapper.get('h1');
    expect(document.activeElement).toBe(heading.element);
    expect(wrapper.findAll('p')).toHaveLength(2);
    expect(wrapper.find('[data-testid="api-unavailable-logout"]').exists()).toBe(false);
  });

  it('lets a signed-in user sign out by a page load, which needs no API', async () => {
    await mountNotice(true);
    expect(wrapper.get('[data-testid="api-unavailable-logout"]').attributes('href')).toBe('/logout');
  });
});

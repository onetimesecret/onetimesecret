// src/tests/composables/useAuthRegions.spec.ts

import { useAuthRegions } from '@/shared/composables/useAuthRegions';
import { useJurisdictionStore } from '@/shared/stores/jurisdictionStore';
import { createTestingPinia } from '@pinia/testing';
import { mount } from '@vue/test-utils';
import { createTestI18n } from '@tests/setup';
import { describe, expect, it, vi } from 'vitest';

function region(identifier: string) {
  return {
    identifier,
    display_name_i18n_key: 'web.regions.jurisdictions.' + identifier.toLowerCase() + '.name',
    domain: identifier.toLowerCase() + '.example.com',
  };
}

function setup(custom = false) {
  const current = region('US');
  let regions!: ReturnType<typeof useAuthRegions>;
  const wrapper = mount({
    setup() {
      regions = useAuthRegions();
      return () => null;
    },
  }, {
    global: {
      plugins: [
        createTestI18n(),
        createTestingPinia({
          createSpy: vi.fn,
          initialState: {
            bootstrap: { domain_strategy: custom ? 'custom' : 'canonical' },
            jurisdiction: {
              enabled: true,
              currentJurisdiction: current,
              jurisdictions: [region('CA'), current, region('EU'), { ...region('UK'), enabled: false }],
            },
          },
        }),
      ],
    },
  });
  return { wrapper, regions, store: useJurisdictionStore() };
}

describe('regional account navigation', () => {
  it('puts EU first on US, preserving configured order elsewhere', () => {
    const { wrapper, regions, store } = setup();
    const names = () => regions.value?.others.map((r) => r.identifier);
    expect(names()).toEqual(['EU', 'CA']);
    store.currentJurisdiction = region('CA');
    expect(names()).toEqual(['US', 'EU']);
    wrapper.unmount();
  });

  it('hides options on a custom domain', () => {
    const { wrapper, regions } = setup(true);
    expect(regions.value).toBeNull();
    wrapper.unmount();
  });

  it('requires enabled regions, a current site and an alternative', () => {
    const { wrapper, regions, store } = setup();
    store.enabled = false;
    expect(regions.value).toBeNull();
    store.enabled = true;
    store.currentJurisdiction = null;
    expect(regions.value).toBeNull();
    store.currentJurisdiction = region('US');
    store.jurisdictions = [region('US')];
    expect(regions.value).toBeNull();
    wrapper.unmount();
  });
});

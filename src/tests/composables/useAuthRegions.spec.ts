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
  const wrapper = mount({
    setup: () => ({ regions: useAuthRegions() }),
    template: '<div />',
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
  return { wrapper, store: useJurisdictionStore() };
}

describe('regional account navigation', () => {
  it('puts EU first on US, preserving configured order elsewhere', () => {
    const { wrapper, store } = setup();
    const names = () => wrapper.vm.regions?.others.map((r) => r.identifier);
    expect(names()).toEqual(['EU', 'CA']);
    store.currentJurisdiction = region('CA');
    expect(names()).toEqual(['US', 'EU']);
    wrapper.unmount();
  });

  it('hides options on a custom domain', () => {
    const { wrapper } = setup(true);
    expect(wrapper.vm.regions).toBeNull();
    wrapper.unmount();
  });

  it('requires enabled regions, a current site and an alternative', () => {
    const { wrapper, store } = setup();
    store.enabled = false;
    expect(wrapper.vm.regions).toBeNull();
    store.enabled = true;
    store.currentJurisdiction = null;
    expect(wrapper.vm.regions).toBeNull();
    store.currentJurisdiction = region('US');
    store.jurisdictions = [region('US')];
    expect(wrapper.vm.regions).toBeNull();
    wrapper.unmount();
  });
});

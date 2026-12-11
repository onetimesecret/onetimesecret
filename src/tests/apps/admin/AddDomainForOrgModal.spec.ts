// src/tests/apps/admin/AddDomainForOrgModal.spec.ts

import { mount } from '@vue/test-utils';
import { beforeEach, describe, expect, it, vi } from 'vitest';

let bootstrapDomains: Record<string, unknown> | undefined;
vi.mock('@/services/bootstrap.service', () => ({
  getBootstrapValue: (key: string) => (key === 'domains' ? bootstrapDomains : undefined),
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name', 'class', 'size', 'aria-label'],
  },
}));

// Render the headlessui modal synchronously and in place.
vi.mock('@headlessui/vue', () => ({
  Dialog: {
    name: 'Dialog',
    template: '<div role="dialog" @close="$emit(\'close\')"><slot /></div>',
    props: ['class'],
    emits: ['close'],
  },
  DialogPanel: {
    name: 'DialogPanel',
    template: '<div class="dialog-panel" :data-testid="$attrs[\'data-testid\']"><slot /></div>',
    props: ['class'],
  },
  DialogTitle: { name: 'DialogTitle', template: '<h3><slot /></h3>', props: ['as', 'class'] },
  TransitionRoot: {
    name: 'TransitionRoot',
    template: '<div v-if="show"><slot /></div>',
    props: ['as', 'show'],
  },
  TransitionChild: { name: 'TransitionChild', template: '<div><slot /></div>', props: ['as'] },
}));

import AddDomainForOrgModal from '@/apps/admin/components/AddDomainForOrgModal.vue';
import { createTestI18n } from '@tests/setup';

const i18n = createTestI18n();

function mountModal() {
  return mount(AddDomainForOrgModal, {
    props: { open: true, org: null },
    global: { plugins: [i18n] },
  });
}

describe('AddDomainForOrgModal strategy badge', () => {
  beforeEach(() => {
    bootstrapDomains = undefined;
  });

  it.each(['approximated', 'caddy_on_demand'])(
    'says an adopted record keeps its own strategy when the install is on %s',
    (strategy) => {
      bootstrapDomains = { validation_strategy: strategy };
      const wrapper = mountModal();

      expect(wrapper.find('[data-testid="strategy-badge"]').text()).toContain(strategy);
      const note = wrapper.find('[data-testid="strategy-adoption-note"]');
      expect(note.exists()).toBe(true);
      expect(note.text()).toBe('web.admin.domains.addDomain.strategyAdoptionNote');
    }
  );

  it('omits the note on a passthrough install, where per-domain strategies are ignored', () => {
    bootstrapDomains = { validation_strategy: 'passthrough' };
    const wrapper = mountModal();

    expect(wrapper.find('[data-testid="strategy-badge"]').text()).toContain('passthrough');
    expect(wrapper.find('[data-testid="strategy-adoption-note"]').exists()).toBe(false);
  });

  it.each([undefined, {}, { validation_strategy: '' }])(
    'warns about adoption without displaying a strategy when the bootstrap provides %j',
    (domains) => {
      bootstrapDomains = domains;
      const wrapper = mountModal();

      expect(wrapper.find('[data-testid="strategy-adoption-note"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="strategy-badge"]').exists()).toBe(false);
    }
  );
});

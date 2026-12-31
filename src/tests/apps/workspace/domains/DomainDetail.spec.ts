// src/tests/apps/workspace/domains/DomainDetail.spec.ts

import { flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, it, expect, vi } from 'vitest';
import { ref } from 'vue';
import { onBeforeRouteLeave } from 'vue-router';
import DomainDetail from '@/apps/workspace/domains/DomainDetail.vue';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: (key: string) => key }),
}));

vi.mock('vue-router', () => ({
  useRoute: vi.fn(() => ({ path: '/', query: {}, params: {} })),
  useRouter: vi.fn(() => ({ push: mockPush })),
  onBeforeRouteLeave: vi.fn(),
  onBeforeRouteUpdate: vi.fn(),
  RouterLink: {
    name: 'RouterLink',
    template: '<a><slot /></a>',
    props: ['to'],
  },
}));

// Keep the real confirmation and its buttons. The focus trap requires browser layout.
vi.mock('focus-trap-vue', () => ({
  FocusTrap: { template: '<div><slot /></div>' },
}));

// Bypass Pinia's storeToRefs plumbing — feed it plain objects of refs.
vi.mock('pinia', () => ({
  storeToRefs: (store: Record<string, unknown>) => store,
}));

const mockDomain = ref<Record<string, unknown> | null>(null);
const mockLoading = ref(false);
const mockRole = ref('owner');
const mockPush = vi.fn();
const mockDeleteDomain = vi.fn();
const mockInitialize = vi.fn();
const mockUpdateHomepageConfig = vi.fn();
const mockNotifyShow = vi.fn();

vi.mock('@/shared/composables/useResourcePermissions', () => ({
  useTargetDomainPermissions: () => ({ permission: ref({ permissions: { can_manage_incoming: true } }) }),
}));

vi.mock('@/shared/composables/useDomain', () => ({
  useDomain: () => ({
    domain: mockDomain,
    isLoading: mockLoading,
    initialize: mockInitialize,
  }),
}));

vi.mock('@/shared/composables/useDomainsManager', () => ({
  useDomainsManager: () => ({
    deleteDomain: mockDeleteDomain,
    updateHomepageConfig: mockUpdateHomepageConfig,
  }),
}));

const mockCan = vi.fn((_entitlement: string) => true);

vi.mock('@/shared/composables/useEntitlements', () => ({
  useEntitlements: () => ({ can: (entitlement: string) => mockCan(entitlement) }),
}));

vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: () => ({ show: mockNotifyShow }),
}));

vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => ({
    organizations: ref([{ extid: 'org_ext_123', current_user_role: mockRole }]),
  }),
}));

const mockNetworkRulesUiEnabled = vi.fn(() => true);

vi.mock('@/utils/features', () => ({
  isDomainOwnershipChecked: () => false,
  isOrgsCustomMailEnabled: () => false,
  isOrgsHomepageNetworkRulesUiEnabled: () => mockNetworkRulesUiEnabled(),
  isOrgsIncomingSecretsEnabled: () => true,
}));

vi.mock('@/apps/workspace/components/dashboard/DomainHeader.vue', () => ({
  default: { name: 'DomainHeader', template: '<div />', props: ['domain', 'hasUnsavedChanges', 'orgid', 'externalPath'] },
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span />', props: ['collection', 'name', 'class'] },
}));

function mountDetail(attachTo?: HTMLElement) {
  return mount(DomainDetail, {
    attachTo,
    props: { extid: 'dm-test-extid', orgid: 'org_ext_123' },
    global: { stubs: { teleport: true } },
  });
}

describe('DomainDetail - removing a domain', () => {
  const domain = { extid: 'dm-test-extid', display_domain: 'north.example.test' };
  const button = (wrapper: ReturnType<typeof mountDetail>, key: string) =>
    wrapper.findAll('button').find((item) => item.text() === key);
  const remove = (wrapper: ReturnType<typeof mountDetail>) => button(wrapper, 'web.COMMON.remove');
  const confirm = '[data-testid="confirm-dialog-confirm"]';

  beforeEach(() => {
    mockDomain.value = { ...domain };
    mockInitialize.mockReset();
    mockDeleteDomain.mockReset().mockResolvedValue(true);
    mockPush.mockReset();
  });

  afterEach(() => {
    mockLoading.value = false;
    mockRole.value = 'owner';
  });

  it('waits for the first read before offering removal', async () => {
    mockLoading.value = true;
    mockDomain.value = null;
    const wrapper = mountDetail();
    expect(remove(wrapper)?.element.disabled).toBe(true);
    expect(button(wrapper, 'web.LABELS.reload')).toBeUndefined();

    mockDomain.value = domain;
    mockLoading.value = false;
    await wrapper.vm.$nextTick();
    expect(remove(wrapper)?.element.disabled).toBe(false);
    expect(mockDeleteDomain).not.toHaveBeenCalled();
  });

  it.each([
    ['failed read', null],
    ['blank name', { ...domain, display_domain: '  ' }],
    ['different domain', { ...domain, extid: 'dm-other' }],
  ] as const)('offers a fresh read instead of removal after a %s', async (_, record) => {
    mockDomain.value = record;
    const wrapper = mountDetail(document.body);
    expect(remove(wrapper)).toBeUndefined();
    expect(wrapper.get('[role="status"]').text()).toBe('web.domains.detail.load_failed');
    mockInitialize.mockImplementationOnce(() => {
      mockDomain.value = domain;
    });
    await button(wrapper, 'web.LABELS.reload')!.trigger('click');
    expect(mockInitialize).toHaveBeenCalledTimes(2);
    expect(document.activeElement).toBe(wrapper.get('[role="status"]').element);
    expect(remove(wrapper)?.element.disabled).toBe(false);
    expect(mockDeleteDomain).not.toHaveBeenCalled();
    wrapper.unmount();
  });

  it('names the domain, supports cancel, and removes only the confirmed domain', async () => {
    const wrapper = mountDetail();
    await remove(wrapper)!.trigger('click');
    expect(wrapper.get('#confirm-dialog-title').text()).toContain(domain.display_domain);
    await wrapper.get('[data-testid="confirm-dialog-cancel"]').trigger('click');
    expect(mockDeleteDomain).not.toHaveBeenCalled();
    expect(mockPush).not.toHaveBeenCalled();

    await remove(wrapper)!.trigger('click');
    await wrapper.get(confirm).trigger('click');
    await flushPromises();
    expect(mockDeleteDomain).toHaveBeenCalledExactlyOnceWith(domain.extid);
    expect(mockPush).toHaveBeenCalledExactlyOnceWith('/org/org_ext_123/domains');
  });

  it('dismisses an open confirmation if the displayed name changes', async () => {
    const wrapper = mountDetail();
    await remove(wrapper)!.trigger('click');
    expect(wrapper.find(confirm).exists()).toBe(true);
    mockDomain.value = { ...domain, display_domain: 'south.example.test' };
    await wrapper.vm.$nextTick();
    expect(wrapper.find(confirm).exists()).toBe(false);
    expect(mockDeleteDomain).not.toHaveBeenCalled();
  });

  it('keeps removal owner-only, including while the dialog is open', async () => {
    const wrapper = mountDetail();
    await remove(wrapper)!.trigger('click');
    mockRole.value = 'admin';
    await wrapper.vm.$nextTick();
    expect(remove(wrapper)).toBeUndefined();
    expect(wrapper.find(confirm).exists()).toBe(false);
    expect(mockDeleteDomain).not.toHaveBeenCalled();
  });

  it('stays on the detail page after a rejected removal', async () => {
    mockDeleteDomain.mockResolvedValueOnce(false);
    const wrapper = mountDetail();
    await remove(wrapper)!.trigger('click');
    await wrapper.get(confirm).trigger('click');
    await flushPromises();
    expect(mockPush).not.toHaveBeenCalled();
    expect(remove(wrapper)?.element.disabled).toBe(false);
  });

  it('waits for the homepage save and its refresh before removal', async () => {
    let finish!: () => void;
    mockUpdateHomepageConfig.mockResolvedValueOnce({ record: { enabled: true, secrets_mode: 'create' } });
    const wrapper = mountDetail();
    mockInitialize.mockReturnValueOnce(new Promise<void>((resolve) => {
      finish = resolve;
    }));
    wrapper.getComponent({ name: 'DomainHomepageSelector' }).vm.$emit('update:modelValue', 'create');
    await flushPromises();
    expect(mockInitialize).toHaveBeenCalledTimes(2);
    expect(remove(wrapper)?.element.disabled).toBe(true);
    finish();
    await flushPromises();
    expect(remove(wrapper)?.element.disabled).toBe(false);
  });

  it.each([
    [false, false],
    [true, false],
    [true, true],
  ])('checks unsaved rules before sending (discard %s, removed %s)', async (discard, removed) => {
    const prompt = vi.spyOn(window, 'confirm').mockReturnValue(discard);
    try {
      mockDeleteDomain.mockResolvedValueOnce(removed);
      const wrapper = mountDetail();
      wrapper.getComponent({ name: 'DomainHomepageNetworkAccess' }).vm.$emit('update:dirty', true);
      await remove(wrapper)!.trigger('click');
      await wrapper.get(confirm).trigger('click');
      await flushPromises();
      expect(prompt).toHaveBeenCalledOnce();
      expect(mockDeleteDomain).toHaveBeenCalledTimes(discard ? 1 : 0);
      expect(mockPush).toHaveBeenCalledTimes(removed ? 1 : 0);
      const leave = vi.mocked(onBeforeRouteLeave).mock.lastCall![0] as unknown as () => boolean;
      prompt.mockReturnValue(false);
      expect(leave()).toBe(removed);
    } finally {
      prompt.mockRestore();
    }
  });

  it('prevents a second removal and leaves later navigation alone', async () => {
    let finish!: () => void;
    mockDeleteDomain.mockReturnValueOnce(new Promise<boolean>((resolve) => {
      finish = () => resolve(true);
    }));
    const wrapper = mountDetail();
    await remove(wrapper)!.trigger('click');
    await wrapper.get(confirm).trigger('click');
    await flushPromises();
    expect(mockDeleteDomain).toHaveBeenCalledExactlyOnceWith(domain.extid);
    expect(remove(wrapper)?.element.disabled).toBe(true);
    expect(wrapper.getComponent({ name: 'DomainHomepageSelector' }).props('disabled')).toBe(true);
    expect(wrapper.getComponent({ name: 'DomainHomepageNetworkAccess' }).props('disabled')).toBe(true);
    wrapper.unmount();
    finish();
    await flushPromises();
    expect(mockPush).not.toHaveBeenCalled();
  });
});

describe('DomainDetail - homepage status line', () => {
  it('reports the incoming status when secrets_mode is incoming and ready', async () => {
    mockDomain.value = {
      homepage_config: { enabled: true, secrets_mode: 'incoming' },
      incoming_ready: true,
    };
    const wrapper = mountDetail();
    await wrapper.find('[data-testid="homepage-section-toggle"]').trigger('click');
    expect(wrapper.find('[data-testid="homepage-status"]').text()).toBe(
      'web.domains.homepage.status_incoming'
    );
  });

  it('degrades to the unready status when secrets_mode is incoming but incoming is not ready', async () => {
    // Regression: the stored choice can drift from what visitors actually see
    // (recipients removed elsewhere) — the backend fails closed to the
    // private trust card, so the status line must say so rather than
    // claiming the homepage is still interactive.
    mockDomain.value = {
      homepage_config: { enabled: true, secrets_mode: 'incoming' },
      incoming_ready: false,
    };
    const wrapper = mountDetail();
    await wrapper.find('[data-testid="homepage-section-toggle"]').trigger('click');
    expect(wrapper.find('[data-testid="homepage-status"]').text()).toBe(
      'web.domains.homepage.status_incoming_unready'
    );
  });

  it('reports the private status when the homepage is disabled', async () => {
    mockDomain.value = {
      homepage_config: { enabled: false, secrets_mode: 'incoming' },
      incoming_ready: false,
    };
    const wrapper = mountDetail();
    await wrapper.find('[data-testid="homepage-section-toggle"]').trigger('click');
    expect(wrapper.find('[data-testid="homepage-status"]').text()).toBe(
      'web.domains.homepage.status_private'
    );
  });
});

describe('DomainDetail - homepage save feedback', () => {
  beforeEach(() => {
    mockInitialize.mockReset();
    mockUpdateHomepageConfig.mockReset();
    mockNotifyShow.mockReset();
    mockDomain.value = {
      extid: 'dm-test-extid',
      homepage_config: { enabled: true, secrets_mode: 'create' },
      incoming_ready: false,
    };
  });

  // Mount, let the onMounted initialize() settle, then clear call history so
  // assertions only see what the save handler did.
  async function mountReady() {
    const wrapper = mountDetail();
    await flushPromises();
    mockInitialize.mockClear();
    mockUpdateHomepageConfig.mockClear();
    mockNotifyShow.mockClear();
    return wrapper;
  }

  const option = (choice: string) => `[data-testid="homepage-option-${choice}"]`;

  async function selectHomepage(wrapper: ReturnType<typeof mountDetail>, choice: string) {
    await wrapper.find('[data-testid="homepage-section-toggle"]').trigger('click');
    await wrapper.get(option(choice)).trigger('click');
    await flushPromises();
  }

  it('shows the success toast once the post-save refresh succeeds', async () => {
    mockUpdateHomepageConfig.mockResolvedValue({ record: { enabled: false } });
    mockInitialize.mockResolvedValue(true);

    const wrapper = await mountReady();
    await selectHomepage(wrapper, 'private');

    expect(mockUpdateHomepageConfig).toHaveBeenCalledTimes(1);
    expect(mockInitialize).toHaveBeenCalledTimes(1);
    expect(mockNotifyShow).toHaveBeenCalledWith(
      'web.domains.homepage.update_success',
      'success',
      'top'
    );
  });

  it.each([
    ['private', 'create'],
    ['create', 'private'],
  ])('can switch back from %s to %s after a failed refresh', async (saved, original) => {
    mockDomain.value = {
      extid: 'dm-test-extid',
      homepage_config: { enabled: original === 'create', secrets_mode: 'create' },
    };
    mockUpdateHomepageConfig
      .mockResolvedValueOnce({
        record: { enabled: saved === 'create', effective_enabled: false, secrets_mode: 'create' },
      })
      .mockResolvedValueOnce({ record: { enabled: original === 'create', secrets_mode: 'create' } });
    mockInitialize.mockResolvedValue(undefined);

    const wrapper = await mountReady();
    await selectHomepage(wrapper, saved);

    expect(mockInitialize).toHaveBeenCalledTimes(1);
    expect(mockNotifyShow).not.toHaveBeenCalled();
    expect(wrapper.get(option(saved)).attributes('aria-checked')).toBe('true');
    expect(wrapper.get('[data-testid="homepage-status"]').text()).toBe(
      `web.domains.homepage.status_${saved}`
    );
    await wrapper.get(option(original)).trigger('click');
    await flushPromises();
    expect(wrapper.get(option(original)).attributes('aria-checked')).toBe('true');
    expect(mockUpdateHomepageConfig).toHaveBeenCalledTimes(2);
    expect(mockUpdateHomepageConfig).toHaveBeenLastCalledWith(
      'dm-test-extid',
      original === 'private' ? { enabled: false } : { enabled: true, secrets_mode: 'create' },
      'owner'
    );
  });

  it('neither refetches nor notifies when the update itself fails', async () => {
    mockUpdateHomepageConfig.mockResolvedValue(undefined);

    const wrapper = await mountReady();
    await selectHomepage(wrapper, 'private');

    expect(mockInitialize).not.toHaveBeenCalled();
    expect(mockNotifyShow).not.toHaveBeenCalled();
  });

  it('keeps keyboard focus through an unconfirmed save and reload', async () => {
    const wrapper = mountDetail(document.body);
    try {
      await flushPromises();
      await wrapper.get('[data-testid="homepage-section-toggle"]').trigger('click');
      mockUpdateHomepageConfig.mockResolvedValueOnce(undefined);
      const selected = wrapper.get<HTMLButtonElement>(option('create'));
      selected.element.focus();
      await selected.trigger('keydown', { key: 'ArrowUp' });
      await flushPromises();
      const reload = wrapper.get('[data-testid="homepage-reload"]');
      expect(document.activeElement).toBe(reload.element);

      mockInitialize.mockImplementationOnce(() => {
        mockDomain.value = { extid: 'dm-test-extid', homepage_config: { enabled: false } };
        return true;
      });
      reload.element.dispatchEvent(new MouseEvent('click', { detail: 0 }));
      await flushPromises();
      expect(document.activeElement).toBe(wrapper.get(option('private')).element);
    } finally {
      wrapper.unmount();
    }
  });

  it('leaves focus where the user moved while the save was pending', async () => {
    const wrapper = mountDetail(document.body);
    try {
      await flushPromises();
      const toggle = wrapper.get<HTMLButtonElement>('[data-testid="homepage-section-toggle"]');
      await toggle.trigger('click');
      let finish!: () => void;
      mockUpdateHomepageConfig.mockReturnValueOnce(new Promise<void>((resolve) => {
        finish = resolve;
      }));
      await wrapper.get(option('create')).trigger('keydown', { key: 'ArrowUp' });
      toggle.element.focus();
      finish();
      await flushPromises();
      expect(wrapper.find('[data-testid="homepage-reload"]').exists()).toBe(true);
      expect(document.activeElement).toBe(toggle.element);
    } finally {
      wrapper.unmount();
    }
  });

  it('checks an unconfirmed save before offering the old choice again', async () => {
    mockUpdateHomepageConfig.mockResolvedValue(undefined);
    const wrapper = await mountReady();
    await selectHomepage(wrapper, 'private');

    const reload = '[data-testid="homepage-reload"]';
    expect(wrapper.find('[role="radiogroup"]').exists()).toBe(false);
    expect(wrapper.get('[role="alert"]').text()).toContain('web.domains.homepage.status_unconfirmed');
    const toggle = wrapper.get('[data-testid="homepage-section-toggle"]');
    await toggle.trigger('click');
    expect(wrapper.get('[data-testid="homepage-status"]').text()).toBe(
      'web.domains.homepage.status_unconfirmed'
    );
    await toggle.trigger('click');
    // Network saves also submit the enabled flag.
    expect(wrapper.getComponent({ name: 'DomainHomepageNetworkAccess' }).props('disabled')).toBe(true);
    mockInitialize.mockResolvedValueOnce(undefined);
    await wrapper.get(reload).trigger('click');
    await flushPromises();
    expect(wrapper.find('[role="radiogroup"]').exists()).toBe(false);
    expect(mockUpdateHomepageConfig).toHaveBeenCalledTimes(1);

    mockInitialize.mockImplementationOnce(() => {
      mockDomain.value = { extid: 'dm-test-extid', homepage_config: { enabled: false } };
      return true;
    });
    await wrapper.get(reload).trigger('click');
    await flushPromises();
    expect(wrapper.find(reload).exists()).toBe(false);
    expect(wrapper.get(option('private')).attributes('aria-checked')).toBe('true');
    await wrapper.get(option('create')).trigger('click');
    expect(mockUpdateHomepageConfig).toHaveBeenCalledTimes(2);
  });
});

describe('DomainDetail - unsaved network rules', () => {
  beforeEach(() => {
    mockDomain.value = {
      extid: 'dm-test-extid',
      homepage_config: {
        enabled: true,
        secrets_mode: 'create',
        allowed_cidrs: [],
        denied_cidrs: [],
      },
      incoming_ready: false,
    };
  });

  // useUnsavedRouteGuard's leave guard: true lets the navigation proceed.
  type LeaveGuard = () => boolean;

  function lastLeaveGuard(): LeaveGuard {
    const calls = vi.mocked(onBeforeRouteLeave).mock.calls;
    return calls[calls.length - 1][0] as unknown as LeaveGuard;
  }

  it('confirms before leaving while the network editor holds staged edits', async () => {
    const wrapper = mountDetail();
    await flushPromises();
    const guard = lastLeaveGuard();
    const confirmSpy = vi.spyOn(window, 'confirm').mockReturnValue(false);

    await wrapper
      .findComponent({ name: 'DomainHomepageNetworkAccess' })
      .vm.$emit('update:dirty', true);

    expect(guard()).toBe(false);
    expect(confirmSpy).toHaveBeenCalledWith('web.domains.unsaved_changes_confirmation');
    confirmSpy.mockRestore();
  });

  it('guards a reload or tab close only while the network editor holds staged edits', async () => {
    const addSpy = vi.spyOn(window, 'addEventListener');
    const removeSpy = vi.spyOn(window, 'removeEventListener');
    const wrapper = mountDetail();
    await flushPromises();
    expect(addSpy).not.toHaveBeenCalledWith('beforeunload', expect.any(Function));

    const editor = wrapper.findComponent({ name: 'DomainHomepageNetworkAccess' });
    await editor.vm.$emit('update:dirty', true);
    expect(addSpy).toHaveBeenCalledWith('beforeunload', expect.any(Function));

    await editor.vm.$emit('update:dirty', false);
    expect(removeSpy).toHaveBeenCalledWith('beforeunload', expect.any(Function));
    addSpy.mockRestore();
    removeSpy.mockRestore();
  });

  it('leaves without asking when nothing is staged', async () => {
    mountDetail();
    await flushPromises();
    const guard = lastLeaveGuard();
    const confirmSpy = vi.spyOn(window, 'confirm');

    expect(guard()).toBe(true);
    expect(confirmSpy).not.toHaveBeenCalled();
    confirmSpy.mockRestore();
  });
});

describe('DomainDetail - network rules flag and entitlement', () => {
  beforeEach(() => {
    mockDomain.value = {
      extid: 'dm-test-extid',
      homepage_config: {
        enabled: true,
        secrets_mode: 'create',
        allowed_cidrs: ['10.0.0.0/8'],
        denied_cidrs: [],
      },
      incoming_ready: false,
    };
  });

  afterEach(() => {
    mockCan.mockImplementation(() => true);
    mockNetworkRulesUiEnabled.mockImplementation(() => true);
  });

  it('locks the editor when the plan lacks homepage_network_rules', async () => {
    mockCan.mockImplementation((entitlement) => entitlement !== 'homepage_network_rules');
    const wrapper = mountDetail();
    await flushPromises();

    const editor = wrapper.findComponent({ name: 'DomainHomepageNetworkAccess' });
    expect(editor.props('lockReason')).toBe('plan');
    // Stored rules stay enforced after a downgrade, so the badge stays too.
    expect(wrapper.find('[data-testid="homepage-network-badge"]').exists()).toBe(true);
  });

  it('unlocks the editor when the plan includes homepage_network_rules', async () => {
    const wrapper = mountDetail();
    await flushPromises();

    const editor = wrapper.findComponent({ name: 'DomainHomepageNetworkAccess' });
    expect(editor.props('lockReason')).toBeNull();
  });

  it('locks stored rules by instance when the platform flag is off, whatever the plan', async () => {
    mockNetworkRulesUiEnabled.mockImplementation(() => false);
    const wrapper = mountDetail();
    await flushPromises();

    const editor = wrapper.findComponent({ name: 'DomainHomepageNetworkAccess' });
    expect(editor.props('lockReason')).toBe('instance');
    // The flag stops edits only; the stored rules are still enforced.
    expect(wrapper.find('[data-testid="homepage-network-badge"]').exists()).toBe(true);
  });

  it('hides the editor when the platform flag is off and no rules are stored', async () => {
    mockNetworkRulesUiEnabled.mockImplementation(() => false);
    mockDomain.value = {
      extid: 'dm-test-extid',
      homepage_config: { enabled: true, secrets_mode: 'create', allowed_cidrs: [], denied_cidrs: [] },
      incoming_ready: false,
    };
    const wrapper = mountDetail();
    await flushPromises();

    expect(wrapper.findComponent({ name: 'DomainHomepageNetworkAccess' }).exists()).toBe(false);
  });
});

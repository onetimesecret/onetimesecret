// src/tests/apps/workspace/account/OrganizationSettings.spec.ts

import OrganizationSettings from '@/apps/workspace/account/settings/OrganizationSettings.vue';
import { formatDisplayDateTime } from '@/utils/format';
import { captureConsole } from '@/tests/utils/appLogs';
import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createEventHook } from '@vueuse/core';
import { nextTick, reactive, ref } from 'vue';
import { createRealI18n, createTestI18n } from '@tests/setup';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

// Mock vue-router.
// `params` is a shared reactive object so tests can simulate a deep link
// (e.g. /org/on1abc123/activity) by setting `mockRouteParams.tab` before mount,
// and a later navigation that keeps the view mounted (Back/Forward, a link to
// another tab) by setting it after mount. Reset in beforeEach.
const mockRouteParams = reactive<Record<string, string | undefined>>({
  extid: 'on1abc123',
  orgid: 'on1abc123',
});
const mockRoute = {
  name: 'Organization Settings',
  path: '/org/on1abc123',
  params: mockRouteParams,
  query: {},
  hash: '',
};
const tabNavigation = (tab: string) => ({
  params: { extid: 'on1abc123', orgid: 'on1abc123', tab },
  query: mockRoute.query,
  hash: mockRoute.hash,
});
const mockBeforeLeave = vi.hoisted(() => vi.fn<(guard: () => boolean) => void>());
const mockRouter = {
  push: vi.fn(),
  replace: vi.fn(),
  back: vi.fn(),
};
vi.mock('vue-router', () => ({
  useRoute: () => mockRoute,
  useRouter: () => mockRouter,
  onBeforeRouteLeave: mockBeforeLeave,
  onBeforeRouteUpdate: vi.fn(),
  RouterLink: {
    name: 'RouterLink',
    template: '<a :href="to"><slot /></a>',
    props: ['to'],
  },
}));

// Mock child components
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon-name="name" />',
    props: ['collection', 'name', 'class'],
  },
}));
vi.mock('@/shared/components/forms/BasicFormAlerts.vue', () => ({
  default: {
    name: 'BasicFormAlerts',
    template: '<div class="form-alerts" data-testid="form-alerts">{{ error }}{{ success }}</div>',
    props: ['error', 'success'],
  },
}));
vi.mock('@/apps/workspace/components/members/MembersTable.vue', () => ({
  default: {
    name: 'MembersTable',
    template: '<div class="members-table" />',
    props: ['members', 'orgExtid', 'isLoading', 'compact'],
  },
}));
vi.mock('@/apps/workspace/components/domains/DomainsTable.vue', () => ({
  default: {
    name: 'DomainsTable',
    template: '<div class="domains-table" />',
  },
}));
// SecretActivityTable owns its own fetching (mounting IS activation), so it
// must be mocked here — otherwise switching to the Activity tab fires a real
// useApi fetch this suite doesn't stub.
vi.mock('@/apps/workspace/components/organizations/SecretActivityTable.vue', () => ({
  default: {
    name: 'SecretActivityTable',
    template:
      '<div class="secret-activity-table" data-testid="secret-activity-table" :data-org-extid="orgExtid" />',
    props: ['orgExtid'],
  },
}));
vi.mock('@/shared/components/closet/ListSkeleton.vue', () => ({
  default: {
    name: 'ListSkeleton',
    template: '<div class="list-skeleton" data-testid="list-skeleton" />',
    props: ['icon', 'iconSize'],
  },
}));
vi.mock('@/shared/components/ui/EmptyState.vue', () => ({
  default: {
    name: 'EmptyState',
    template: `<div class="empty-state" data-testid="empty-state">
      <slot name="title" />
      <slot name="description" />
      <a v-if="showAction !== false" :href="actionRoute" data-testid="empty-state-action">{{ actionText }}</a>
    </div>`,
    props: ['actionRoute', 'actionText', 'showAction', 'testid'],
  },
}));

// Domains + permissions composables.
// The Domains-tab "Add Domain" CTA is gated on `canCreateDomain && domainCount > 0`.
// We vary `mockDomainCount` to exercise the domainCount portion (the change on
// this branch). `canCreateDomain` is held via its own ref so we test the
// component's gate, not the permission logic itself — that lives in
// useOrgPermissions, which is being reworked in feature/3326-permissions-api.
const mockDomainCount = ref(0);
const mockCanCreateDomain = ref(true);
vi.mock('@/shared/composables/useDomainsManager', () => ({
  useDomainsManager: () => ({
    isLoading: ref(false),
    records: ref([]),
    recordCount: mockDomainCount,
    error: ref(null),
    refreshRecords: vi.fn().mockResolvedValue(undefined),
  }),
}));
vi.mock('@/shared/composables/useOrgPermissions', () => ({
  useOrgPermissions: () => ({
    canCreateDomain: mockCanCreateDomain,
  }),
}));

// Mock services
vi.mock('@/services/billing.service', () => ({
  BillingService: {
    getOverview: vi.fn().mockResolvedValue({
      subscription: null,
      plan: null,
      usage: { members: 0, domains: 0 },
    }),
  },
}));

// Mock error classification
vi.mock('@/schemas/errors', () => ({
  classifyError: (err: unknown) => ({
    message: err instanceof Error ? err.message : 'Unknown error',
    code: (err as { response?: { status?: number } })?.response?.status,
    details: (err as { response?: { data?: Record<string, unknown> } })?.response?.data,
  }),
}));

// Store mocks
const mockOrganization = {
  objid: 'org_123',
  extid: 'on1abc123',
  owner_id: 'cust_456',
  display_name: 'Test Organization',
  description: 'A test organization',
  contact_email: 'billing@example.com',
  is_default: true,
  created: new Date('2024-01-01'),
  updated: new Date('2024-01-01'),
  entitlements: ['manage_members'],
  limits: { teams: 1 },
  planid: 'plan_starter', // Required for billing email field to be visible
  // Audit-trail role gate (#3637): admin/owner required. 'admin' keeps
  // isOwner false so owner-only sections stay unaffected.
  current_user_role: 'admin',
};

const currentWorkspace = ref<typeof mockOrganization | null>(null);
const lastSettingsSave = ref<typeof mockOrganization | null>(null);
const mockFetchOrganization = vi.fn();
const mockUpdateOrganization = vi.fn();
const mockUpdateSharingPolicy = vi.fn();
const mockFetchInvitations = vi.fn();
const mockCreateInvitation = vi.fn();
const pendingInvitationActions = reactive(new Map<string, symbol>());
const invitationFinished = createEventHook();
const mockResendInvitation = vi.fn();
const mockRevokeInvitation = vi.fn();
const mockGetPermissions = vi.fn();
const mockSsoStatus = vi.fn().mockResolvedValue({ record: null });
vi.mock('@/services/sso.service', () => ({
  SsoService: { getConfigForDomain: (id: string) => mockSsoStatus(id) },
}));

function ssoDomain(extid: string, allowed?: boolean) {
  return {
    extid, display_domain: extid + '.example', served: true, verified: true,
    permissions: { can_view: true, can_edit: false, can_delete: false, can_manage_settings: false, can_manage_sso: allowed },
  };
}


function permissionRecord(allowed?: boolean, role = 'admin', extid = mockOrganization.extid) {
  return {
    extid, display_name: 'Test Organization', is_default: true,
    membership: { role, status: 'active', provisioning_source: null, invited_at: null, joined_at: null, entitlements: [] },
    permissions: {
      can_view: true, can_edit: false, can_delete: false, can_manage_settings: false,
      can_manage_invitations: allowed,
    },
    domains: [], assignable_roles: ['member'],
  };
}

const mockDeleteOrganization = vi.fn();

vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => ({
    organizations: [],
    get currentOrganization() { return currentWorkspace.value; },
    get lastSettingsSave() { return lastSettingsSave.value; },
    enterOrganizationSettings: vi.fn(),
    fetchOrganization: mockFetchOrganization,
    updateOrganization: mockUpdateOrganization,
    updateSharingPolicy: mockUpdateSharingPolicy,
    hasQueuedSharingSave: () => false,
    deleteOrganization: mockDeleteOrganization,
    fetchInvitations: mockFetchInvitations,
    pendingInvitationActions,
    invitationFinished,
    createInvitation: mockCreateInvitation,
    resendInvitation: mockResendInvitation,
    revokeInvitation: mockRevokeInvitation,
  }),
}));

const ownerRow = { extid: 'owner-1', role: 'owner', email: 'owner@example.com', is_current_user: false };
const mockMembers = reactive<(typeof ownerRow)[]>([]);
const mockRemoveMember = vi.fn();
const mockRoster = reactive({
  loading: false,
  isInitialized: true,
  loadFailed: false,
  fetchMembers: vi.fn().mockResolvedValue([]),
});
vi.mock('@/shared/stores/membersStore', () => ({
  useMembersStore: () => ({
    members: mockMembers,
    removeMember: mockRemoveMember,
    get memberCount() { return mockMembers.length; },
    get loading() { return mockRoster.loading; },
    get isInitialized() { return mockRoster.isInitialized; },
    get loadFailed() { return mockRoster.loadFailed; },
    currentOrgExtid: mockRouteParams.extid,
    fetchMembers: mockRoster.fetchMembers,
  }),
}));

// Mock entitlements composable
const mockEntitlements = ref<string[]>(['manage_members']);
vi.mock('@/shared/composables/useEntitlements', () => ({
  useEntitlements: () => ({
    entitlements: mockEntitlements,
    can: (entitlement: string) => mockEntitlements.value.includes(entitlement),
    formatEntitlement: (key: string) => `Formatted: ${key}`,
    initDefinitions: vi.fn().mockResolvedValue(undefined),
    ENTITLEMENTS: {
      MANAGE_MEMBERS: 'manage_members',
      MANAGE_SSO: 'manage_sso',
      AUDIT_LOGS: 'audit_logs',
    },
  }),
}));

// Mock features (SSO opt-in flag + default-ON audit logs instance flag)
const mockOrgsSsoEnabled = ref(false);
const mockOrgsAuditLogsEnabled = ref(true);
vi.mock('@/utils/features', () => ({
  isOrgsSsoEnabled: () => mockOrgsSsoEnabled.value,
  isOrgsAuditLogsEnabled: () => mockOrgsAuditLogsEnabled.value,
}));

// i18n setup (pass-through: keys render as-is, see ADR-014)
const i18n = createTestI18n();

// Router stubs
const routerLinkStub = {
  template: '<a class="router-link" :href="to"><slot /></a>',
  props: ['to'],
};

describe('OrganizationSettings', () => {
  let wrapper: VueWrapper;

  beforeEach(() => {
    vi.clearAllMocks();

    pendingInvitationActions.clear();
    currentWorkspace.value = null;
    lastSettingsSave.value = null;
    // Default mock implementations
    mockFetchOrganization.mockResolvedValue(mockOrganization);
    mockUpdateOrganization.mockResolvedValue(mockOrganization);
    mockDeleteOrganization.mockResolvedValue(undefined);
    mockMembers.length = 0;
    mockRoster.fetchMembers.mockReset();
    Object.assign(mockRoster, { loading: false, isInitialized: true, loadFailed: false });
    mockFetchInvitations.mockResolvedValue([]);
    mockGetPermissions.mockResolvedValue({ data: { organizations: [permissionRecord(true)] } });
    mockEntitlements.value = ['manage_members'];
    mockDomainCount.value = 0;
    mockCanCreateDomain.value = true;
    mockOrgsSsoEnabled.value = false;
    mockOrgsAuditLogsEnabled.value = true;
    mockRoute.name = 'Organization Settings';
    mockRoute.query = {};
    mockRoute.hash = '';
    delete mockRouteParams.tab;
    mockRouteParams.extid = 'on1abc123';
  });

  afterEach(() => {
    wrapper?.unmount();
  });

  // Mounts without awaiting. Use when a test needs the pre-fetch render, i.e.
  // the window before onMounted's awaits (initDefinitions / fetchAllPermissions
  // / loadOrganization) resolve.
  interface MountOptions {
    attachTo?: HTMLElement;
    billingEnabled?: boolean;
    /** bootstrap `ui` payload (e.g. footer_links carrying the Contact URL). */
    ui?: Record<string, unknown>;
    /** i18n plugin override; defaults to the pass-through test instance. */
    i18nPlugin?: ReturnType<typeof createTestI18n>;
  }

  const mountComponentUnsettled = (options: MountOptions = {}) => {
    const pinia = createTestingPinia({
      createSpy: vi.fn,
      initialState: {
        bootstrap: {
          billing_enabled: options.billingEnabled ?? true,
          ...(options.ui ? { ui: options.ui } : {}),
        },
      },
    });

    wrapper = mount(OrganizationSettings, {
      attachTo: options.attachTo,
      global: {
        plugins: [options.i18nPlugin ?? i18n, pinia],
        provide: { api: { get: mockGetPermissions } },
        stubs: {
          RouterLink: routerLinkStub,
          ConfirmDialog: true,
        },
      },
    });
    return wrapper;
  };

  const mountComponent = async (options: MountOptions = {}) => {
    mountComponentUnsettled(options);
    await flushPromises();
    await nextTick();
    return wrapper;
  };

  const switchToSettingsTab = async (w: VueWrapper) => {
    // Find the Settings (general) tab button (located in the nav tabs area).
    // Match by stable id, not rendered text: under pass-through i18n the tab
    // label renders the raw key 'web.organizations.tabs.general', not 'Settings'.
    const navTabs = w.find('nav[aria-label="Organization settings tabs"]');
    const tabs = navTabs.findAll('button');
    const settingsTab = tabs.find((tab) => tab.attributes('id') === 'org-tab-general');
    if (!settingsTab) {
      throw new Error('Settings tab not found');
    }
    await settingsTab.trigger('click');
    await flushPromises();
    await nextTick();
  };

  /**
   * Helper to find the billing email section within the Settings tab.
   * The billing email field has data-testid="org-billing-email-field".
   */
  const findBillingEmailSection = (w: VueWrapper) =>
    w.find('[data-testid="org-billing-email-field"]');

  /**
   * Helper to find the Edit link for billing email (navigates to billing overview)
   */
  const findEditLink = (w: VueWrapper) => w.find('[data-testid="org-billing-email-edit-link"]');

  it('keeps the pending member action mounted while the roster is rechecked', async () => {
    mockRouteParams.tab = 'members';
    mockMembers.push(ownerRow);
    await mountComponent({ attachTo: document.body });
    const table = wrapper.getComponent({ name: 'MembersTable' });
    expect(table.isVisible()).toBe(true);

    // A 404 or an uncertain write resets the roster before the verification GET.
    mockMembers.length = 0;
    Object.assign(mockRoster, { loading: true, isInitialized: false });
    await nextTick();
    expect(table.isVisible()).toBe(false);

    mockMembers.push(ownerRow);
    Object.assign(mockRoster, { loading: false, isInitialized: true });
    await nextTick();
    expect(wrapper.getComponent({ name: 'MembersTable' }).vm).toBe(table.vm);
    expect(table.isVisible()).toBe(true);
  });

  it('leaves member action feedback in the table instead of duplicating it in the page banner', async () => {
    mockRouteParams.tab = 'members';
    const member = { extid: 'member-1', role: 'admin', email: 'admin@example.com', is_current_user: false };
    mockMembers.push(ownerRow, member);
    await mountComponent();
    const table = wrapper.getComponent({ name: 'MembersTable' });

    table.vm.$emit('member-updated', { ...member, role: 'member' });
    await nextTick();
    expect(wrapper.text()).not.toContain('web.organizations.members.role_updated');
    table.vm.$emit('member-removed', 'member-1');
    await nextTick();
    expect(wrapper.text()).not.toContain('web.organizations.members.member_removed');
  });

  describe('unsaved organization name', () => {
    const canLeave = () => mockBeforeLeave.mock.calls[0]?.[0]() ?? true;
    const canReload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));

    beforeEach(() => {
      mockRouteParams.tab = 'settings';
    });

    afterEach(() => {
      vi.restoreAllMocks();
    });

    it('keeps the edit across tabs and asks before discarding it, even from another tab', async () => {
      mockRoute.query = { source: 'email' };
      mockRoute.hash = '#display-name';
      await mountComponent();
      const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
      expect(canLeave()).toBe(true);
      expect(confirm).not.toHaveBeenCalled();

      await wrapper.get('#display-name').setValue('Renamed');
      await wrapper.get('#org-tab-domains').trigger('click');
      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('domains'));
      mockRouteParams.tab = 'domains';
      await flushPromises();
      expect(canLeave()).toBe(false);
      expect(confirm).toHaveBeenCalledOnce();

      mockRouteParams.tab = 'settings';
      await flushPromises();
      expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe('Renamed');
      confirm.mockReturnValue(true);
      expect(canLeave()).toBe(true);
      expect(confirm).toHaveBeenCalledTimes(2);
      expect(mockUpdateOrganization).not.toHaveBeenCalled();
    });

    it('guards reload only until the edit is cancelled', async () => {
      await mountComponent();
      expect(canReload()).toBe(true);
      await wrapper.get('#display-name').setValue('Renamed');
      expect(canReload()).toBe(false);
      const cancel = wrapper.findAll('#org-panel-general form button')
        .find(button => button.text() === 'web.COMMON.word_cancel')!;
      await cancel.trigger('click');
      expect(canReload()).toBe(true);
    });

    it.each([true, false])('helps admins find the owner with a current member row present = %s', async hasRow => {
      if (hasRow) {
        mockMembers.push({ extid: 'member-1', role: 'admin', email: 'admin@example.com', is_current_user: true });
      }
      mockMembers.push(ownerRow);
      await mountComponent({ attachTo: document.body });
      await wrapper.get('#display-name').setValue('Renamed');

      expect(wrapper.find('[data-testid="org-leave-button"]').exists()).toBe(false);
      expect(wrapper.text()).toContain('web.organizations.leave_organization_ask_owner');
      const viewMembers = wrapper.get<HTMLButtonElement>('[data-testid="org-view-members"]');
      viewMembers.element.focus();
      await viewMembers.trigger('click');
      await flushPromises();

      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('members'));
      expect(document.activeElement).toBe(wrapper.get('#org-panel-members h3').element);
      expect(wrapper.getComponent({ name: 'MembersTable' }).props('members')).toEqual(mockMembers);
      expect(wrapper.findComponent({ name: 'ConfirmDialog' }).exists()).toBe(false);
      expect(mockRemoveMember).not.toHaveBeenCalled();
      expect(mockRouter.push).not.toHaveBeenCalled();
      expect(canReload()).toBe(false);

      await wrapper.get('#org-tab-general').trigger('click');
      expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe('Renamed');
    });

    it('names the same role as the roster when the instruction falls back to English', async () => {
      const en = JSON.parse(readFileSync(resolve(process.cwd(), 'generated/locales/en.json'), 'utf-8'));
      en.web.organizations.members.roles.owner = 'Inhaber';
      await mountComponent({ i18nPlugin: createRealI18n({ en }) });

      expect(wrapper.text()).toContain('Inhaber');
    });

    it('lets an admin open a pending roster and retry a failed read', async () => {
      mockRoster.fetchMembers.mockImplementationOnce(async () => {
        Object.assign(mockRoster, { loading: true, isInitialized: false });
      });
      await mountComponent({ attachTo: document.body });
      expect(mockRoster.fetchMembers).not.toHaveBeenCalled();
      await wrapper.get('[data-testid="org-view-members"]').trigger('click');
      expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(1);
      expect(wrapper.find('#org-panel-members').exists()).toBe(true);

      Object.assign(mockRoster, { loading: false, loadFailed: true });
      await nextTick();
      const retry = wrapper.get<HTMLButtonElement>('#org-panel-members [role="alert"] + button');
      mockRoster.fetchMembers.mockImplementationOnce(async () => {
        mockMembers.push(ownerRow);
        Object.assign(mockRoster, { loadFailed: false, isInitialized: true });
      });
      retry.element.focus();
      await retry.trigger('click');
      await flushPromises();

      expect(mockRoster.fetchMembers).toHaveBeenNthCalledWith(2, mockOrganization.extid);
      expect(wrapper.getComponent({ name: 'MembersTable' }).props('members')).toEqual([ownerRow]);
      expect(document.activeElement).toBe(wrapper.get('#org-panel-members h3').element);
      expect(mockRemoveMember).not.toHaveBeenCalled();
    });

    it('keeps ordinary members on the Members tab without admin actions', async () => {
      mockGetPermissions.mockResolvedValue({ data: { organizations: [permissionRecord(false, 'member')] } });
      await mountComponent();
      expect(wrapper.find('#org-panel-members').exists()).toBe(true);
      expect(wrapper.find('[data-testid="org-view-members"]').exists()).toBe(false);
      expect(wrapper.find('[data-testid="org-delete-button"]').exists()).toBe(false);
    });

    it('allows the dashboard redirect after a confirmed owner deletion', async () => {
      mockFetchOrganization.mockResolvedValue({
        ...mockOrganization,
        is_default: false,
        current_user_role: 'owner',
      });
      await mountComponent();
      expect(wrapper.find('[data-testid="org-view-members"]').exists()).toBe(false);
      const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
      await wrapper.get('#display-name').setValue('Renamed');
      await wrapper.get('[data-testid="org-delete-button"]').trigger('click');
      expect(canReload()).toBe(false);
      wrapper.getComponent({ name: 'ConfirmDialog' }).vm.$emit('confirm');
      await flushPromises();

      expect(mockDeleteOrganization).toHaveBeenCalledOnce();
      expect(mockRouter.push).toHaveBeenCalledWith('/dashboard');
      expect(canLeave()).toBe(true);
      expect(canReload()).toBe(true);
      expect(confirm).not.toHaveBeenCalled();
    });

    it('submits only the name when the description has changed elsewhere', async () => {
      await mountComponent();
      mockUpdateOrganization.mockResolvedValueOnce({
        ...mockOrganization,
        display_name: 'Renamed',
        description: 'Updated elsewhere',
      });

      await wrapper.get('#display-name').setValue('Renamed');
      await wrapper.get('#org-panel-general form').trigger('submit');
      await flushPromises();

      expect(mockUpdateOrganization).toHaveBeenCalledWith(mockOrganization.extid, {
        display_name: 'Renamed',
      });
      expect(wrapper.get('h1').text()).toBe('Renamed');
      expect(canReload()).toBe(true);
    });

    it.each(['Corrected', mockOrganization.display_name])(
      'keeps a newer draft of "%s" when an earlier rename finishes',
      async draft => {
        await mountComponent();
        const saved = { ...mockOrganization, display_name: 'Submitted', description: 'Latest' };
        let finish!: () => void;
        mockUpdateOrganization.mockReturnValueOnce(
          new Promise(resolve => { finish = () => resolve(saved); })
        );
        await wrapper.get('#display-name').setValue('Submitted');
        await wrapper.get('#org-panel-general form').trigger('submit');
        await wrapper.get('#display-name').setValue(draft);
        expect(canReload()).toBe(false);
        finish();
        await flushPromises();

        expect(wrapper.get('h1').text()).toBe('Submitted');
        expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe(draft);
        expect(wrapper.text()).not.toContain('web.organizations.update_success');
        expect(canReload()).toBe(false);
        expect(mockUpdateOrganization).toHaveBeenCalledOnce();
        expect(mockFetchOrganization).toHaveBeenCalledOnce();

        const cancel = wrapper.findAll('#org-panel-general form button')
          .find(button => button.text() === 'web.COMMON.word_cancel')!;
        await cancel.trigger('click');
        expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe('Submitted');
        expect(canReload()).toBe(true);
      }
    );

    it('ignores older switcher records after a successful rename', async () => {
      await mountComponent();
      mockUpdateOrganization.mockResolvedValueOnce({ ...mockOrganization, display_name: 'Latest' });
      const name = wrapper.get<HTMLInputElement>('#display-name');
      await name.setValue('Latest');
      await wrapper.get('#org-panel-general form').trigger('submit');
      await flushPromises();

      currentWorkspace.value = { ...mockOrganization };
      await nextTick();
      expect(wrapper.get('h1').text()).toBe('Latest');
      expect(name.element.value).toBe('Latest');
      expect(canReload()).toBe(true);
    });

    it('cancels a rejected rename back to the name confirmed during this visit', async () => {
      await mountComponent();
      const errors = captureConsole('error');
      const name = wrapper.get<HTMLInputElement>('#display-name');
      await name.setValue('Second');
      mockUpdateOrganization.mockImplementationOnce(async () => {
        lastSettingsSave.value = { ...mockOrganization, display_name: 'First' };
        throw new Error('Rejected');
      });
      await wrapper.get('#org-panel-general form').trigger('submit');
      await flushPromises();
      expect(errors).toHaveBeenCalledOnce();
      expect(name.element.value).toBe('Second');
      expect(wrapper.get('h1').text()).toBe('First');
      const cancel = wrapper.findAll('#org-panel-general form button')
        .find(button => button.text() === 'web.COMMON.word_cancel')!;
      await cancel.trigger('click');
      expect(name.element.value).toBe('First');
      expect(canReload()).toBe(true);
    });

    it('keeps the draft if a save returns a different workspace', async () => {
      await mountComponent();
      mockUpdateOrganization.mockResolvedValueOnce({
        ...mockOrganization, extid: 'another', display_name: 'Other workspace',
      });
      await wrapper.get('#display-name').setValue('Renamed');
      await wrapper.get('#org-panel-general form').trigger('submit');
      await flushPromises();

      expect(wrapper.get('h1').text()).toBe(mockOrganization.display_name);
      expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe('Renamed');
      expect(wrapper.text()).toContain('web.organizations.update_error');
      expect(canReload()).toBe(false);
    });

    it('keeps the guard after a failed save and clears it after a successful retry', async () => {
      await mountComponent();
      const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
      const errors = captureConsole('error');
      const failure = new Error('Save failed');
      mockUpdateOrganization.mockRejectedValueOnce(failure);
      await wrapper.get('#display-name').setValue('Renamed');
      await wrapper.get('#org-panel-general form').trigger('submit');
      await flushPromises();
      expect(errors).toHaveBeenCalledWith('[OrganizationSettings] Error updating organization:', failure);
      expect(canLeave()).toBe(false);

      mockUpdateOrganization.mockResolvedValueOnce({ ...mockOrganization, display_name: 'Renamed' });
      await wrapper.get('#org-panel-general form').trigger('submit');
      await flushPromises();
      expect(canLeave()).toBe(true);
      expect(canReload()).toBe(true);
      expect(confirm).toHaveBeenCalledOnce();
    });
  });

  const pending = {
    id: 'invitation-1', email: 'pending@example.com', token: 'pending-token',
    status: 'pending', invited_at: 1700000000, expires_at: 2000000000,
  };
  const invite = 'web.organizations.invitations.invite_member';
  const guidance = 'web.organizations.invitations.permission_required';
  const panel = () => wrapper.get('[data-testid="org-section-members"]');

  const singlePermission = (allowed: boolean) => {
    const { membership, permissions, extid, display_name } = permissionRecord(allowed);
    return { data: {
      resource_type: 'organization', resource_id: extid,
      organization: { extid, display_name }, membership, permissions,
    } };
  };

  describe('accepted invitations', () => {
    const joined = { ...ownerRow, extid: 'member-2', email: pending.email, role: 'member' };
    const expectJoined = () => {
      expect(panel().find('[data-testid="org-invitation-row"]').exists()).toBe(false);
      expect(panel().getComponent({ name: 'MembersTable' }).props('members')).toEqual([ownerRow, joined]);
    };

    beforeEach(async () => {
      mockRouteParams.tab = 'members';
      mockMembers.push(ownerRow);
      mockFetchInvitations.mockResolvedValueOnce([pending]);
      await mountComponent();
      expect(panel().get('[data-testid="org-invitation-row"]').text()).toContain(pending.email);
      mockRoster.fetchMembers.mockImplementationOnce(async () => {
        mockMembers.push(joined);
      });
    });

    it('shows the new member when returning from Settings without reloading the workspace', async () => {
      await switchToSettingsTab(wrapper);
      mockGetPermissions.mockResolvedValueOnce(singlePermission(true));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();

      expectJoined();
      expect(mockFetchOrganization).toHaveBeenCalledOnce();
      expect(mockRoster.fetchMembers).toHaveBeenNthCalledWith(2, mockOrganization.extid);
    });

    it('waits for a pending member change before refreshing the roster on return', async () => {
      mockRoster.loading = true;
      await switchToSettingsTab(wrapper);
      mockGetPermissions.mockResolvedValueOnce(singlePermission(true));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      expect(mockRoster.fetchMembers).toHaveBeenCalledOnce();

      mockRoster.loading = false;
      await flushPromises();
      expectJoined();
      expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(2);
    });

    it('refreshes both lists after an existing-member error without resending or clearing the form', async () => {
      mockCreateInvitation.mockRejectedValueOnce(Object.assign(new Error('Already joined'), {
        response: { status: 422, data: { error_key: 'api.organizations.invitations.errors.user_already_member' } },
      }));
      await panel().findAll('button').find(button => button.text() === invite)!.trigger('click');
      const email = panel().get<HTMLInputElement>('#invite-email');
      await email.setValue(pending.email);
      await panel().get('form').trigger('submit');
      await flushPromises();

      expectJoined();
      expect(mockCreateInvitation).toHaveBeenCalledOnce();
      expect(panel().text()).toContain('Already joined');
      expect(email.element.value).toBe(pending.email);
    });
  });

  describe('an invitation accepted between the two Members reads', () => {
    const joined = { ...ownerRow, extid: 'member-2', email: pending.email, role: 'member' };
    const replacement = { ...pending, id: 'invitation-2', email: 'next@example.com' };

    beforeEach(async () => {
      mockRouteParams.tab = 'members';
      mockMembers.push(ownerRow);
      mockFetchInvitations.mockResolvedValueOnce([pending]);
      await mountComponent();
      await switchToSettingsTab(wrapper);
      mockGetPermissions.mockResolvedValueOnce(singlePermission(true));
    });

    it.each(['roster', 'invitations'])('rechecks once when the %s response arrives first', async first => {
      // The roster snapshot predates acceptance, even when it arrives last.
      mockRoster.fetchMembers.mockImplementationOnce(async () => {
        mockRoster.loading = first === 'invitations';
      }).mockImplementationOnce(async () => {
        mockMembers.push(joined);
      });
      // A new invitation can leave the count unchanged.
      mockFetchInvitations.mockResolvedValueOnce([replacement]);
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      if (first === 'invitations') {
        expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(2);
        mockRoster.loading = false;
        await flushPromises();
      }

      expect(panel().getComponent({ name: 'MembersTable' }).props('members')).toEqual([ownerRow, joined]);
      expect(panel().get('h3 + p').text()).toContain('2 web.organizations.members.member_plural');
      expect(panel().get('[data-testid="org-invitation-row"]').text()).toContain(replacement.email);
      expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(3);
      expect(mockFetchInvitations).toHaveBeenCalledTimes(2);
    });

    it('does not recheck when the same invitation is still pending', async () => {
      mockFetchInvitations.mockResolvedValueOnce([pending]);
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(2);
    });

    it('does not add a member if the invitation disappeared for another reason', async () => {
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(3);
      expect(panel().find('[data-testid="org-invitation-row"]').exists()).toBe(false);
      expect(panel().getComponent({ name: 'MembersTable' }).props('members')).toEqual([ownerRow]);
    });

    it('leaves a failed roster read for an explicit retry', async () => {
      mockRoster.fetchMembers.mockImplementationOnce(async () => {
        Object.assign(mockRoster, { isInitialized: false, loadFailed: true });
      });
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      expect(panel().get('[role="alert"] + button').text()).toBe('web.organizations.audit.retry');
      expect(mockRoster.fetchMembers).toHaveBeenCalledTimes(2);
    });
  });

  describe('switching tabs during an invitation', () => {
    const open = () => panel().findAll('button').find(button => button.text() === invite)!.trigger('click');
    const email = () => panel().get<HTMLInputElement>('#invite-email');
    const role = () => panel().get<HTMLSelectElement>('#invite-role');
    let finish: () => void;

    beforeEach(async () => {
      mockRouteParams.tab = 'members';
      const owner = { ...permissionRecord(true, 'owner'), assignable_roles: ['admin', 'member'] };
      mockGetPermissions.mockResolvedValueOnce({ data: { organizations: [owner] } });
      mockCreateInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      mockFetchInvitations.mockResolvedValue([]);
      await mountComponent({ attachTo: document.body });
      await open();
      await email().setValue(pending.email);
      await role().setValue('admin');
      await panel().get('form').trigger('submit');
      await switchToSettingsTab(wrapper);
    });

    const returnToMembers = async (allowed = true) => {
      mockGetPermissions.mockResolvedValueOnce(singlePermission(allowed));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
    };

    it('starts the next invitation as Team Member after success on Settings', async () => {
      const name = wrapper.get<HTMLInputElement>('#display-name').element;
      name.focus();
      finish();
      await flushPromises();
      expect(document.activeElement).toBe(name);
      expect(wrapper.text()).not.toContain('web.organizations.invitations.invite_sent');
      expect(mockFetchInvitations).toHaveBeenCalledOnce();

      await returnToMembers();
      await open();
      expect(email().element.value).toBe('');
      expect(role().element.value).toBe('member');
      expect(panel().get<HTMLButtonElement>('button[type="submit"]').element.disabled).toBe(true);
      await email().setValue('next@example.com');
      await panel().get('form').trigger('submit');
      await flushPromises();
      expect(mockCreateInvitation).toHaveBeenLastCalledWith(mockOrganization.extid, {
        email: 'next@example.com', role: 'member',
      });
    });

    it.each([false, true])('refreshes the list without closing the reopened form (edited=%s)', async (edited) => {
      let finishOldList!: (rows: typeof pending[]) => void;
      mockFetchInvitations.mockReturnValueOnce(new Promise(resolve => { finishOldList = resolve; }));
      await returnToMembers();
      await open();
      if (edited) await email().setValue('next@example.com');
      email().element.focus();
      mockFetchInvitations.mockResolvedValue([pending]);
      finish();
      await flushPromises();
      finishOldList([]);
      await flushPromises();

      expect(document.activeElement).toBe(email().element);
      expect(email().element.value).toBe(edited ? 'next@example.com' : '');
      expect(role().element.value).toBe(edited ? 'admin' : 'member');
      expect(panel().get('[data-testid="org-invitation-row"]').text()).toContain(pending.email);
      expect(mockCreateInvitation).toHaveBeenCalledOnce();
    });

    it('does not fetch or display invitations after access changes', async () => {
      await returnToMembers(false);
      finish();
      await flushPromises();
      expect(mockFetchInvitations).toHaveBeenCalledOnce();
      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(invite);
    });
  });

  describe('pending invitation actions', () => {
    const second = { ...pending, id: 'invitation-2', email: 'second@example.com' };
    const actionButton = (action: 'resend' | 'revoke', index = 0) => {
      const row = panel().findAll('[data-testid="org-invitation-row"]')[index];
      const label = `web.organizations.invitations.${action}`;
      return row.findAll('button').find(button => button.text() === label)!.element;
    };

    beforeEach(async () => {
      mockRouteParams.tab = 'members';
      mockFetchInvitations.mockResolvedValue([pending, second]);
      await mountComponent({ attachTo: document.body });
    });

    const reopen = async (allowed = true) => {
      wrapper.unmount();
      mockGetPermissions.mockResolvedValueOnce({ data: { organizations: [permissionRecord(allowed)] } });
      await mountComponent({ attachTo: document.body });
    };

    it('refreshes a returning Members page after send without changing its new draft', async () => {
      let finish!: () => void;
      mockCreateInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      const open = () => panel().findAll('button').find(button => button.text() === invite)!.trigger('click');
      await open();
      await panel().get('#invite-email').setValue('third@example.com');
      await panel().get('form').trigger('submit');
      await reopen();
      await open();
      const email = panel().get<HTMLInputElement>('#invite-email');
      await email.setValue('next@example.com');
      const send = panel().get<HTMLButtonElement>('button[type="submit"]');
      expect.soft(send.element.disabled).toBe(true);
      mockFetchInvitations.mockResolvedValue([pending, second, { ...pending, id: 'third', email: 'third@example.com' }]);
      finish();
      await flushPromises();

      expect(panel().findAll('[data-testid="org-invitation-row"]')).toHaveLength(3);
      expect(email.element.value).toBe('next@example.com');
      expect(send.element.disabled).toBe(false);
      expect(mockCreateInvitation).toHaveBeenCalledOnce();
    });

    it('removes a revoked invitation from the returning page even with its older read in flight', async () => {
      let finish!: () => void;
      let stale!: (rows: typeof pending[]) => void;
      mockRevokeInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('revoke').click();
      mockFetchInvitations.mockReturnValueOnce(new Promise(resolve => { stale = resolve; }));
      await reopen();
      mockFetchInvitations.mockResolvedValue([second]);
      finish();
      await flushPromises();
      stale([pending, second]);
      await flushPromises();

      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).toContain(second.email);
      expect(mockRevokeInvitation).toHaveBeenCalledOnce();
    });

    it.each(['resend', 'revoke'] as const)('keeps %s busy on return and shows its failure', async action => {
      let fail!: () => void;
      const request = action === 'resend' ? mockResendInvitation : mockRevokeInvitation;
      request.mockReturnValueOnce(new Promise((_, reject) => { fail = () => reject(new Error('Unavailable')); }));
      actionButton(action).click();
      await reopen();
      expect.soft(actionButton('resend').getAttribute('aria-disabled')).toBe('true');
      expect.soft(actionButton('revoke').getAttribute('aria-disabled')).toBe('true');
      actionButton(action).click();
      fail();
      await flushPromises();

      expect.soft(request).toHaveBeenCalledOnce();
      expect(panel().text()).toContain(`web.organizations.invitations.${action}_error`);
      expect(actionButton(action).getAttribute('aria-disabled')).toBe('false');
    });

    it('keeps a revoke locked until the returning page receives the updated list', async () => {
      let finish!: () => void;
      let refresh!: (rows: typeof pending[]) => void;
      mockRevokeInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('revoke').click();
      await reopen();
      mockFetchInvitations.mockReturnValueOnce(new Promise(resolve => { refresh = resolve; }));
      finish();
      await flushPromises();
      expect(actionButton('resend').getAttribute('aria-disabled')).toBe('true');
      actionButton('resend').click();
      expect(mockResendInvitation).not.toHaveBeenCalled();
      refresh([second]);
      await flushPromises();
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).toContain(second.email);
      expect(mockFetchInvitations).toHaveBeenCalledTimes(3);
    });

    it('does not lock or refresh a different workspace with the same row ID', async () => {
      let finish!: () => void;
      mockResendInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('resend').click();
      wrapper.unmount();
      mockRouteParams.extid = 'other-org';
      mockFetchOrganization.mockResolvedValueOnce({ ...mockOrganization, extid: 'other-org' });
      mockGetPermissions.mockResolvedValueOnce({
        data: { organizations: [permissionRecord(true, 'admin', 'other-org')] },
      });
      await mountComponent();
      expect(actionButton('resend').getAttribute('aria-disabled')).toBe('false');
      finish();
      await flushPromises();
      expect(mockFetchInvitations).toHaveBeenCalledTimes(2);
      expect(panel().text()).not.toContain('web.organizations.invitations.resend_success');
    });

    it('leaves the returning page alone if invitation access was lost', async () => {
      let finish!: () => void;
      mockResendInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('resend').click();
      await reopen(false);
      finish();
      await flushPromises();

      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(pending.email);
      expect(mockFetchInvitations).toHaveBeenCalledOnce();
    });

    it.each(['resend', 'revoke'] as const)('blocks both actions on the same row through the %s refresh', async (action) => {
      let finish!: () => void;
      let refresh!: (rows: typeof pending[]) => void;
      const request = action === 'resend' ? mockResendInvitation : mockRevokeInvitation;
      const opposite = action === 'resend' ? 'revoke' : 'resend';
      request.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      mockFetchInvitations.mockReturnValueOnce(new Promise(resolve => { refresh = resolve; }));

      // Repeat the action before Vue renders the disabled buttons.
      actionButton(action).focus();
      actionButton(action).click();
      actionButton(action).click();
      actionButton(opposite).click();
      await flushPromises();
      expect(mockResendInvitation).toHaveBeenCalledTimes(action === 'resend' ? 1 : 0);
      expect(mockRevokeInvitation).toHaveBeenCalledTimes(action === 'revoke' ? 1 : 0);
      expect(request).toHaveBeenCalledWith(mockOrganization.extid, pending.id);
      expect(actionButton(action).getAttribute('aria-disabled')).toBe('true');
      expect(actionButton(opposite).getAttribute('aria-disabled')).toBe('true');

      expect(document.activeElement).toBe(actionButton(action));
      actionButton(opposite).click();
      finish();
      await flushPromises();
      expect(action === 'resend' ? mockRevokeInvitation : mockResendInvitation).not.toHaveBeenCalled();
      expect(actionButton(action).getAttribute('aria-disabled')).toBe('true');
      expect(actionButton(opposite).getAttribute('aria-disabled')).toBe('true');
      refresh(action === 'revoke' ? [second] : [pending, second]);
      await flushPromises();
      if (action === 'resend') expect(document.activeElement).toBe(actionButton(action));
      expect(actionButton(action).getAttribute('aria-disabled')).toBe('false');
      expect(panel().text()).toContain(`web.organizations.invitations.${action}_success`);
      expect(panel().text()).not.toContain(`web.organizations.invitations.${action}_error`);
    });

    it('allows a different row to finish and releases the failed row for retry', async () => {
      let fail!: () => void;
      mockResendInvitation.mockReturnValueOnce(new Promise((_, reject) => {
        fail = () => reject({ response: { status: 503 } });
      }));
      actionButton('resend').click();
      await flushPromises();
      actionButton('resend', 1).click();
      await flushPromises();
      expect(mockResendInvitation).toHaveBeenLastCalledWith(mockOrganization.extid, second.id);
      expect(actionButton('resend', 1).getAttribute('aria-disabled')).toBe('false');
      expect(actionButton('revoke').getAttribute('aria-disabled')).toBe('true');

      fail();
      await flushPromises();
      expect(invitationRow(pending.email).text()).toContain('web.organizations.invitations.resend_error');
      expect(invitationRow(second.email).text()).toContain('web.organizations.invitations.resend_success');
      actionButton('resend').click();
      await flushPromises();
      expect(mockResendInvitation).toHaveBeenCalledTimes(3);
      expect(panel().text()).not.toContain('web.organizations.invitations.resend_error');
    });

    it('removes a revoked row when another revoke supersedes its list refresh', async () => {
      let firstRead!: (rows: typeof pending[]) => void;
      let secondRead!: (rows: typeof pending[]) => void;
      mockFetchInvitations
        .mockReturnValueOnce(new Promise(resolve => { firstRead = resolve; }))
        .mockReturnValueOnce(new Promise(resolve => { secondRead = resolve; }));

      actionButton('revoke').click();
      await flushPromises();
      actionButton('revoke', 1).click();
      await flushPromises();
      expect(mockRevokeInvitation).toHaveBeenCalledTimes(2);

      firstRead([second]);
      await flushPromises();
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).toContain(second.email);
      expect(actionButton('revoke').getAttribute('aria-disabled')).toBe('true');

      secondRead([]);
      await flushPromises();
      expect(panel().find('[data-testid="org-invitation-row"]').exists()).toBe(false);
    });

    const invitationRow = (email: string) =>
      panel().findAll('[data-testid="org-invitation-row"]').find(row => row.text().includes(email))!;

    it('keeps the confirmed resend when a second list read would fail', async () => {
      const resent = { ...pending, invited_at: pending.invited_at + 60 };
      mockFetchInvitations.mockResolvedValueOnce([resent, second])
        .mockRejectedValue({ response: { status: 503 } });
      actionButton('resend').click();
      await flushPromises();

      expect(mockFetchInvitations).toHaveBeenCalledTimes(2); // initial list, then one refresh
      const row = invitationRow(pending.email);
      expect(row.text()).toContain(formatDisplayDateTime(new Date(resent.invited_at * 1000)));
      expect(row.text()).toContain('web.organizations.invitations.resend_success');
    });

    it('retries a temporary list failure once without repeating the resend', async () => {
      mockFetchInvitations.mockRejectedValueOnce({ response: { status: 503 } });
      actionButton('resend').click();
      await flushPromises();
      expect(mockResendInvitation).toHaveBeenCalledOnce();
      expect(mockFetchInvitations).toHaveBeenCalledTimes(3);
      expect(invitationRow(pending.email).text()).toContain('web.organizations.invitations.resend_success');
    });

    it('does not retry a superseded read over a newer Members visit', async () => {
      let fail!: () => void;
      mockFetchInvitations.mockReturnValueOnce(new Promise((_, reject) => {
        fail = () => reject({ response: { status: 503 } });
      }));
      actionButton('resend').click();
      await flushPromises();
      await switchToSettingsTab(wrapper);
      mockFetchInvitations.mockResolvedValue([second]);
      await reopenMembers();
      fail();
      await flushPromises();

      expect(mockFetchInvitations).toHaveBeenCalledTimes(3);
      expect(panel().text()).toContain(second.email);
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).not.toContain('web.organizations.invitations.resend_success');
    });

    it('clears the rows without retrying a refused read after resend', async () => {
      mockFetchInvitations.mockRejectedValueOnce({ response: { status: 403 } });
      actionButton('resend').click();
      await flushPromises();
      expect(mockFetchInvitations).toHaveBeenCalledTimes(2);
      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(pending.email);
    });

    const reopenMembers = async (allowed = true) => {
      mockGetPermissions.mockResolvedValueOnce(singlePermission(allowed));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
    };

    it.each([
      { result: 'success', beforeReturn: false },
      { result: 'error', beforeReturn: false },
      { result: 'success', beforeReturn: true },
      { result: 'error', beforeReturn: true },
    ])('keeps resend $result on the right row across Settings (finished before return: $beforeReturn)', async ({ result, beforeReturn }) => {
      const resent = { ...pending, invited_at: pending.invited_at + 60 };
      let finish!: () => void;
      mockResendInvitation.mockReturnValueOnce(new Promise<void>((resolve, reject) => {
        finish = () => {
          if (result === 'error') return reject({ response: { status: 503 } });
          mockFetchInvitations.mockResolvedValue([second, resent]);
          resolve();
        };
      }));

      actionButton('resend').click();
      await switchToSettingsTab(wrapper);
      mockFetchInvitations.mockResolvedValue([second, pending]);
      if (beforeReturn) {
        finish();
        await flushPromises();
        expect(wrapper.text()).not.toContain('web.organizations.invitations.resend_');
      }
      await reopenMembers();
      if (!beforeReturn) {
        expect(actionButton('resend', 1).getAttribute('aria-disabled')).toBe('true');
        actionButton('revoke', 1).click();
        finish();
        await flushPromises();
      }

      const message = `web.organizations.invitations.resend_${result}`;
      const row = invitationRow(pending.email);
      expect(row.get(result === 'success' ? '[role="status"]' : '[role="alert"]').text()).toContain(message);
      const timestamp = result === 'success' ? resent.invited_at : pending.invited_at;
      expect(row.text()).toContain(formatDisplayDateTime(new Date(timestamp * 1000)));
      expect(invitationRow(second.email).text()).not.toContain(message);
      expect(mockResendInvitation).toHaveBeenCalledOnce();
      expect(mockRevokeInvitation).not.toHaveBeenCalled();

      await switchToSettingsTab(wrapper);
      await reopenMembers();
      expect(invitationRow(pending.email).text()).toContain(message);
      if (result === 'error') {
        actionButton('resend', 1).click();
        await flushPromises();
        expect(invitationRow(pending.email).text()).not.toContain(message);
        expect(invitationRow(pending.email).text()).toContain('web.organizations.invitations.resend_success');
      }
    });

    it('does not show a late resend when the reopened tab no longer allows invitations', async () => {
      let finish!: () => void;
      mockResendInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('resend').click();
      await switchToSettingsTab(wrapper);
      await reopenMembers(false);
      finish();
      await flushPromises();
      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(pending.email);
      expect(mockFetchInvitations).toHaveBeenCalledOnce();
      await switchToSettingsTab(wrapper);
      await reopenMembers();
      expect(panel().text()).not.toContain('web.organizations.invitations.resend_success');
    });

    it('does not attach an earlier workspace’s resend result to a replacement row', async () => {
      let finish!: () => void;
      mockResendInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('resend').click();
      const next = { ...pending, email: 'next@example.com' };
      mockGetPermissions.mockResolvedValue({
        data: { organizations: [permissionRecord(true, 'admin', 'next-org')] },
      });
      mockFetchOrganization.mockResolvedValue({ ...mockOrganization, extid: 'next-org' });
      mockFetchInvitations.mockResolvedValue([next]);
      mockRouteParams.extid = 'next-org';
      await flushPromises();
      finish();
      await flushPromises();

      expect(panel().text()).toContain(next.email);
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).not.toContain('web.organizations.invitations.resend_success');
      expect(actionButton('resend').getAttribute('aria-disabled')).toBe('false');
    });

    it('keeps a revoke pending across tab switches and refreshes the reopened list', async () => {
      let finish!: () => void;
      mockRevokeInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      actionButton('revoke').click();
      await switchToSettingsTab(wrapper);
      mockGetPermissions.mockResolvedValueOnce(singlePermission(true));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      expect(actionButton('revoke').getAttribute('aria-disabled')).toBe('true');

      mockFetchInvitations.mockResolvedValueOnce([second]);
      finish();
      await flushPromises();
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).toContain(second.email);
      expect(panel().text()).not.toContain('web.organizations.invitations.revoke_success');
    });
  });

  describe('invitation permissions', () => {
    const unconfirmed = 'web.organizations.access_unconfirmed_notice';

    beforeEach(() => {
      mockRouteParams.tab = 'members';
      mockFetchInvitations.mockResolvedValue([pending]);
    });

    it.each([
      { email: 'next@example.com', role: 'admin' },
      { email: 'first@example.com', role: 'member' },
      { email: '', role: 'admin' },
    ])('keeps the unsent draft ($email, $role) when an earlier invitation succeeds', async (draft) => {
      const owner = { ...permissionRecord(true, 'owner'), assignable_roles: ['admin', 'member'] };
      mockGetPermissions.mockResolvedValue({ data: { organizations: [owner] } });
      let finish!: () => void;
      mockCreateInvitation.mockReturnValueOnce(new Promise<void>(resolve => { finish = resolve; }));
      await mountComponent({ attachTo: document.body });
      await panel().findAll('button').find(button => button.text() === invite)!.trigger('click');
      const email = panel().get<HTMLInputElement>('#invite-email');
      const role = panel().get<HTMLSelectElement>('#invite-role');
      await email.setValue('first@example.com');
      await role.setValue('admin');
      await panel().get('form').trigger('submit');

      await email.setValue(draft.email);
      await role.setValue(draft.role);
      role.element.focus();
      mockFetchInvitations.mockResolvedValueOnce([{ ...pending, email: 'first@example.com' }]);
      finish();
      await flushPromises();

      expect(panel().find('#invite-email').exists()).toBe(true);
      expect(email.element.value).toBe(draft.email);
      expect(role.element.value).toBe(draft.role);
      expect(document.activeElement).toBe(role.element);
      expect(panel().get('[data-testid="org-invitation-row"]').text()).toContain('first@example.com');
      expect(panel().get('[role="status"]').text()).toContain('web.organizations.invitations.sent_with_draft');
      expect(mockCreateInvitation).toHaveBeenCalledTimes(1);
      expect(mockCreateInvitation).toHaveBeenCalledWith(mockOrganization.extid, {
        email: 'first@example.com', role: 'admin',
      });

      await email.setValue('second@example.com');
      mockCreateInvitation.mockRejectedValueOnce(new Error('Check the address'));
      await panel().get('form').trigger('submit');
      await flushPromises();
      expect(mockCreateInvitation).toHaveBeenLastCalledWith(mockOrganization.extid, {
        email: 'second@example.com', role: draft.role,
      });
      expect(panel().get('#invite-error').text()).toContain('Check the address');
      expect(panel().text()).not.toContain('web.organizations.invitations.sent_with_draft');
    });

    it.each([
      { when: 'before sending', rejected: false },
      { when: 'after a failed send', rejected: true },
    ])('discards the address and role on Cancel $when', async ({ rejected }) => {
      const owner = { ...permissionRecord(true, 'owner'), assignable_roles: ['admin', 'member'] };
      mockGetPermissions.mockResolvedValue({ data: { organizations: [owner] } });
      await mountComponent();
      const open = () => panel().findAll('button').find(button => button.text() === invite)!.trigger('click');
      const email = () => panel().get<HTMLInputElement>('#invite-email');
      const role = () => panel().get<HTMLSelectElement>('#invite-role');

      await open();
      await email().setValue('first@example.com');
      await role().setValue('admin');
      if (rejected) {
        mockCreateInvitation.mockRejectedValueOnce(new Error('Check the address'));
        await panel().get('form').trigger('submit');
        await flushPromises();
        expect(panel().get('#invite-error').text()).toContain('Check the address');
        expect(email().element.value).toBe('first@example.com');
        expect(role().element.value).toBe('admin');
      }

      await panel().get('form button[type="button"]').trigger('click');
      expect(mockCreateInvitation).toHaveBeenCalledTimes(rejected ? 1 : 0);
      await open();
      expect(email().element.value).toBe('');
      expect(role().element.value).toBe('member');
      expect(panel().get<HTMLButtonElement>('button[type="submit"]').element.disabled).toBe(true);
      expect(panel().find('#invite-error').exists()).toBe(false);

      await email().setValue('next@example.com');
      await panel().get('form').trigger('submit');
      await flushPromises();
      expect(mockCreateInvitation).toHaveBeenLastCalledWith(mockOrganization.extid, {
        email: 'next@example.com', role: 'member',
      });
    });

    describe.each([true, false])('with billing_enabled=%s', (billingEnabled) => {
      it('lets a member with an organization-wide grant open the list and invite', async () => {
        mockEntitlements.value = [];
        mockFetchOrganization.mockRejectedValue(new Error('api_access required'));
        mockGetPermissions.mockResolvedValue({
          data: { organizations: [permissionRecord(true, 'member')] },
        });
        wrapper = await mountComponent({ billingEnabled });

        expect(mockFetchOrganization).not.toHaveBeenCalled();
        expect(mockFetchInvitations).toHaveBeenCalledWith(mockOrganization.extid);
        expect(panel().text()).toContain(pending.email);
        expect(panel().text()).toContain('web.organizations.members.pending_suffix');
        expect(wrapper.findAll('[role="tab"]').map(tab => tab.attributes('id'))).toEqual(['org-tab-members']);
        expect(wrapper.find('[data-testid="org-subscription-chip"]').exists()).toBe(false);
        expect(panel().find('.members-table').exists()).toBe(false);
        const button = panel().findAll('button').find(item => item.text() === invite)!;
        await button.trigger('click');
        await panel().get('#invite-email').setValue('new@example.com');
        await panel().get('form').trigger('submit');
        expect(mockCreateInvitation).toHaveBeenCalledWith(mockOrganization.extid, {
          email: 'new@example.com', role: 'member',
        });
      });

      it.each([
        { description: 'revoked organization admin', provisioning: 'invited' },
        { description: 'domain-scoped admin', provisioning: 'sso' },
      ])('shows permission guidance and never requests invitations for a $description',
        async ({ provisioning }) => {
          const denied = permissionRecord(false);
          mockGetPermissions.mockResolvedValue({ data: { organizations: [{
            ...denied, membership: { ...denied.membership, provisioning_source: provisioning },
          }] } });
          wrapper = await mountComponent({ billingEnabled });

          expect(mockFetchInvitations).not.toHaveBeenCalled();
          expect(panel().text()).toContain(guidance);
          expect(panel().text()).not.toContain(invite);
          expect(panel().text()).not.toContain('web.organizations.members.pending_suffix');
          expect(panel().text()).not.toContain(pending.email);
          expect(panel().find('form, a[href*="/billing/"]').exists()).toBe(false);
          expect(panel().text()).not.toContain('upgrade');
        }
      );
    });

    it('requires an explicit answer for the target organization during a mixed-version rollout', async () => {
      mockGetPermissions.mockResolvedValue({
        data: { organizations: [permissionRecord(true, 'owner', 'other-org'), permissionRecord()] },
      });
      wrapper = await mountComponent();
      expect(mockFetchInvitations).not.toHaveBeenCalled();
      expect(panel().text()).toContain(unconfirmed);
      expect(panel().text()).not.toContain(guidance);
    });

    it('reports unconfirmed access on failed initial and subsequent permission lookups', async () => {
      mockGetPermissions.mockRejectedValue({ response: { status: 503 } });
      wrapper = await mountComponent();
      expect(panel().text()).toContain(unconfirmed);
      await wrapper.get('#org-tab-domains').trigger('click');
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      expect(panel().text()).toContain(unconfirmed);
      expect(panel().text()).not.toContain(guidance);
      expect(panel().text()).not.toContain(invite);
      expect(mockFetchInvitations).not.toHaveBeenCalled();
    });

    it('clears pending invitations and controls when the server reports a changed permission', async () => {
      mockRevokeInvitation.mockRejectedValue({ response: { status: 403 } });
      wrapper = await mountComponent();
      expect(panel().text()).toContain(pending.email);
      const revoke = panel().findAll('button').find(button => button.text() === 'web.organizations.invitations.revoke')!;
      await revoke.trigger('click');
      await flushPromises();

      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).not.toContain('web.organizations.members.pending_suffix');
      expect(panel().text()).not.toContain(invite);
    });

    it('rechecks a revoked permission when returning to Members and picks up a new grant', async () => {
      mockRevokeInvitation.mockRejectedValueOnce({ response: { status: 403 } });
      wrapper = await mountComponent();
      await panel().findAll('button').find(button => button.text() === 'web.organizations.invitations.revoke')!.trigger('click');
      await flushPromises();
      expect(panel().text()).toContain(guidance);
      await wrapper.get('#org-tab-domains').trigger('click');

      mockGetPermissions.mockResolvedValueOnce(singlePermission(true));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();

      expect(mockGetPermissions).toHaveBeenLastCalledWith('/api/account/permissions', {
        params: { resource_type: 'organization', resource_id: mockOrganization.extid },
      });
      expect(panel().text()).toContain(invite);
      expect(panel().text()).toContain(pending.email);
    });

    it('withholds invitations and counts while rechecking a previously allowed org', async () => {
      wrapper = await mountComponent();
      expect(panel().text()).toContain(pending.email);
      await wrapper.get('#org-tab-domains').trigger('click');
      let resolvePermission!: (value: ReturnType<typeof singlePermission>) => void;
      mockGetPermissions.mockReturnValueOnce(new Promise(resolve => { resolvePermission = resolve; }));

      await wrapper.get('#org-tab-members').trigger('click');
      expect(panel().text()).not.toContain(pending.email);
      expect(panel().text()).not.toContain('web.organizations.members.pending_suffix');
      expect(panel().text()).not.toContain(invite);
      expect(mockFetchInvitations).toHaveBeenCalledTimes(1);
      resolvePermission(singlePermission(false));
      await flushPromises();
      expect(panel().text()).toContain(guidance);
      expect(mockFetchInvitations).toHaveBeenCalledTimes(1);
    });

    it('keeps an invitation action failure and retry on the delegated member’s panel', async () => {
      mockGetPermissions.mockResolvedValue({ data: { organizations: [permissionRecord(true, 'member')] } });
      mockRevokeInvitation.mockRejectedValueOnce({ response: { status: 503 } }).mockResolvedValueOnce(undefined);
      wrapper = await mountComponent();
      const revoke = () => panel().findAll('button').find(button => button.text() === 'web.organizations.invitations.revoke')!;
      await revoke().trigger('click');
      await flushPromises();

      expect(panel().text()).toContain('web.organizations.invitations.revoke_error');
      expect(panel().text()).toContain(pending.email);
      expect(wrapper.text()).not.toContain('web.organizations.load_error');
      await revoke().trigger('click');
      await flushPromises();
      expect(panel().text()).toContain('web.organizations.invitations.revoke_success');
      expect(panel().text()).not.toContain('web.organizations.invitations.revoke_error');
    });

    it.each(['invited', 'sso'])('shows invitation guidance for a denied %s admin without access to the roster', async (source) => {
      const denied = permissionRecord(false);
      mockGetPermissions.mockResolvedValue({ data: { organizations: [{
        ...denied, membership: { ...denied.membership, provisioning_source: source },
      }] } });
      mockFetchOrganization.mockRejectedValue({ response: { status: 403 } });
      wrapper = await mountComponent();

      expect(panel().text()).toContain(guidance);
      expect(panel().find('.members-table').exists()).toBe(false);
      expect(panel().text()).not.toContain(invite);
      expect(panel().text()).not.toContain('web.organizations.members.pending_suffix');
      expect(mockFetchInvitations).not.toHaveBeenCalled();
    });

    it('ignores permission results from a previous visit to Members', async () => {
      wrapper = await mountComponent();
      await wrapper.get('#org-tab-domains').trigger('click');
      let resolveFirst!: (value: ReturnType<typeof singlePermission>) => void;
      mockGetPermissions.mockReturnValueOnce(new Promise(resolve => { resolveFirst = resolve; }));
      await wrapper.get('#org-tab-members').trigger('click');
      await wrapper.get('#org-tab-domains').trigger('click');

      mockGetPermissions.mockResolvedValueOnce(singlePermission(false));
      await wrapper.get('#org-tab-members').trigger('click');
      await flushPromises();
      resolveFirst(singlePermission(true));
      await flushPromises();

      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(pending.email);
      expect(mockFetchInvitations).toHaveBeenCalledTimes(1);
    });

    it('does not display a late invitation response after switching organizations', async () => {
      let resolveInvitations!: (rows: typeof pending[]) => void;
      mockFetchInvitations.mockReturnValue(new Promise(resolve => { resolveInvitations = resolve; }));
      mockGetPermissions.mockResolvedValue({
        data: { organizations: [permissionRecord(true), permissionRecord(false, 'admin', 'next-org')] },
      });
      mountComponentUnsettled();
      await flushPromises();
      expect(mockFetchInvitations).toHaveBeenCalledWith(mockOrganization.extid);
      mockFetchOrganization.mockResolvedValue({ ...mockOrganization, extid: 'next-org' });
      mockRouteParams.extid = 'next-org';
      await flushPromises();
      resolveInvitations([pending]);
      await flushPromises();
      expect(mockFetchInvitations).not.toHaveBeenCalledWith('next-org');
      expect(panel().text()).toContain(guidance);
      expect(panel().text()).not.toContain(pending.email);
    });
  });

  /**
   * Billing Email Display Tests
   *
   * The billing email field is now read-only on the Settings tab.
   * Editing is done via the Billing Overview page (linked via Edit link).
   * The field is only visible for organizations with a paid plan (planid set).
   */
  describe('Billing Email Display', () => {
    describe('Visibility', () => {
      it('shows billing email field for organizations with a paid plan', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.exists()).toBe(true);
        expect(section.text()).toContain('web.organizations.contact_email');
      });

      it('hides billing email field for organizations without a paid plan', async () => {
        const orgWithoutPlan = { ...mockOrganization, planid: undefined };
        mockFetchOrganization.mockResolvedValue(orgWithoutPlan);

        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.exists()).toBe(false);
      });

      it('shows current billing email as text', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.exists()).toBe(true);
        expect(section.text()).toContain('billing@example.com');
      });

      it('shows Edit link next to email', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const editLink = findEditLink(wrapper);
        expect(editLink.exists()).toBe(true);
        expect(editLink.text()).toBe('web.COMMON.word_edit');
      });

      it('Edit link points to billing overview page', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const editLink = findEditLink(wrapper);
        expect(editLink.attributes('href')).toBe('/billing/on1abc123/overview');
      });

      it('shows "Not set" when contact_email is empty', async () => {
        const orgWithoutEmail = { ...mockOrganization, contact_email: '' };
        mockFetchOrganization.mockResolvedValue(orgWithoutEmail);

        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.text()).toContain('web.COMMON.not_set');
      });

      it('shows "Not set" when contact_email is null', async () => {
        const orgWithNullEmail = { ...mockOrganization, contact_email: null };
        mockFetchOrganization.mockResolvedValue(orgWithNullEmail);

        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.text()).toContain('web.COMMON.not_set');
      });
    });

    describe('Read-only behavior', () => {
      it('does not have an input field for billing email', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        // Billing email is read-only - no input field should exist
        expect(wrapper.find('#billing-email').exists()).toBe(false);
      });

      it('shows helper text explaining where to edit billing email', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        // The helper text explains billing email is managed on the billing page
        expect(section.text()).toContain('web.organizations.billing_email_managed_on_billing');
      });
    });

    describe('Organization type visibility', () => {
      it('shows billing email field for default organization with paid plan', async () => {
        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.exists()).toBe(true);
        expect(section.text()).toContain('web.organizations.contact_email');
      });

      it('shows billing email field for non-default organization with paid plan', async () => {
        const nonDefaultOrg = { ...mockOrganization, is_default: false };
        mockFetchOrganization.mockResolvedValue(nonDefaultOrg);

        wrapper = await mountComponent();
        await switchToSettingsTab(wrapper);

        const section = findBillingEmailSection(wrapper);
        expect(section.exists()).toBe(true);
        expect(section.text()).toContain('web.organizations.contact_email');
        expect(section.text()).toContain(nonDefaultOrg.contact_email);
      });
    });
  });

  /**
   * Organization ID Display
   *
   * The Settings tab shows the organization extid (on… prefix) as a copyable
   * read-only identifier for support/API-scoping reference. It is explicitly
   * NOT the HTTP Basic auth username — that is the customer extid (ur…) or
   * account email, surfaced on the account API settings page.
   */
  describe('Organization ID Display', () => {
    const findExtidField = (w: VueWrapper) => w.find('[data-testid="org-extid-field"]');

    it('shows the organization extid on the Settings tab', async () => {
      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      const field = findExtidField(wrapper);
      expect(field.exists()).toBe(true);
      expect(field.text()).toContain('web.organizations.organization_id');
      expect(field.find('[data-testid="org-extid-value"]').text()).toBe('on1abc123');
    });

    it('renders it read-only with a copy button carrying the extid', async () => {
      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      const field = findExtidField(wrapper);
      // No input — this is a reference identifier, not editable form data
      expect(field.find('input').exists()).toBe(false);

      const copyButton = field.find('button[data-testid="org-extid-copy"]');
      expect(copyButton.exists()).toBe(true);

      const copyComponent = wrapper.findComponent({ name: 'CopyButton' });
      expect(copyComponent.exists()).toBe(true);
      expect(copyComponent.props('text')).toBe('on1abc123');
    });

    it('shows the support/API-scoping hint', async () => {
      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      const field = findExtidField(wrapper);
      expect(field.text()).toContain('web.organizations.organization_id_hint');
    });

    it('omits the field when the organization has no extid', async () => {
      const orgWithoutExtid = { ...mockOrganization, extid: undefined };
      mockFetchOrganization.mockResolvedValue(orgWithoutExtid);

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      expect(findExtidField(wrapper).exists()).toBe(false);
    });
  });

  /**
   * Domains tab — "Add Domain" CTA visibility (fix/sso-ui).
   *
   * The header CTA is gated on `canCreateDomain && domainCount > 0` so it does
   * not duplicate the add button in the empty state. Domains is the default
   * tab, so no tab switch is needed.
   */
  describe('Domains Tab — Add Domain CTA', () => {
    // Header CTA only; the empty-state has its own add link, which is the
    // duplication this gate (domainCount > 0) exists to avoid.
    const addLink = '[data-testid="org-domains-add-cta"]';

    it('hides the Add Domain CTA when there are no domains', async () => {
      mockCanCreateDomain.value = true;
      mockDomainCount.value = 0;
      wrapper = await mountComponent();

      expect(wrapper.find(addLink).exists()).toBe(false);
    });

    it('shows the Add Domain CTA when domains exist', async () => {
      mockCanCreateDomain.value = true;
      mockDomainCount.value = 2;
      wrapper = await mountComponent();

      expect(wrapper.find(addLink).exists()).toBe(true);
    });

    it('hides the Add Domain CTA when the user cannot create domains', async () => {
      mockCanCreateDomain.value = false;
      mockDomainCount.value = 2;
      wrapper = await mountComponent();

      expect(wrapper.find(addLink).exists()).toBe(false);
    });
  });

  /**
   * SSO tab — EmptyState CTA visibility (fix/sso-ui).
   *
   * The SSO tab EmptyState shows an "Add Domain" action only when
   * `canCreateDomain === true`. This prevents non-admins from seeing a CTA
   * they cannot act on.
   */
  describe('SSO Tab — EmptyState CTA', () => {
    // Helper to switch to SSO tab
    const switchToSsoTab = async (w: VueWrapper) => {
      const navTabs = w.find('nav[aria-label="Organization settings tabs"]');
      const tabs = navTabs.findAll('button');
      const ssoTab = tabs.find((tab) => tab.attributes('id') === 'org-tab-sso');
      if (!ssoTab) {
        throw new Error('SSO tab not found');
      }
      await ssoTab.trigger('click');
      await flushPromises();
      await nextTick();
    };

    // Enable tenant SSO at the instance level.
    const enableSso = () => {
      mockOrgsSsoEnabled.value = true;

    };

    it('shows EmptyState CTA when user can create domains', async () => {
      enableSso();
      mockCanCreateDomain.value = true;
      mockDomainCount.value = 0;
      wrapper = await mountComponent();
      await switchToSsoTab(wrapper);

      const emptyState = wrapper.find('[data-testid="empty-state"]');
      expect(emptyState.exists()).toBe(true);
      expect(emptyState.find('[data-testid="empty-state-action"]').exists()).toBe(true);
    });

    it('hides EmptyState CTA when user cannot create domains', async () => {
      enableSso();
      mockCanCreateDomain.value = false;
      mockDomainCount.value = 0;
      wrapper = await mountComponent();
      await switchToSsoTab(wrapper);

      const emptyState = wrapper.find('[data-testid="empty-state"]');
      expect(emptyState.exists()).toBe(true);
      expect(emptyState.find('[data-testid="empty-state-action"]').exists()).toBe(false);
    });

    it('does not show EmptyState when domains exist', async () => {
      enableSso();
      mockCanCreateDomain.value = true;
      mockGetPermissions.mockResolvedValue({ data: { organizations: [{
        ...permissionRecord(true), domains: [ssoDomain('allowed', true)],
      }] } });
      wrapper = await mountComponent();
      await switchToSsoTab(wrapper);

      // When domains exist, the domain list is shown instead of EmptyState
      const emptyState = wrapper.find(
        '[data-testid="org-section-sso"] [data-testid="empty-state"]'
      );
      expect(emptyState.exists()).toBe(false);
    });
  });

  describe('organization sharing controls', () => {
    const initial = {
      recipient_email_mode: 'unrestricted', recipient_email_domains: [],
      passphrase_required: false, max_ttl: null,
    };

    const tabIds = (w: VueWrapper) => w.findAll('[role="tab"]').map((tab) => tab.attributes('id'));

    function signInAs(role: 'owner' | 'admin') {
      const org = { ...mockOrganization, current_user_role: role, sharing_policy: initial };
      mockFetchOrganization.mockResolvedValue(org);
      const permissions = permissionRecord(true, role);
      permissions.permissions.can_manage_settings = true;
      mockGetPermissions.mockResolvedValue({ data: { organizations: [permissions] } });
      return org;
    }

    it('gives the owner a Sharing tab before Settings, with the card as its panel', async () => {
      signInAs('owner');
      wrapper = await mountComponent();
      expect(tabIds(wrapper).slice(-2)).toEqual(['org-tab-sharing', 'org-tab-general']);

      await switchToSettingsTab(wrapper);
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(false);

      await wrapper.get('#org-tab-sharing').trigger('click');
      await flushPromises();
      expect(wrapper.get('#org-tab-sharing').attributes('aria-selected')).toBe('true');
      expect(mockRouter.replace).toHaveBeenLastCalledWith(tabNavigation('sharing'));
      const panel = wrapper.get('[data-testid="org-section-sharing"]');
      expect(panel.attributes()).toMatchObject({
        id: 'org-panel-sharing', role: 'tabpanel', 'aria-labelledby': 'org-tab-sharing', tabindex: '0',
      });
      expect(wrapper.find('[data-testid="org-section-settings"]').exists()).toBe(false);
    });

    it('opens the Sharing tab for the owner from its URL', async () => {
      signInAs('owner');
      mockRouteParams.tab = 'sharing';
      wrapper = await mountComponent();
      expect(wrapper.get('#org-tab-sharing').attributes('aria-selected')).toBe('true');
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(true);
      expect(mockRouter.replace).not.toHaveBeenCalled();
    });

    it.each([false, true])('refreshes the name after saving Sharing unless edited (edited=%s)', async edited => {
      const org = signInAs('owner');
      mockRouteParams.tab = 'settings';
      await mountComponent();
      if (edited) await wrapper.get('#display-name').setValue('My edit');

      await wrapper.get('#org-tab-sharing').trigger('click');
      wrapper.getComponent({ name: 'SharingPolicyForm' }).vm.$emit('saved', {
        ...org,
        display_name: 'Renamed elsewhere',
        description: 'Updated elsewhere',
      });
      await switchToSettingsTab(wrapper);
      const field = wrapper.get<HTMLInputElement>('#display-name');
      expect(field.element.value).toBe(edited ? 'My edit' : 'Renamed elsewhere');
      expect(window.dispatchEvent(new Event('beforeunload', { cancelable: true }))).toBe(!edited);

      // Reverting a local edit to the latest name leaves no stale hidden fields.
      await field.setValue('Renamed elsewhere');
      expect(wrapper.get('#org-panel-general button[type="submit"]').attributes('disabled')).toBeDefined();
    });

    it.each([false, true])('keeps both edits when a rename finishes on Sharing (saved=%s)', async saved => {
      const org = signInAs('owner');
      mockRouteParams.tab = 'settings';
      await mountComponent();
      const renamed = { ...org, display_name: 'Submitted', sharing_policy: { ...initial } };
      let finish!: () => void;
      mockUpdateOrganization.mockReturnValueOnce(
        new Promise(resolve => { finish = () => resolve(renamed); })
      );
      await wrapper.get('#display-name').setValue('Submitted');
      await wrapper.get('#org-panel-general form').trigger('submit');
      await wrapper.get('#display-name').setValue(org.display_name);
      await wrapper.get('#org-tab-sharing').trigger('click');
      const form = wrapper.getComponent({ name: 'SharingPolicyForm' });
      const ttl = form.get<HTMLInputElement>('input[type="number"]');
      await ttl.setValue('86400');
      const latest = saved ? { ...renamed, sharing_policy: { ...initial, max_ttl: 86400 } } : renamed;
      if (saved) {
        mockUpdateSharingPolicy.mockResolvedValueOnce(latest);
        await form.get('form').trigger('submit');
        await flushPromises();
      }

      finish();
      await flushPromises();
      expect(mockFetchOrganization).toHaveBeenCalledOnce();
      expect(ttl.element.value).toBe('86400');
      expect(form.get('button').attributes('disabled') !== undefined).toBe(saved);
      await switchToSettingsTab(wrapper);
      expect(wrapper.get('h1').text()).toBe('Submitted');
      expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe(org.display_name);
    });

    it('shows the confirmed policy after returning to Settings during a Sharing save', async () => {
      const org = signInAs('owner');
      mockRouteParams.tab = 'sharing';
      await mountComponent();
      const policy = { ...initial, max_ttl: 86400 };
      let finish!: () => void;
      mockUpdateSharingPolicy.mockReturnValueOnce(
        new Promise(resolve => { finish = () => resolve({ ...org, sharing_policy: policy }); })
      );
      const form = wrapper.getComponent({ name: 'SharingPolicyForm' });
      await form.get('input[type="number"]').setValue('86400');
      await form.get('form').trigger('submit');
      await switchToSettingsTab(wrapper);
      expect(wrapper.get('#org-panel-sharing').isVisible()).toBe(false);
      await wrapper.get('#display-name').setValue('New draft');
      finish();
      await flushPromises();

      expect(wrapper.find('#org-panel-sharing').exists()).toBe(false);
      expect(wrapper.get<HTMLInputElement>('#display-name').element.value).toBe('New draft');
      await wrapper.get('#org-tab-sharing').trigger('click');
      const panel = wrapper.get('#org-panel-sharing');
      expect(panel.get<HTMLInputElement>('input[type="number"]').element.value).toBe('86400');
      expect(panel.get('button').attributes('disabled')).toBeDefined();
    });

    it('keeps a rejected lifetime draft relative to the most recent confirmed save', async () => {
      const org = signInAs('owner');
      mockRouteParams.tab = 'sharing';
      await mountComponent();
      const form = wrapper.getComponent({ name: 'SharingPolicyForm' });
      const ttl = form.get<HTMLInputElement>('input[type="number"]');
      await ttl.setValue('7200');
      mockUpdateSharingPolicy.mockImplementationOnce(async () => {
        const saved = { ...org, sharing_policy: { ...initial, max_ttl: 3600 } };
        lastSettingsSave.value = saved;
        throw new Error('Rejected');
      });
      await form.get('form').trigger('submit');
      await flushPromises();
      expect(ttl.element.value).toBe('7200');
      await ttl.setValue('');
      expect(form.get('button[type="submit"]').attributes('disabled')).toBeUndefined();
      await ttl.setValue('3600');
      expect(form.get('button[type="submit"]').attributes('disabled')).toBeDefined();
    });

    it('lets the owner save all controls for the displayed organization', async () => {
      const org = signInAs('owner');
      mockUpdateSharingPolicy.mockImplementation(async (_extid, value) => ({ ...org, sharing_policy: value }));
      wrapper = await mountComponent();
      await wrapper.get('#org-tab-sharing').trigger('click');
      await flushPromises();
      const form = wrapper.getComponent({ name: 'SharingPolicyForm' });
      await form.get('select').setValue('restricted');
      await form.get('textarea').setValue('example.com\nmail.example.com');
      await form.get('input[type="checkbox"]').setValue(true);
      await form.get('input[type="number"]').setValue(604800);
      await form.get('form').trigger('submit');
      await flushPromises();
      expect(mockUpdateSharingPolicy).toHaveBeenCalledWith(org.extid, {
        recipient_email_mode: 'restricted', recipient_email_domains: ['example.com', 'mail.example.com'],
        passphrase_required: true, max_ttl: 604800,
      }, initial);
      expect(form.get('button').attributes('disabled')).toBeDefined();
      await form.get('input[type="number"]').setValue('');
      await form.get('form').trigger('submit');
      expect(mockUpdateSharingPolicy.mock.lastCall?.[1].max_ttl).toBeNull();
    });

    // The tab and its panel share one condition, so a tab never opens onto
    // nothing. The API always sends a policy; null stands in for none here.
    it('offers the owner no Sharing tab when the organization carries no policy', async () => {
      const org = signInAs('owner');
      mockFetchOrganization.mockResolvedValue({ ...org, sharing_policy: null });
      mockRouteParams.tab = 'sharing';
      wrapper = await mountComponent();
      expect(tabIds(wrapper)).not.toContain('org-tab-sharing');
      expect(wrapper.get('#org-tab-domains').attributes('aria-selected')).toBe('true');
    });

    it('offers an admin neither the tab nor the editor', async () => {
      signInAs('admin');
      wrapper = await mountComponent();
      expect(tabIds(wrapper)).not.toContain('org-tab-sharing');
      await switchToSettingsTab(wrapper);
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(false);
    });

    it('sends an admin who follows a link to the Sharing tab to Domains', async () => {
      signInAs('admin');
      mockRouteParams.tab = 'sharing';
      wrapper = await mountComponent();
      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('domains'));
      expect(wrapper.get('#org-tab-domains').attributes('aria-selected')).toBe('true');
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(false);
    });

    // Back/Forward can change :tab while the organization is still loading,
    // before the page knows whether the viewer is the owner.
    async function followSharingLinkWhileLoading(role: 'owner' | 'admin') {
      const org = signInAs(role);
      let finishLoading!: () => void;
      mockFetchOrganization.mockReturnValue(
        new Promise((resolve) => { finishLoading = () => resolve(org); })
      );
      mockRouteParams.tab = 'activity';
      mountComponentUnsettled();
      await flushPromises();
      mockRouteParams.tab = 'sharing';
      await nextTick();
      finishLoading();
      await flushPromises();
    }

    it('opens the Sharing tab for the owner when the route names it before the page has loaded', async () => {
      await followSharingLinkWhileLoading('owner');
      expect(wrapper.get('#org-tab-sharing').attributes('aria-selected')).toBe('true');
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(true);
      expect(mockRouter.replace).not.toHaveBeenCalled();
    });

    it('sends an admin to Domains when the route names the Sharing tab before the page has loaded', async () => {
      await followSharingLinkWhileLoading('admin');
      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('domains'));
      expect(wrapper.get('#org-tab-domains').attributes('aria-selected')).toBe('true');
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(false);
    });

    it('follows a later route change to the Sharing tab for the owner only', async () => {
      signInAs('owner');
      mockRouteParams.tab = 'activity';
      wrapper = await mountComponent();
      mockRouteParams.tab = 'sharing';
      await flushPromises();
      expect(wrapper.get('#org-tab-sharing').attributes('aria-selected')).toBe('true');
      expect(mockRouter.replace).not.toHaveBeenCalled();
      wrapper.unmount();

      signInAs('admin');
      mockRouteParams.tab = 'activity';
      wrapper = await mountComponent();
      mockRouteParams.tab = 'sharing';
      await flushPromises();
      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('domains'));
      expect(wrapper.get('#org-tab-domains').attributes('aria-selected')).toBe('true');
    });

    it('sends an admin to Domains when the route names the Sharing tab during a save', async () => {
      const org = signInAs('admin');
      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);
      mockRouter.replace.mockClear();
      let finishSave!: () => void;
      mockUpdateOrganization.mockReturnValueOnce(
        new Promise((resolve) => { finishSave = () => resolve({ ...org, display_name: 'Renamed' }); })
      );
      await wrapper.get('#display-name').setValue('Renamed');
      const form = wrapper.findAll('form').find((candidate) => candidate.find('#display-name').exists());
      await form!.trigger('submit');
      await flushPromises();
      expect(mockUpdateOrganization).toHaveBeenCalled();

      mockRouteParams.tab = 'sharing';
      await nextTick();
      finishSave();
      await flushPromises();
      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('domains'));
      expect(wrapper.get('#org-tab-domains').attributes('aria-selected')).toBe('true');
      expect(wrapper.findComponent({ name: 'SharingPolicyForm' }).exists()).toBe(false);
    });

    it('moves through the tabs with ArrowRight in the order they are drawn', async () => {
      signInAs('owner');
      wrapper = await mountComponent({ attachTo: document.body });
      const drawn = tabIds(wrapper);
      const selected = () => wrapper.get('[role="tab"][aria-selected="true"]');
      const visited = [selected().attributes('id')];
      for (let step = 1; step < drawn.length; step++) {
        await selected().trigger('keydown', { key: 'ArrowRight' });
        await flushPromises();
        visited.push(selected().attributes('id'));
      }
      expect(drawn).toContain('org-tab-sharing');
      expect(visited).toEqual(drawn);
    });
  });

  describe.each([true, false])('tenant SSO permissions with billing enabled=%s', billingEnabled => {
    beforeEach(() => { mockOrgsSsoEnabled.value = true; mockRouteParams.tab = 'sso'; });
    const panel = () => wrapper.get('#org-panel-sso');

    function permissions(role: string, ...domains: ReturnType<typeof ssoDomain>[]) {
      mockGetPermissions.mockResolvedValue({ data: { organizations: [{
        ...permissionRecord(false, role), domains,
      }] } });
    }

    it('shows an owner only domains authorized by the API, even without the old plan token', async () => {
      mockFetchOrganization.mockResolvedValue({ ...mockOrganization, current_user_role: 'owner' });
      const domain = ssoDomain('allowed', true);
      domain.permissions.can_view = false;
      domain.verified = false;
      permissions('owner', domain, ssoDomain('denied', false));
      wrapper = await mountComponent({ billingEnabled });
      expect(panel().text()).toContain('allowed.example');
      expect(panel().text()).not.toContain('denied.example');
      expect(panel().find('a[href$="/verify"]').exists()).toBe(false);
      expect(mockSsoStatus.mock.calls).toEqual([['allowed']]);
    });

    it('honors an owner revoke even when the plan lists SSO', async () => {
      mockEntitlements.value = ['manage_sso'];
      mockFetchOrganization.mockResolvedValue({ ...mockOrganization, current_user_role: 'owner' });
      permissions('owner', ssoDomain('revoked', false));
      wrapper = await mountComponent({ billingEnabled });
      expect(panel().text()).toContain('web.domains.sso.permission_required');
      expect(panel().find('a').exists()).toBe(false);
      expect(mockSsoStatus).not.toHaveBeenCalled();
    });

    it('allows a scoped delegate to reach only the permitted domain', async () => {
      permissions('member', ssoDomain('delegated', true));
      wrapper = await mountComponent({ billingEnabled });
      expect(mockFetchOrganization).not.toHaveBeenCalled();
      expect(mockFetchInvitations).not.toHaveBeenCalled();
      expect(wrapper.findAll('[role="tab"]').map(tab => tab.attributes('id'))).toEqual(['org-tab-sso']);
      expect(panel().get('a').attributes('href')).toBe('/org/on1abc123/domains/delegated/signin/sso');
      expect(mockSsoStatus.mock.calls).toEqual([['delegated']]);
    });

    it('rechecks the action on tab re-entry and clears stale configure links', async () => {
      permissions('owner', ssoDomain('allowed', true));
      wrapper = await mountComponent({ billingEnabled });
      await wrapper.get('#org-tab-domains').trigger('click');
      permissions('owner', ssoDomain('allowed', false));
      await wrapper.get('#org-tab-sso').trigger('click');
      await flushPromises();
      expect(panel().text()).toContain('web.domains.sso.permission_required');
      expect(panel().text()).not.toContain('allowed.example');
      expect(mockSsoStatus.mock.calls).toEqual([['allowed']]);
    });

    it('gives a neutral message when an older server omits the action', async () => {
      permissions('owner', ssoDomain('legacy'));
      wrapper = await mountComponent({ billingEnabled });
      expect(panel().text()).toContain('web.organizations.access_unconfirmed_notice');
      expect(mockSsoStatus).not.toHaveBeenCalled();
    });
  });

  /**
   * Activity tab — Secret Activity audit trail (#3637).
   *
   * The audit_logs entitlement gates the panel CONTENT only, never the tab:
   * the tab is always rendered (and keyboard-reachable), and an unentitled
   * user who opens it lands on an inline upgrade notice — no redirect, no
   * hidden tab. SecretActivityTable owns its fetching, so when unentitled the
   * content div (and therefore the fetch) never mounts.
   */
  describe('Activity Tab — Secret Activity', () => {
    const switchToActivityTab = async (w: VueWrapper) => {
      const navTabs = w.find('nav[aria-label="Organization settings tabs"]');
      const tabs = navTabs.findAll('button');
      const activityTab = tabs.find((tab) => tab.attributes('id') === 'org-tab-activity');
      if (!activityTab) {
        throw new Error('Activity tab not found');
      }
      await activityTab.trigger('click');
      await flushPromises();
      await nextTick();
      return activityTab;
    };

    const findPanel = (w: VueWrapper) => w.find('[data-testid="org-section-activity"]');
    const findActivityTable = (w: VueWrapper) => w.find('[data-testid="secret-activity-table"]');

    describe('entitled organization', () => {
      beforeEach(() => {
        mockEntitlements.value = ['manage_members', 'audit_logs'];
      });

      it('shows the activity panel with the SecretActivityTable', async () => {
        wrapper = await mountComponent();
        await switchToActivityTab(wrapper);

        const panel = findPanel(wrapper);
        expect(panel.exists()).toBe(true);
        expect(panel.text()).toContain('web.organizations.audit.title');
        expect(panel.text()).toContain('web.organizations.audit.description');

        const table = findActivityTable(wrapper);
        expect(table.exists()).toBe(true);
        // The table fetches for the org in the route.
        expect(table.attributes('data-org-extid')).toBe('on1abc123');
      });

      it('does not show the upgrade notice', async () => {
        wrapper = await mountComponent();
        await switchToActivityTab(wrapper);

        expect(findPanel(wrapper).text()).not.toContain('web.organizations.audit.upgrade_prompt');
      });
    });

    describe('unentitled organization', () => {
      // beforeEach default: mockEntitlements = ['manage_members'] (no audit_logs)

      it('still renders the Activity tab in the tab bar', async () => {
        wrapper = await mountComponent();

        const navTabs = wrapper.find('nav[aria-label="Organization settings tabs"]');
        const activityTab = navTabs
          .findAll('button')
          .find((tab) => tab.attributes('id') === 'org-tab-activity');
        expect(activityTab).toBeDefined();
        expect(activityTab!.text()).toContain('web.organizations.tabs.activity');
      });

      it('opens the panel with the upgrade notice instead of redirecting', async () => {
        wrapper = await mountComponent();
        const activityTab = await switchToActivityTab(wrapper);

        // No redirect: the tab stays selected and its panel renders.
        expect(activityTab.attributes('aria-selected')).toBe('true');
        const panel = findPanel(wrapper);
        expect(panel.exists()).toBe(true);
        expect(panel.text()).toContain('web.organizations.audit.upgrade_prompt');

        // The upgrade CTA links to the plans page.
        const plansLink = panel
          .findAll('a')
          .find((a) => a.attributes('href') === '/billing/on1abc123/plans');
        expect(plansLink).toBeDefined();
        expect(plansLink!.text()).toContain('web.billing.overview.view_plans_action');
      });

      it('never mounts SecretActivityTable (so its fetch cannot fire)', async () => {
        wrapper = await mountComponent();
        await switchToActivityTab(wrapper);

        expect(findActivityTable(wrapper).exists()).toBe(false);
      });
    });

    describe('instance flag off (ORGS_AUDIT_LOGS_ENABLED=false)', () => {
      // Distinct axis from the entitlement: when the instance flag is off the
      // tab is EXCLUDED entirely (not disabled, not upgrade-noticed) — even
      // for an entitled admin.
      beforeEach(() => {
        mockOrgsAuditLogsEnabled.value = false;
        mockEntitlements.value = ['manage_members', 'audit_logs'];
      });

      it('does not render the Activity tab at all', async () => {
        wrapper = await mountComponent();

        const navTabs = wrapper.find('nav[aria-label="Organization settings tabs"]');
        const activityTab = navTabs
          .findAll('button')
          .find((tab) => tab.attributes('id') === 'org-tab-activity');
        expect(activityTab).toBeUndefined();
        expect(findPanel(wrapper).exists()).toBe(false);
      });

      it('never activates activity via keyboard traversal', async () => {
        wrapper = await mountComponent();
        const navTabs = wrapper.find('nav[aria-label="Organization settings tabs"]');

        // Cycle through every reachable tab; activity must never become
        // selected and its panel must never mount.
        const tabCount = navTabs.findAll('button').length;
        for (let i = 0; i <= tabCount; i++) {
          await navTabs.trigger('keydown', { key: 'ArrowRight' });
          await flushPromises();
          await nextTick();

          const selected = navTabs
            .findAll('button')
            .find((tab) => tab.attributes('aria-selected') === 'true');
          expect(selected?.attributes('id')).not.toBe('org-tab-activity');
          expect(findPanel(wrapper).exists()).toBe(false);
          expect(findActivityTable(wrapper).exists()).toBe(false);
        }
      });

      // Deep link (/org/<extid>/activity) on a flag-off install. The URL
      // segment must never seat activeTab='activity' — not even for the window
      // before onMounted's three awaits (initDefinitions / fetchAllPermissions
      // / loadOrganization) resolve, since no tab and no panel matches
      // 'activity' when the flag is off. resolveInitialTab() applies the
      // instance flag synchronously; checkInitialTabRedirect() only corrects
      // it after those fetches land, which is too late to be the only guard.
      describe('deep link to /activity', () => {
        beforeEach(() => {
          mockRouteParams.tab = 'activity';
        });

        it('never seats activity before the mount fetches resolve', () => {
          wrapper = mountComponentUnsettled();

          // Synchronous assertion: no flushPromises, so onMounted's awaits
          // (and checkInitialTabRedirect) have not run yet.
          expect((wrapper.vm as unknown as { activeTab: string }).activeTab).toBe('domains');
          expect(findPanel(wrapper).exists()).toBe(false);
          // The loading skeleton (isLoading starts true) covers this window,
          // so the invalid tab state was never painted — but the state itself
          // must still be valid, independent of that coverage.
          expect(wrapper.find('[role="status"][aria-busy="true"]').exists()).toBe(true);
        });

        it('lands on the default tab with its panel rendered, not a blank area', async () => {
          wrapper = await mountComponent();

          const navTabs = wrapper.find('nav[aria-label="Organization settings tabs"]');
          const selected = navTabs
            .findAll('button')
            .find((tab) => tab.attributes('aria-selected') === 'true');
          expect(selected?.attributes('id')).toBe('org-tab-domains');

          // Content area is populated, not empty.
          expect(wrapper.find('[data-testid="org-section-domains"]').exists()).toBe(true);
          expect(findPanel(wrapper).exists()).toBe(false);
          expect(findActivityTable(wrapper).exists()).toBe(false);
        });
      });
    });

    describe('instance flag on (default)', () => {
      it('renders the Activity tab (unchanged behavior)', async () => {
        // beforeEach default: mockOrgsAuditLogsEnabled = true (absent key on
        // older backends also reads as ON — see features.spec.ts)
        wrapper = await mountComponent();

        const navTabs = wrapper.find('nav[aria-label="Organization settings tabs"]');
        const activityTab = navTabs
          .findAll('button')
          .find((tab) => tab.attributes('id') === 'org-tab-activity');
        expect(activityTab).toBeDefined();
      });

      it('honours a deep link to /activity (flag guard does not overreach)', async () => {
        mockRouteParams.tab = 'activity';
        mockEntitlements.value = ['manage_members', 'audit_logs'];

        wrapper = await mountComponent();

        expect((wrapper.vm as unknown as { activeTab: string }).activeTab).toBe('activity');
        expect(findPanel(wrapper).exists()).toBe(true);
      });
    });


  });
  /**
   * Caution Zone — Delete Organization
   *
   * The delete button pre-disables on the guardrails the server enforces in
   * Onetime::Operations::Org::Delete, so the owner is not walked through a
   * confirm dialog only to be refused:
   *   - :has_domains         -> organization.domain_count > 0
   *   - :active_subscription -> organization.active_subscription
   *     (the wire flag is `Organization#billing_live?`, so it is true for
   *     past_due/unpaid too, not just active/trialing)
   * (:is_default is handled a level up — the whole Caution Zone is replaced by
   * the "contact us" notice for a default workspace.)
   *
   * The server refuses either case regardless; this is UI affordance only, so
   * a payload missing active_subscription leaves the button live rather than
   * locking the owner out.
   */
  describe('Caution Zone — Delete Organization', () => {
    // The zone renders for owners of non-default orgs only.
    const ownedOrg = (overrides: Record<string, unknown> = {}) => ({
      ...mockOrganization,
      is_default: false,
      current_user_role: 'owner',
      domain_count: 0,
      active_subscription: false,
      ...overrides,
    });

    const findDeleteButton = (w: VueWrapper) => w.find('[data-testid="org-delete-button"]');
    const findSubscriptionNotice = (w: VueWrapper) =>
      w.find('[data-testid="org-delete-active-subscription-notice"]');

    it('enables the button when no guardrail applies', async () => {
      mockFetchOrganization.mockResolvedValue(ownedOrg());

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      const button = findDeleteButton(wrapper);
      expect(button.exists()).toBe(true);
      expect(button.attributes('disabled')).toBeUndefined();
      expect(findSubscriptionNotice(wrapper).exists()).toBe(false);
    });

    const startDeletion = async () => {
      mockFetchOrganization.mockResolvedValue(ownedOrg());
      let finish!: () => void;
      mockDeleteOrganization.mockReturnValueOnce(
        new Promise<void>(resolve => { finish = resolve; })
      );
      mockRouteParams.tab = 'settings';
      await mountComponent();
      await findDeleteButton(wrapper).trigger('click');
      wrapper.getComponent({ name: 'ConfirmDialog' }).vm.$emit('confirm');
      await flushPromises();
      expect(mockDeleteOrganization).toHaveBeenCalledWith(mockOrganization.extid);
      return finish;
    };

    it('keeps the next workspace open when deletion finishes late', async () => {
      const finish = await startDeletion();
      mockRouteParams.extid = 'next-org';
      finish();
      await flushPromises();

      expect(mockRouter.push).not.toHaveBeenCalled();
    });

    it('leaves another page with the same workspace ID alone', async () => {
      const finish = await startDeletion();
      wrapper.unmount();
      mockRoute.name = 'Billing Overview';
      finish();
      await flushPromises();

      expect(mockRouter.push).not.toHaveBeenCalled();
    });

    it('redirects after returning to the deleted workspace before the reply', async () => {
      const finish = await startDeletion();
      wrapper.unmount();
      mockRouteParams.extid = 'next-org';
      await nextTick();
      mockRouteParams.extid = mockOrganization.extid;
      await mountComponent();
      expect(findDeleteButton(wrapper).exists()).toBe(true);

      finish();
      await flushPromises();

      expect(mockRouter.push).toHaveBeenCalledWith('/dashboard');
    });

    it('disables the button when the organization has an active subscription', async () => {
      mockFetchOrganization.mockResolvedValue(ownedOrg({ active_subscription: true }));

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      expect(findDeleteButton(wrapper).attributes('disabled')).toBeDefined();
    });

    it('explains why, naming the subscription as the blocker', async () => {
      mockFetchOrganization.mockResolvedValue(ownedOrg({ active_subscription: true }));

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      const notice = findSubscriptionNotice(wrapper);
      expect(notice.exists()).toBe(true);
      expect(notice.text()).toContain(
        'web.organizations.delete_organization_cancel_subscription_first'
      );
    });

    it('never opens the confirm dialog while a guardrail blocks the delete', async () => {
      mockFetchOrganization.mockResolvedValue(ownedOrg({ active_subscription: true }));

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      // Guards the programmatic path, not just the disabled attribute — the
      // store call is what would reach the server and be refused.
      await (
        wrapper.vm as unknown as { handleDeleteOrganization: () => Promise<void> }
      ).handleDeleteOrganization();

      expect(mockDeleteOrganization).not.toHaveBeenCalled();
    });

    it('keeps disabling on domains (unchanged guardrail)', async () => {
      mockFetchOrganization.mockResolvedValue(ownedOrg({ domain_count: 2 }));

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      expect(findDeleteButton(wrapper).attributes('disabled')).toBeDefined();
      expect(wrapper.text()).toContain(
        'web.organizations.delete_organization_remove_domains_first'
      );
    });

    it('leaves the button live when the payload omits active_subscription', async () => {
      // Older/partial payload: the schema normalizes the absent field to false
      // and the server stays authoritative. A UI-side lockout here would be
      // worse than a refused request.
      const { active_subscription: _omitted, ...withoutFlag } = ownedOrg();
      mockFetchOrganization.mockResolvedValue(withoutFlag);

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      expect(findDeleteButton(wrapper).attributes('disabled')).toBeUndefined();
      expect(findSubscriptionNotice(wrapper).exists()).toBe(false);
    });

    it('shows the contact-us notice instead of the zone for a default workspace', async () => {
      mockFetchOrganization.mockResolvedValue(
        ownedOrg({ is_default: true, active_subscription: true })
      );

      wrapper = await mountComponent();
      await switchToSettingsTab(wrapper);

      expect(wrapper.find('[data-testid="org-default-delete-notice"]').exists()).toBe(true);
      expect(findDeleteButton(wrapper).exists()).toBe(false);
    });

    describe('default workspace contact prompt', () => {
      // Real English copy, so the {contact} slot is actually interpolated.
      const realI18n = () =>
        createRealI18n({
          en: JSON.parse(
            readFileSync(resolve(process.cwd(), 'generated/locales/en.json'), 'utf-8')
          ),
        });

      const footerUi = (contactUrl: string) => ({
        footer_links: {
          enabled: false,
          groups: [
            {
              name: 'support',
              links: [{ text: 'Contact', i18n_key: 'web.footer.contact', url: contactUrl }],
            },
          ],
        },
      });

      const mountDefault = async (ui?: Record<string, unknown>) => {
        mockFetchOrganization.mockResolvedValue(ownedOrg({ is_default: true }));
        wrapper = await mountComponent({ ui, i18nPlugin: realI18n() });
        await switchToSettingsTab(wrapper);
        return wrapper.get('[data-testid="org-default-delete-notice"]');
      };

      const contactLink = () => wrapper.find('[data-testid="org-default-delete-contact-link"]');

      it('links "contact support" to an absolute Contact URL in a new tab', async () => {
        const notice = await mountDefault(footerUi('https://example.com/contact'));

        expect(notice.text()).toContain('To delete it, please contact support.');
        expect(contactLink().exists()).toBe(true);
        expect(contactLink().text()).toBe('contact support');
        expect(contactLink().attributes('href')).toBe('https://example.com/contact');
        expect(contactLink().attributes('target')).toBe('_blank');
        expect(contactLink().attributes('rel')).toBe('noopener noreferrer');
      });

      it('links a relative Contact URL in the same tab', async () => {
        await mountDefault(footerUi('/contact'));

        expect(contactLink().attributes('href')).toBe('/contact');
        expect(contactLink().attributes('target')).toBeUndefined();
        expect(contactLink().attributes('rel')).toBeUndefined();
      });

      it('keeps the sentence as plain text when no Contact URL is configured', async () => {
        const notice = await mountDefault(footerUi('  '));

        expect(notice.text()).toContain('To delete it, please contact support.');
        expect(contactLink().exists()).toBe(false);
        expect(notice.find('a').exists()).toBe(false);
      });

      it('keeps the sentence as plain text when footer_links is absent', async () => {
        const notice = await mountDefault();

        expect(notice.text()).toContain('To delete it, please contact support.');
        expect(notice.find('a').exists()).toBe(false);
      });
    });
  });

  /**
   * Tab navigation
   *
   * A tab switch is a router.replace() that changes only :tab. The route lists
   * :tab in meta.keepMountedAcrossParams, so App.vue keeps this instance
   * mounted (src/tests/router/viewKey.spec.ts covers the key); here the view
   * must drive the router for its own switches and follow the route for
   * everyone else's.
   */
  describe('Tab navigation', () => {
    const findTab = (w: VueWrapper, id: string) => w.find(`#org-tab-${id}`);

    const selectedTabId = (w: VueWrapper) =>
      w
        .find('nav[aria-label="Organization settings tabs"]')
        .findAll('button')
        .find((tab) => tab.attributes('aria-selected') === 'true')
        ?.attributes('id');

    const settle = async () => {
      await flushPromises();
      await nextTick();
    };

    it('navigates a clicked tab with router.replace, changing only :tab', async () => {
      wrapper = await mountComponent();

      await findTab(wrapper, 'members').trigger('click');
      await settle();

      expect(selectedTabId(wrapper)).toBe('org-tab-members');
      expect(mockRouter.replace).toHaveBeenCalledTimes(1);
      expect(mockRouter.replace).toHaveBeenCalledWith(tabNavigation('members'));
      expect(mockRouter.push).not.toHaveBeenCalled();
    });

    it('keeps keyboard focus on the tab that ArrowRight / ArrowLeft selects', async () => {
      wrapper = await mountComponent({ attachTo: document.body });

      const domainsTab = findTab(wrapper, 'domains');
      (domainsTab.element as HTMLElement).focus();

      await domainsTab.trigger('keydown', { key: 'ArrowRight' });
      await settle();

      const membersTab = findTab(wrapper, 'members');
      expect(document.activeElement).toBe(membersTab.element);
      expect(membersTab.attributes('aria-selected')).toBe('true');
      expect(membersTab.attributes('tabindex')).toBe('0');
      expect(domainsTab.attributes('tabindex')).toBe('-1');
      expect(mockRouter.replace).toHaveBeenLastCalledWith(tabNavigation('members'));

      await membersTab.trigger('keydown', { key: 'ArrowLeft' });
      await settle();

      expect(document.activeElement).toBe(domainsTab.element);
      expect(domainsTab.attributes('aria-selected')).toBe('true');
      expect(mockRouter.replace).toHaveBeenLastCalledWith(tabNavigation('domains'));
    });

    it('honours a deep link to a tab without navigating', async () => {
      mockRouteParams.tab = 'members';

      wrapper = await mountComponent();

      expect(selectedTabId(wrapper)).toBe('org-tab-members');
      expect(mockRouter.replace).not.toHaveBeenCalled();
    });

    it('follows a :tab change it did not make (Back/Forward, a link to a tab)', async () => {
      wrapper = await mountComponent();

      mockRouteParams.tab = 'activity';
      await settle();
      expect(selectedTabId(wrapper)).toBe('org-tab-activity');
      expect(wrapper.find('[data-testid="org-section-activity"]').exists()).toBe(true);

      // Back onto the bare org URL: the default tab.
      delete mockRouteParams.tab;
      await settle();
      expect(selectedTabId(wrapper)).toBe('org-tab-domains');
      expect(mockRouter.replace).not.toHaveBeenCalled();
    });

    it("never gates another org's :tab with this org's permissions", async () => {
      // A switch to another org remounts the view (its :extid is in the view
      // key). Until then this instance must not bounce the new route's tab.
      mockEntitlements.value = [];
      wrapper = await mountComponent();

      mockRouteParams.extid = 'on1other456';
      mockRouteParams.tab = 'members';
      await settle();

      expect(mockRouter.replace).not.toHaveBeenCalled();
    });

    /**
     * The subscription view has no tab since #2929: /org/:extid/subscription
     * (and the header plan chip) open it. No tab is selected there, so the
     * first tab has to hold the roving tabindex, or the tab list drops out of
     * the Tab sequence and the arrow keys have no tab to move from.
     */
    describe('subscription view (no tab)', () => {
      beforeEach(() => {
        mockRouteParams.tab = 'subscription';
      });

      const tabsInTabSequence = (w: VueWrapper) =>
        w
          .find('nav[aria-label="Organization settings tabs"]')
          .findAll('button[role="tab"][tabindex="0"]')
          .map((tab) => tab.attributes('id'));

      it.each([
        { billingEnabled: true, heading: 'web.billing.subscription.status' },
        { billingEnabled: false, heading: 'web.organizations.billing_coming_soon' },
      ])(
        'is a region named by its heading, not a tabpanel (billing on: $billingEnabled)',
        async ({ billingEnabled, heading }) => {
          wrapper = await mountComponent({ billingEnabled });

          const section = wrapper.find('[data-testid="org-section-subscription"]');
          expect(section.exists()).toBe(true);
          expect(section.element.tagName).toBe('SECTION');
          expect(section.attributes('role')).toBeUndefined();
          expect(section.attributes('tabindex')).toBeUndefined();

          const labelledBy = section.attributes('aria-labelledby');
          expect(labelledBy).toBeTruthy();
          const label = section.find(`#${labelledBy}`);
          expect(label.exists()).toBe(true);
          expect(label.element.tagName).toBe('H3');
          expect(label.text()).toBe(heading);
        }
      );

      it('selects no tab and keeps the first tab in the Tab sequence', async () => {
        wrapper = await mountComponent();

        expect(selectedTabId(wrapper)).toBeUndefined();
        expect(tabsInTabSequence(wrapper)).toEqual(['org-tab-domains']);
        expect(mockRouter.replace).not.toHaveBeenCalled();
      });

      it('moves on with the arrow keys from the first tab', async () => {
        wrapper = await mountComponent({ attachTo: document.body });

        const domainsTab = findTab(wrapper, 'domains');
        (domainsTab.element as HTMLElement).focus();
        await domainsTab.trigger('keydown', { key: 'ArrowRight' });
        await settle();

        const membersTab = findTab(wrapper, 'members');
        expect(document.activeElement).toBe(membersTab.element);
        expect(selectedTabId(wrapper)).toBe('org-tab-members');
        expect(tabsInTabSequence(wrapper)).toEqual(['org-tab-members']);
        expect(mockRouter.replace).toHaveBeenLastCalledWith(tabNavigation('members'));
      });

      it('wraps to the last tab with ArrowLeft from the first tab', async () => {
        wrapper = await mountComponent({ attachTo: document.body });

        const domainsTab = findTab(wrapper, 'domains');
        (domainsTab.element as HTMLElement).focus();
        await domainsTab.trigger('keydown', { key: 'ArrowLeft' });
        await settle();

        const settingsTab = findTab(wrapper, 'general');
        expect(document.activeElement).toBe(settingsTab.element);
        expect(selectedTabId(wrapper)).toBe('org-tab-general');
        expect(mockRouter.replace).toHaveBeenLastCalledWith(tabNavigation('settings'));
      });
    });

    it('never navigates once unmounted', async () => {
      // Gated deep link: checkInitialTabRedirect would navigate to /domains
      // after onMounted's awaits. Unmount before they resolve, as when the
      // user navigates away mid-load.
      mockRouteParams.tab = 'members';
      mockEntitlements.value = [];
      mountComponentUnsettled();

      wrapper.unmount();
      await settle();

      expect(mockRouter.replace).not.toHaveBeenCalled();
    });
  });
});

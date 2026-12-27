// src/tests/apps/workspace/components/navigation/OrganizationScopeSwitcher.close.spec.ts

/**
 * End-to-end close-behaviour regression for the Organization Scope Switcher.
 *
 * Mirrors DomainContextSwitcher.close.spec.ts: it uses the REAL @headlessui/vue
 * Menu so it exercises the actual open/close state machine, then drives the
 * genuine user flow (open -> click -> assert the panel is gone). This guards the
 * same class of bug the domain switcher had — the gear icon's stopPropagation
 * suppressing HeadlessUI's built-in MenuItem close, leaving the dropdown open
 * after navigation.
 *
 * Only the component's data dependencies are stubbed; HeadlessUI is real.
 */

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { nextTick, reactive, ref } from 'vue';
import OrganizationScopeSwitcher from '@/apps/workspace/components/navigation/OrganizationScopeSwitcher.vue';

// NOTE: no vi.mock('@headlessui/vue') here — that is the whole point.

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon="name" />',
    props: ['collection', 'name', 'class', 'ariaLabel'],
  },
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: (key: string) => key }),
}));

const mockPush = vi.fn();
const mockRoute = reactive<{ name?: string; meta: Record<string, unknown>; params: Record<string, unknown> }>({
  name: 'dashboard',
  meta: {},
  params: {},
});
vi.mock('vue-router', () => ({
  useRoute: () => mockRoute,
  useRouter: () => ({ push: mockPush }),
}));

type TestOrg = {
  objid: string;
  extid?: string;
  display_name: string;
  is_default?: boolean;
  is_current_user_default?: boolean;
  planid?: string;
  current_user_role?: 'owner' | 'admin' | 'member' | null;
};

const acme: TestOrg = { objid: 'o1', extid: 'org1', display_name: 'Acme Inc', current_user_role: 'owner' };
const personal: TestOrg = {
  objid: 'o2',
  extid: 'org2',
  display_name: 'Personal',
  is_default: true,
  is_current_user_default: true,
  current_user_role: 'owner',
};

const mockOrganizations = ref<TestOrg[]>([acme, personal]);
const mockCurrentOrganization = ref<TestOrg | null>(acme);
const mockSetCurrentOrganization = vi.fn();
const mockSelectOrganization = vi.fn();
const mockOrgStore = reactive({
  organizations: mockOrganizations,
  currentOrganization: mockCurrentOrganization,
  hasOrganizations: true,
  setCurrentOrganization: mockSetCurrentOrganization,
  selectOrganization: mockSelectOrganization,
});
vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => mockOrgStore,
}));

const dropdown = (w: VueWrapper) =>
  w.find('[data-testid="org-scope-switcher-dropdown"]');

async function openMenu(w: VueWrapper) {
  await w.get('[data-testid="org-scope-switcher-trigger"]').trigger('click');
  await nextTick();
  await flushPromises();
  expect(dropdown(w).exists()).toBe(true);
}

describe('OrganizationScopeSwitcher real-HeadlessUI close behaviour', () => {
  let wrapper: VueWrapper;

  beforeEach(() => {
    vi.clearAllMocks();
    mockRoute.name = 'dashboard';
    mockRoute.meta = {};
    mockRoute.params = {};
    mockOrganizations.value = [acme, personal];
    mockCurrentOrganization.value = acme;
  });

  afterEach(() => {
    if (wrapper) wrapper.unmount();
  });

  it('keeps each duplicate name tied to its workspace after a reorder and a switch', async () => {
    const west = { ...acme, extid: 'onw1234', display_name: 'Studio' };
    const east = { ...personal, extid: 'one1234', display_name: 'Studio' };
    mockOrganizations.value = [west, east];
    mockCurrentOrganization.value = west;
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    const trigger = wrapper.get('[data-testid="org-scope-switcher-trigger"]');
    expect(trigger.attributes('title')).toBe('[w1234] Studio');
    expect(trigger.attributes('aria-label')).toContain('[w1234] Studio');

    mockOrganizations.value = [east, west];
    await openMenu(wrapper);
    const choice = wrapper.get('[data-testid="org-menu-item-one1234"]');
    expect(choice.text()).toContain('[e1234] Studio');
    expect(wrapper.get('[data-testid="org-menu-item-onw1234"]').text()).toContain('[w1234] Studio');
    const gear = '[aria-label="web.organizations.organization_settings – [e1234] Studio"]';
    expect(wrapper.find(gear).exists()).toBe(true);
    await choice.trigger('click');
    expect(mockSelectOrganization).toHaveBeenCalledWith(east);
    mockCurrentOrganization.value = east;
    await nextTick();
    expect(trigger.attributes('title')).toBe('[e1234] Studio');
    expect(trigger.attributes('aria-label')).toContain('[e1234] Studio');

    mockOrganizations.value = [east];
    await nextTick();
    expect(trigger.attributes('title')).toBe('Studio');
    expect(trigger.attributes('aria-label')).toBe('web.organizations.select_organization');
  });

  it('keeps codes distinct from existing names even when whitespace collapses', async () => {
    const first = { ...acme, extid: 'onw1234', display_name: 'Team West' };
    const second = { ...personal, extid: 'one5678', display_name: 'Team  West' };
    const third = { objid: 'o3', extid: 'other', display_name: '[1234] Team West' };
    mockOrganizations.value = [first, second, third];
    mockCurrentOrganization.value = first;
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    await openMenu(wrapper);

    expect(wrapper.get('[data-testid="org-menu-item-onw1234"]').text()).toContain('[w1234]');
    expect(wrapper.get('[data-testid="org-menu-item-other"]').text()).toContain('[1234] Team West');
  });

  it('numbers duplicate choices consistently when there is no short external suffix', async () => {
    const first = { ...acme, extid: undefined, display_name: 'Studio' };
    const second = { ...personal, extid: undefined, display_name: 'Studio' };
    mockOrganizations.value = [second, first];
    mockCurrentOrganization.value = first;
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    await openMenu(wrapper);

    expect(wrapper.get('[data-testid="org-menu-item-o1"]').text()).toContain('[#1] Studio');
    expect(wrapper.get('[data-testid="org-menu-item-o2"]').text()).toContain('[#2] Studio');
    mockOrganizations.value = [first, second];
    await nextTick();
    expect(wrapper.get('[data-testid="org-menu-item-o1"]').text()).toContain('[#1] Studio');
  });

  it('keeps the compact code unique across groups regardless of list order', async () => {
    const orgs = [
      { objid: 'a', extid: 'onw1234', display_name: 'Studio' },
      { objid: 'b', extid: 'one5678', display_name: 'Studio' },
      { objid: 'c', extid: 'onk1234', display_name: 'Bridge' },
      { objid: 'd', extid: 'onm9012', display_name: 'Bridge' },
    ];
    mockOrganizations.value = orgs;
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    const trigger = wrapper.get('[data-testid="org-scope-switcher-trigger"]');

    const codes = async () => {
      const result: string[] = [];
      for (const org of orgs) {
        mockCurrentOrganization.value = org;
        await nextTick();
        result.push(trigger.get('[aria-hidden="true"]').text());
      }
      return result;
    };

    const original = await codes();
    expect(new Set(original).size).toBe(4);
    mockOrganizations.value = [...orgs].reverse();
    expect(await codes()).toEqual(original);
  });

  it('closes the dropdown when the gear/settings icon is clicked (the twin bug)', async () => {
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    await openMenu(wrapper);

    await wrapper
      .get('[aria-label="web.organizations.organization_settings – Personal"]')
      .trigger('click');
    await nextTick();
    await flushPromises();

    expect(mockPush).toHaveBeenCalledWith('/org/org2');
    expect(dropdown(wrapper).exists()).toBe(false);
  });

  // The settings route requires owner or admin (requiresOrgRole: 'admin'); a
  // gear on any other row would only bounce the user to the dashboard.
  it('shows the gear only on rows whose settings page the user can open', async () => {
    mockOrganizations.value = [
      acme,
      { objid: 'o3', extid: 'org3', display_name: 'Admin Of', current_user_role: 'admin' },
      { objid: 'o4', extid: 'org4', display_name: 'Member Of', current_user_role: 'member' },
      { objid: 'o5', extid: 'org5', display_name: 'Role Unknown' },
    ];
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    await openMenu(wrapper);

    const gears = wrapper.findAll('[aria-label^="web.organizations.organization_settings"]');
    expect(gears.map((gear) => gear.attributes('aria-label'))).toEqual([
      'web.organizations.organization_settings – Acme Inc',
      'web.organizations.organization_settings – Admin Of',
    ]);
  });

  it('closes the dropdown when an organization row is selected', async () => {
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    await openMenu(wrapper);

    await wrapper.get('[data-testid="org-menu-item-org2"]').trigger('click');
    await nextTick();
    await flushPromises();

    // The explicit choice goes through the server-syncing action (#4565),
    // not the tab-local setter.
    expect(mockSelectOrganization).toHaveBeenCalledWith(personal);
    expect(mockSetCurrentOrganization).not.toHaveBeenCalled();
    expect(dropdown(wrapper).exists()).toBe(false);
  });

  it('closes the dropdown when the "Manage Organizations" link is clicked', async () => {
    wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
    await openMenu(wrapper);

    await wrapper.get('[data-testid="org-scope-manage-link"]').trigger('click');
    await nextTick();
    await flushPromises();

    expect(mockPush).toHaveBeenCalledWith('/orgs');
    expect(dropdown(wrapper).exists()).toBe(false);
  });

  // /orgs is owner-only (anyOrgMeetsRole(store, 'owner')); the footer link
  // must not offer a page that bounces the user.
  describe('"Manage Organizations" link', () => {
    const memberOf: TestOrg = {
      objid: 'o6',
      extid: 'org6',
      display_name: 'Member Of',
      current_user_role: 'member',
    };
    const adminOf: TestOrg = {
      objid: 'o7',
      extid: 'org7',
      display_name: 'Admin Of',
      current_user_role: 'admin',
    };

    it('is hidden from a user who owns none of their orgs', async () => {
      mockOrganizations.value = [memberOf, adminOf];
      mockCurrentOrganization.value = memberOf;
      wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
      await openMenu(wrapper);

      expect(wrapper.find('[data-testid="org-scope-manage-link"]').exists()).toBe(false);
    });

    it('is shown when the user owns any org in the list', async () => {
      mockOrganizations.value = [memberOf, personal];
      mockCurrentOrganization.value = memberOf;
      wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });
      await openMenu(wrapper);

      expect(wrapper.find('[data-testid="org-scope-manage-link"]').exists()).toBe(true);
    });
  });

  // The default icon marks this user's default (is_current_user_default), not
  // the OWNER's auto-created workspace (is_default), which a member of the
  // company's default workspace sees flagged too.
  describe('default icon', () => {
    const triggerIcon = (w: VueWrapper) =>
      w.find('[data-testid="org-scope-switcher-trigger"] [data-icon="building-office"]');

    it("is not shown on someone else's default workspace", () => {
      const companyDefault: TestOrg = {
        objid: 'o8',
        extid: 'org8',
        display_name: 'Company',
        is_default: true,
        is_current_user_default: false,
        current_user_role: 'member',
      };
      mockOrganizations.value = [companyDefault, personal];
      mockCurrentOrganization.value = companyDefault;
      wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });

      expect(triggerIcon(wrapper).exists()).toBe(false);
    });

    it("is shown on this user's default", () => {
      mockCurrentOrganization.value = personal;
      wrapper = mount(OrganizationScopeSwitcher, { attachTo: document.body });

      expect(triggerIcon(wrapper).exists()).toBe(true);
    });
  });
});

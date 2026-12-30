// src/tests/apps/workspace/billing/BillingOverview.spec.ts

import { watchNavigationAttempts } from '@/router/navigationAttempts';
import { useRouter } from 'vue-router';
import { mount, VueWrapper, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';
import BillingOverview from '@/apps/workspace/billing/BillingOverview.vue';
import { nextTick, ref } from 'vue';
import {
  createMockOverviewResponse,
  mockOverviewResponses,
} from '@/tests/fixtures/billing.fixture';
import { createTestI18n } from '@tests/setup';

type BillingRoute = { fullPath: string; meta: object };
const beforeLeave = vi.hoisted(() => vi.fn<(guard: () => boolean) => void>());
const beforeUpdate = vi.hoisted(() =>
  vi.fn<(guard: (to: BillingRoute, from: BillingRoute) => boolean) => void>()
);

vi.mock('vue-router', () => ({
  onBeforeRouteLeave: beforeLeave,
  onBeforeRouteUpdate: beforeUpdate,
  useRouter: vi.fn(() => ({})),
  useRoute: () => ({
    path: '/billing/on1abc123/overview',
    params: { extid: 'on1abc123' },
    query: {},
  }),
}));
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />', props: ['collection', 'name', 'class'] },
}));
vi.mock('@/shared/components/layout/BillingLayout.vue', () => ({
  default: { name: 'BillingLayout', template: '<div class="billing-layout"><slot /></div>' },
}));
vi.mock('@/shared/components/forms/BasicFormAlerts.vue', () => ({
  default: {
    name: 'BasicFormAlerts',
    template: '<div class="form-alerts">{{ error || success }}</div>',
    props: ['error', 'success'],
  },
}));

const mockGetOverview = vi.fn();
const mockCreatePortalSession = vi.fn();
vi.mock('@/services/billing.service', () => ({
  BillingService: {
    getOverview: (...args: unknown[]) => mockGetOverview(...args),
    createPortalSession: (...args: unknown[]) => mockCreatePortalSession(...args),
  },
}));

// Lightweight org shape for store mock (not full Organization type)
const mockOrganization = {
  objid: 'org_123', extid: 'on1abc123', display_name: 'Test Organization',
  description: null, owner_id: 'cust_456', contact_email: 'test@example.com',
  planid: 'identity_plus_v1', entitlements: ['api_access'], limits: { teams: 1 }, is_default: true,
  created: new Date('2024-01-01'), updated: new Date('2024-01-01'),
};
const mockFreeOrganization = {
  objid: 'org_456', extid: 'on2def456', display_name: 'Free Org',
  description: null, owner_id: 'cust_789', contact_email: 'free@example.com',
  planid: '', entitlements: [] as string[], limits: { teams: 0 }, is_default: false,
  created: new Date('2024-01-01'), updated: new Date('2024-01-01'),
};

type MockOrg = typeof mockOrganization;
const storeState = { organizations: [] as MockOrg[] };
const mockFetchOrganizations = vi.fn();
const mockFetchOrganization = vi.fn();
const mockUpdateOrganization = vi.fn();

vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => ({
    get organizations() { return storeState.organizations; },
    fetchOrganizations: mockFetchOrganizations,
    fetchOrganization: mockFetchOrganization,
    updateOrganization: mockUpdateOrganization,
  }),
}));

const mockEntitlements = ref<string[]>([]);
const mockInitDefinitions = vi.fn();
vi.mock('@/shared/composables/useEntitlements', () => ({
  useEntitlements: () => ({
    entitlements: mockEntitlements,
    formatEntitlement: (key: string) => `Formatted: ${key}`,
    initDefinitions: mockInitDefinitions,
  }),
}));

vi.mock('@/schemas/errors', () => ({
  classifyError: (err: unknown) => ({ message: err instanceof Error ? err.message : 'Unknown error' }),
}));
vi.mock('@/types/billing', () => ({
  getPlanLabel: (id: string) => {
    const names: Record<string, string> = {
      identity_plus_v1: 'Identity Plus',
      identity: 'Identity Plus (Early Supporter)',
    };
    return names[id] || id;
  },
  isLegacyPlan: (planId: string) => planId === 'identity',
  isFreePlan: (planId: string) => !planId || planId === 'free' || planId.startsWith('free_'),
}));

// Use shared fixture factory for overview response
const defaultOverviewResponse = createMockOverviewResponse({
  organization: { id: 'org_123', external_id: 'on1abc123', display_name: 'Test Org', billing_email: null },
});

const i18n = createTestI18n();

const routerLinkStub = { template: '<a class="router-link"><slot /></a>', props: ['to'] };

describe('BillingOverview', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    storeState.organizations = [];
    mockEntitlements.value = [];
    mockInitDefinitions.mockResolvedValue(undefined);
    mockGetOverview.mockResolvedValue(defaultOverviewResponse);
  });

  afterEach(() => { wrapper?.unmount(); });

  const mountComponent = async (options: { organizations?: MockOrg[]; attachTo?: HTMLElement } = {}) => {
    const orgs = options.organizations ?? [mockOrganization];
    storeState.organizations = orgs;
    mockFetchOrganization.mockImplementation(
      async (extid: string) => orgs.find(o => o.extid === extid) || orgs[0]
    );
    mockFetchOrganizations.mockImplementation(async () => {
      storeState.organizations = orgs;
      return orgs;
    });

    const component = mount(BillingOverview, {
      attachTo: options.attachTo,
      global: { plugins: [i18n, pinia], stubs: { RouterLink: routerLinkStub } },
    });
    await flushPromises();
    await nextTick();
    return component;
  };

  const route = (id: string) => ({ fullPath: `/billing/${id}/overview`, meta: {} });
  const canSwitch = () =>
    beforeUpdate.mock.calls.every(([guard]) => guard(route('on2def456'), route('on1abc123')) !== false);
  const canLeave = () => beforeLeave.mock.calls.every(([guard]) => guard() !== false);

  describe('Loading State', () => {
    it('renders loading state initially', async () => {
      storeState.organizations = [mockOrganization];
      let resolveOrg: (value: MockOrg) => void;
      mockFetchOrganization.mockReturnValue(new Promise(r => { resolveOrg = r; }));

      wrapper = mount(BillingOverview, {
        global: { plugins: [i18n, pinia], stubs: { RouterLink: routerLinkStub } },
      });
      expect(wrapper.find('.billing-layout').exists()).toBe(true);

      resolveOrg!(mockOrganization);
      await flushPromises();
      // Component renders plan info after loading
      expect(wrapper.text()).toContain('web.billing.overview.current_plan');
    });
  });

  describe('Billing email', () => {
    const edit = '[data-testid="billing-email-edit-btn"]';
    const form = '[data-testid="billing-email-field"] form';

    describe('leaving the editor', () => {
      const canReload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));

      afterEach(() => vi.restoreAllMocks());

      it('asks before switching workspaces, leaving or reloading only with a changed address', async () => {
        const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
        wrapper = await mountComponent();
        await wrapper.get(edit).trigger('click');
        const input = wrapper.get<HTMLInputElement>('#billing-email');
        expect(canSwitch()).toBe(true);
        expect(canReload()).toBe(true);

        await input.setValue('draft@example.com');
        expect(canSwitch()).toBe(false);
        expect(canLeave()).toBe(false);
        expect(canReload()).toBe(false);
        expect(input.element.value).toBe('draft@example.com');
        confirm.mockReturnValue(true);
        expect(canSwitch()).toBe(true);
        expect(confirm).toHaveBeenCalledTimes(3);
        expect(mockUpdateOrganization).not.toHaveBeenCalled();
      });

      it('keeps the failed edit guarded until a successful retry', async () => {
        const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
        const org = { ...mockOrganization, billing_email: 'accounts@example.com' };
        wrapper = await mountComponent({ organizations: [org] });
        await wrapper.get(edit).trigger('click');
        expect(canSwitch()).toBe(true);
        await wrapper.get('#billing-email').setValue('retry@example.com');
        mockUpdateOrganization.mockRejectedValueOnce(new Error('Update failed'));
        await wrapper.get(form).trigger('submit');
        await flushPromises();
        expect(canSwitch()).toBe(false);
        expect(canReload()).toBe(false);
        expect(wrapper.text()).toContain('Update failed');

        mockUpdateOrganization.mockResolvedValueOnce({ ...org, billing_email: 'retry@example.com' });
        await wrapper.get(form).trigger('submit');
        await flushPromises();
        expect(canSwitch()).toBe(true);
        expect(canReload()).toBe(true);
        expect(confirm).toHaveBeenCalledOnce();
      });
    });

    it('keeps the editor open on the Enter keyup from Edit and restores focus on Escape', async () => {
      wrapper = await mountComponent({ attachTo: document.body });
      await wrapper.get(edit).trigger('click');
      const input = wrapper.get('#billing-email');
      await input.trigger('keyup.enter');
      expect(document.activeElement).toBe(input.element);
      await input.trigger('keyup', { key: 'Escape' });
      expect(document.activeElement).toBe(wrapper.get(edit).element);
      expect(mockUpdateOrganization).not.toHaveBeenCalled();
    });

    it('blocks overlapping saves and accepts a correction after the first save', async () => {
      const first = 'first@example.com';
      const second = 'second@example.com';
      let finish!: () => void;
      const pending = new Promise<void>((resolve) => { finish = resolve; });
      mockUpdateOrganization.mockReturnValueOnce(
        pending.then(() => ({ ...mockOrganization, billing_email: first }))
      );
      wrapper = await mountComponent({ attachTo: document.body });
      await wrapper.get(edit).trigger('click');
      const input = wrapper.get<HTMLInputElement>('#billing-email');
      await input.setValue(first);
      await wrapper.get(form).trigger('submit');
      await wrapper.get(form).trigger('submit');
      expect(mockUpdateOrganization).toHaveBeenCalledTimes(1);
      expect(mockUpdateOrganization).toHaveBeenCalledWith(mockOrganization.extid, {
        billing_email: first,
      });
      expect(input.element.readOnly).toBe(true);
      await input.trigger('keyup', { key: 'Escape' });
      expect(wrapper.get('#billing-email').element).toBe(input.element);
      expect(document.activeElement).toBe(input.element);

      finish();
      await flushPromises();
      expect(wrapper.text()).toContain(first);
      expect(document.activeElement).toBe(wrapper.get(edit).element);

      await wrapper.get(edit).trigger('click');
      const correction = wrapper.get<HTMLInputElement>('#billing-email');
      expect(correction.element.readOnly).toBe(false);
      expect(correction.element.value).toBe(first);
      await correction.setValue(second);
      mockUpdateOrganization.mockResolvedValueOnce({ ...mockOrganization, billing_email: second });
      await wrapper.get(form).trigger('submit');
      await flushPromises();
      expect(mockUpdateOrganization).toHaveBeenCalledTimes(2);
      expect(mockUpdateOrganization).toHaveBeenLastCalledWith(mockOrganization.extid, {
        billing_email: second,
      });
      expect(wrapper.text()).toContain(second);
    });

    it('shows the confirmed address even if a follow-up read would fail', async () => {
      wrapper = await mountComponent();
      mockFetchOrganization.mockRejectedValue(new Error('Refresh unavailable'));
      mockUpdateOrganization.mockResolvedValueOnce({
        ...mockOrganization,
        billing_email: 'confirmed@example.com',
      });
      await wrapper.get(edit).trigger('click');
      await wrapper.get('#billing-email').setValue('Confirmed@example.com');
      await wrapper.get(form).trigger('submit');
      await flushPromises();

      expect(wrapper.text()).toContain('confirmed@example.com');
      expect(mockFetchOrganization).toHaveBeenCalledTimes(1);
      expect(mockGetOverview).toHaveBeenCalledTimes(1);
      await wrapper.get(edit).trigger('click');
      expect(wrapper.get<HTMLInputElement>('#billing-email').element.value)
        .toBe('confirmed@example.com');
    });

    it('reports each rejection in the same live region and describes the focused field', async () => {
      wrapper = await mountComponent({ attachTo: document.body });
      await wrapper.get(edit).trigger('click');
      const input = wrapper.get<HTMLInputElement>('#billing-email');
      const alert = wrapper.get(`${form} [role="alert"]`);
      expect(alert.text()).toBe('');
      expect(input.attributes('aria-describedby')).toBeUndefined();
      await input.setValue('first@example.com');

      for (let attempt = 1; attempt <= 2; attempt++) {
        let reject!: (reason: Error) => void;
        mockUpdateOrganization.mockReturnValueOnce(new Promise((_, fail) => { reject = fail; }));
        await wrapper.get(form).trigger('submit');
        expect(alert.text()).toBe('');
        expect(input.attributes('aria-describedby')).toBeUndefined();
        reject(new Error('Update failed'));
        await flushPromises();
        expect(wrapper.get(`${form} [role="alert"]`).element).toBe(alert.element);
        expect(alert.text()).toContain('Update failed');
        expect(document.getElementById(input.attributes('aria-describedby') ?? '')).toBe(alert.element);
        expect(document.activeElement).toBe(input.element);
        expect(mockUpdateOrganization).toHaveBeenCalledTimes(attempt);
      }
    });

    it('clears the previous rejection when the owner corrects the draft', async () => {
      wrapper = await mountComponent();
      await wrapper.get(edit).trigger('click');
      const input = wrapper.get('#billing-email');
      await input.setValue('first@example.com');
      mockUpdateOrganization.mockRejectedValueOnce(new Error('Update failed'));
      await wrapper.get(form).trigger('submit');
      await flushPromises();
      expect(wrapper.text()).toContain('Update failed');

      await input.setValue('corrected@example.com');
      expect(wrapper.text()).not.toContain('Update failed');
      expect(input.attributes('aria-describedby')).toBeUndefined();
      expect(mockUpdateOrganization).toHaveBeenCalledOnce();
    });

    it('lets the owner correct and retry a rejected save without leaving the field', async () => {
      mockUpdateOrganization.mockRejectedValueOnce(new Error('Update failed'));
      wrapper = await mountComponent({ attachTo: document.body });
      await wrapper.get(edit).trigger('click');
      const input = wrapper.get<HTMLInputElement>('#billing-email');
      await input.setValue('first@example.com');
      const save = wrapper.get<HTMLButtonElement>('[data-testid="billing-email-save-btn"]');
      save.element.focus();
      await save.trigger('click');
      expect(mockUpdateOrganization).toHaveBeenCalledTimes(1);
      await flushPromises();
      expect(input.element.readOnly).toBe(false);
      expect(input.element.value).toBe('first@example.com');
      expect(document.activeElement).toBe(input.element);
      mockUpdateOrganization.mockResolvedValueOnce({
        ...mockOrganization,
        billing_email: 'retry@example.com',
      });
      await input.setValue('retry@example.com');
      await wrapper.get(form).trigger('submit');
      await flushPromises();
      expect(mockUpdateOrganization).toHaveBeenCalledTimes(2);
      expect(mockUpdateOrganization).toHaveBeenLastCalledWith(mockOrganization.extid, {
        billing_email: 'retry@example.com',
      });
    });
  });

  describe('Billing overview recovery', () => {
    const retry = '[data-testid="billing-overview-retry"]';
    const edit = '[data-testid="billing-email-edit-btn"]';
    const form = '[data-testid="billing-email-field"] form';
    const owner = { ...mockOrganization, current_user_role: 'owner' };
    const overview = createMockOverviewResponse({ portal_available: true });

    it('keeps a failed overview visible after saving and reloads only the missing data', async () => {
      mockGetOverview.mockRejectedValueOnce(new Error('Overview unavailable'));
      wrapper = await mountComponent({ organizations: [owner], attachTo: document.body });
      mockUpdateOrganization.mockResolvedValueOnce({ ...owner, billing_email: 'saved@example.com' });
      await wrapper.get(edit).trigger('click');
      await wrapper.get('#billing-email').setValue('saved@example.com');
      await wrapper.get(form).trigger('submit');
      await flushPromises();

      expect(wrapper.text()).toContain('Overview unavailable');
      expect(wrapper.text()).toContain('saved@example.com');
      expect(wrapper.text()).toContain('web.organizations.billing_email_updated');
      expect(mockGetOverview).toHaveBeenCalledTimes(1);
      expect(wrapper.find('[data-testid="billing-portal-card"]').exists()).toBe(false);

      mockGetOverview.mockResolvedValueOnce(overview);
      const button = wrapper.get<HTMLButtonElement>(retry);
      button.element.focus();
      await button.trigger('click');
      await flushPromises();

      expect(mockGetOverview).toHaveBeenCalledTimes(2);
      expect(mockGetOverview).toHaveBeenLastCalledWith(owner.extid);
      expect(mockFetchOrganization).toHaveBeenCalledTimes(1);
      expect(mockUpdateOrganization).toHaveBeenCalledTimes(1);
      expect(wrapper.find(retry).exists()).toBe(false);
      expect(wrapper.text()).not.toContain('Overview unavailable');
      expect(wrapper.text()).toContain('saved@example.com');
      expect(wrapper.find('[data-testid="billing-period-end"]').exists()).toBe(true);
      expect(wrapper.find('[data-testid="billing-portal-card"]').exists()).toBe(true);
      expect(document.activeElement?.textContent).toContain('web.billing.overview.current_plan');
    });

    it('keeps a rejected edit and its error through failed and overlapping overview retries', async () => {
      mockGetOverview.mockRejectedValueOnce(new Error('Overview unavailable'));
      wrapper = await mountComponent({ attachTo: document.body });
      mockUpdateOrganization.mockRejectedValueOnce(new Error('Save failed'));
      await wrapper.get(edit).trigger('click');
      const input = wrapper.get<HTMLInputElement>('#billing-email');
      await input.setValue('draft@example.com');
      await wrapper.get(form).trigger('submit');
      await flushPromises();

      mockGetOverview.mockRejectedValueOnce(new Error('Still unavailable'));
      await wrapper.get(retry).trigger('click');
      await flushPromises();
      expect(wrapper.text()).toContain('Still unavailable');
      expect(wrapper.text()).toContain('Save failed');

      let finish!: (value: typeof overview) => void;
      mockGetOverview.mockReturnValueOnce(new Promise((resolve) => { finish = resolve; }));
      await wrapper.get(retry).trigger('click');
      await wrapper.get(retry).trigger('click');
      expect(mockGetOverview).toHaveBeenCalledTimes(3);
      input.element.focus();
      finish(overview);
      await flushPromises();

      expect(wrapper.find(retry).exists()).toBe(false);
      expect(wrapper.text()).toContain('Save failed');
      expect(document.activeElement).toBe(input.element);
      expect(input.element.value).toBe('draft@example.com');
      expect(mockUpdateOrganization).toHaveBeenCalledTimes(1);
      expect(mockFetchOrganization).toHaveBeenCalledTimes(1);
    });
  });

  describe('Plan Display', () => {
    it('displays current plan name', async () => {
      wrapper = await mountComponent();
      expect(wrapper.text()).toContain('Identity Plus');
    });

    it('shows "Free" for users without subscription', async () => {
      mockGetOverview.mockResolvedValueOnce(mockOverviewResponses.free);
      wrapper = await mountComponent({ organizations: [mockFreeOrganization] });
      expect(wrapper.text()).toContain('web.billing.plans.free_plan');
    });
  });

  describe('Entitlements Display', () => {
    it('renders entitlements list from plan features', async () => {
      wrapper = await mountComponent();
      expect(wrapper.text()).toContain('web.billing.features.feature1');
      expect(wrapper.text()).toContain('web.billing.features.feature2');
    });

    it('shows entitlements loading skeleton during load', async () => {
      let resolveOverview: (value: ReturnType<typeof createMockOverviewResponse>) => void;
      storeState.organizations = [mockOrganization];
      mockFetchOrganization.mockResolvedValue(mockOrganization);
      mockGetOverview.mockImplementationOnce(() => new Promise(r => { resolveOverview = r; }));

      wrapper = mount(BillingOverview, {
        global: { plugins: [i18n, pinia], stubs: { RouterLink: routerLinkStub } },
      });

      await nextTick();
      await nextTick();
      expect(wrapper.find('.billing-layout').exists()).toBe(true);

      resolveOverview!(defaultOverviewResponse);
      await flushPromises();
      expect(wrapper.text()).toContain('web.billing.features.feature1');
    });

    it('handles entitlements API error gracefully', async () => {
      mockGetOverview.mockRejectedValueOnce(new Error('Failed to load billing'));
      wrapper = await mountComponent();
      expect(wrapper.text()).toContain('Failed to load billing');
      expect(wrapper.find('.billing-layout').exists()).toBe(true);
    });
  });

  describe('URL-based Org Routing', () => {
    it('loads organization data based on URL extid param', async () => {
      const orgs = [mockOrganization, mockFreeOrganization];
      wrapper = await mountComponent({ organizations: orgs });

      // Component loads data for org specified in URL params (on1abc123)
      expect(mockGetOverview).toHaveBeenCalledWith('on1abc123');
      expect(mockFetchOrganization).toHaveBeenCalledWith('on1abc123', expect.any(Function));
    });

    it('displays organization name from URL param', async () => {
      wrapper = await mountComponent({ organizations: [mockOrganization] });
      // Org selector was removed - routing is now URL-based
      expect(wrapper.find('#org-select').exists()).toBe(false);
    });
  });

  describe('Action Buttons', () => {
    it('links subscribers to the workspace plans page to check or undo cancellation', async () => {
      wrapper = await mountComponent();
      const link = wrapper.getComponent(routerLinkStub);
      expect(link.text()).toContain('web.billing.overview.manage_subscription');
      expect(link.props('to')).toEqual({ name: 'Billing Plans', params: { extid: 'on1abc123' } });
    });

    it('still offers management if an active subscription has no recorded period end', async () => {
      mockGetOverview.mockResolvedValueOnce(createMockOverviewResponse({
        subscription: { ...defaultOverviewResponse.subscription!, period_end: null },
      }));
      wrapper = await mountComponent();

      expect(wrapper.text()).toContain('web.billing.overview.manage_subscription');
      expect(wrapper.find('[data-testid="billing-period-end"]').exists()).toBe(false);
    });

    it.each(['canceled', 'past_due'] as const)('shows %s even with a paid plan and future date', async (status) => {
      mockGetOverview.mockResolvedValueOnce(createMockOverviewResponse({
        subscription: {
          ...defaultOverviewResponse.subscription!,
          status,
          active: false,
          canceled: status === 'canceled',
          past_due: status === 'past_due',
        },
      }));
      wrapper = await mountComponent();

      expect(wrapper.text()).toContain(`web.billing.subscription.${status}`);
      expect(wrapper.text()).not.toContain('web.billing.subscription.active');
      expect(wrapper.text()).toContain('web.billing.overview.change_plan');
      expect(wrapper.find('[data-testid="billing-period-end"]').exists()).toBe(false);
    });

    it('keeps management for legacy plans without inferring an active subscription', async () => {
      mockGetOverview.mockResolvedValueOnce(createMockOverviewResponse({ subscription: null }));
      wrapper = await mountComponent({ organizations: [{ ...mockOrganization, planid: 'identity' }] });

      expect(wrapper.text()).not.toContain('web.billing.subscription.active');
      expect(wrapper.text()).toContain('web.billing.overview.manage_subscription');
    });

    it('shows "Upgrade Plan" button for free users', async () => {
      mockGetOverview.mockResolvedValueOnce(mockOverviewResponses.free);
      wrapper = await mountComponent({ organizations: [mockFreeOrganization] });
      expect(wrapper.text()).toContain('web.billing.overview.upgrade_plan');
    });
  });

  describe('Empty State', () => {
    it('shows empty state when no organizations', async () => {
      wrapper = await mountComponent({ organizations: [] });
      expect(wrapper.text()).toContain('web.billing.overview.no_organizations_title');
      expect(wrapper.find('a').exists()).toBe(true);
    });
  });

  describe('Current billing period', () => {
    it('does not promise a charge when a subscription could be scheduled to end', async () => {
      // Overview sends active=true and canceled=false even during a scheduled cancellation.
      const end = Math.floor(Date.now() / 1000) + 6 * 86400;
      mockGetOverview.mockResolvedValueOnce(createMockOverviewResponse({
        subscription: { ...defaultOverviewResponse.subscription!, period_end: String(end) },
      }));
      wrapper = await mountComponent();

      expect(wrapper.text()).toContain('web.billing.subscription.active');
      expect(wrapper.text()).not.toContain('web.billing.overview.next_billing_date');
      const period = wrapper.get('[data-testid="billing-period-end"]');
      expect(period.text()).toContain('web.billing.currency_migration.current_period_ends');
      expect(period.text()).toContain(new Date(end * 1000).toLocaleDateString());
      expect(period.text()).toContain('6 web.UNITS.ttl_remaining.time.day');
    });

    it('updates the remaining days and drops an expired period without reloading', async () => {
      vi.useFakeTimers({ toFake: ['Date', 'setInterval', 'clearInterval'] });
      try {
        const end = Math.floor(Date.now() / 1000) + 86400 + 10;
        mockGetOverview.mockResolvedValueOnce(createMockOverviewResponse({
          subscription: { ...defaultOverviewResponse.subscription!, period_end: String(end) },
        }));
        wrapper = await mountComponent();
        const period = '[data-testid="billing-period-end"]';
        expect(wrapper.get(period).text()).toContain('2 web.UNITS.ttl_remaining.time.day');

        await vi.advanceTimersByTimeAsync(60_000);
        expect(wrapper.get(period).text()).toContain('1 web.UNITS.ttl_remaining.time.day');

        vi.setSystemTime(end * 1000);
        await vi.advanceTimersByTimeAsync(60_000);
        expect(wrapper.find(period).exists()).toBe(false);
        expect(mockGetOverview).toHaveBeenCalledTimes(1);
      } finally {
        vi.useRealTimers();
      }
    });

    it('does not count down a period that already ended', async () => {
      const end = Math.floor(Date.now() / 1000) - 3 * 86400;
      mockGetOverview.mockResolvedValueOnce(createMockOverviewResponse({
        subscription: { ...defaultOverviewResponse.subscription!, period_end: String(end) },
      }));
      wrapper = await mountComponent();

      expect(wrapper.text()).not.toContain('web.UNITS.ttl_remaining.time.day');
      expect(wrapper.find('[data-testid="billing-period-end"]').exists()).toBe(false);
    });

    // `period_end` is epoch SECONDS as a decimal string, or null. Each case is
    // a value the wire can carry; none may render a date. '0' has its own case
    // because the truthiness check this replaced excluded 0 by accident, and a
    // parse-then-render would put 1 Jan 1970 on the page.
    it.each([
      ['null, the API value for an org with no recorded period end', null],
      ['an empty string', ''],
      ["'0', an unset field that survived as a zero epoch", '0'],
      ['a non-numeric string', 'not-a-timestamp'],
    ])('does not display a period end when period_end is %s', async (_label, periodEnd) => {
      const noDateResponse = createMockOverviewResponse({
        organization: { id: 'org_123', external_id: 'on1abc123', display_name: 'Test Org', billing_email: null },
        subscription: {
          id: 'sub_123',
          status: 'active',
          period_end: periodEnd,
          active: true,
          past_due: false,
          canceled: false,
        },
      });
      mockGetOverview.mockResolvedValueOnce(noDateResponse);
      wrapper = await mountComponent();
      const periodEndEl = wrapper.find('[data-testid="billing-period-end"]');
      expect(periodEndEl.exists()).toBe(false);
    });

    it('does not display a period end for free users', async () => {
      mockGetOverview.mockResolvedValueOnce(mockOverviewResponses.free);
      wrapper = await mountComponent({ organizations: [mockFreeOrganization] });
      const periodEndEl = wrapper.find('[data-testid="billing-period-end"]');
      expect(periodEndEl.exists()).toBe(false);
    });
  });

  describe('Billing Portal', () => {
    const ownerOrganization = { ...mockOrganization, current_user_role: 'owner' };
    const memberOrganization = { ...mockOrganization, current_user_role: 'member' };
    const portalOverview = createMockOverviewResponse({
      organization: { id: 'org_123', external_id: 'on1abc123', display_name: 'Test Org', billing_email: null },
      portal_available: true,
    });

    let originalLocation: Location;

    beforeEach(() => {
      originalLocation = window.location;
      Object.defineProperty(window, 'location', {
        value: { href: '', origin: 'https://onetimesecret.com' },
        writable: true,
        configurable: true,
      });
    });

    afterEach(() => {
      Object.defineProperty(window, 'location', {
        value: originalLocation,
        writable: true,
        configurable: true,
      });
    });

    it('shows the portal card to an owner when the organization has a billing account', async () => {
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      wrapper = await mountComponent({ organizations: [ownerOrganization] });

      const card = wrapper.find('[data-testid="billing-portal-card"]');
      expect(card.exists()).toBe(true);
      expect(card.text()).toContain('web.billing.portal.open_portal');
    });

    it('hides the portal card from a non-owner member', async () => {
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      wrapper = await mountComponent({ organizations: [memberOrganization] });

      expect(wrapper.find('[data-testid="billing-portal-card"]').exists()).toBe(false);
    });

    it('hides the portal card when the organization has no billing account', async () => {
      mockGetOverview.mockResolvedValueOnce(
        createMockOverviewResponse({ portal_available: false })
      );
      wrapper = await mountComponent({ organizations: [ownerOrganization] });

      expect(wrapper.find('[data-testid="billing-portal-card"]').exists()).toBe(false);
    });

    it('opens the portal session for the organization in the URL', async () => {
      const portalUrl = 'https://billing.stripe.com/p/session/test_123';
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      mockCreatePortalSession.mockResolvedValueOnce({ portal_url: portalUrl });
      wrapper = await mountComponent({ organizations: [ownerOrganization] });

      await wrapper.find('[data-testid="billing-portal-btn"]').trigger('click');
      await flushPromises();

      expect(mockCreatePortalSession).toHaveBeenCalledWith('on1abc123');
      expect(window.location.href).toBe(portalUrl);
    });

    it.each(['leave', 'switch', 'unmount'] as const)(
      'ignores a delayed portal redirect after %s',
      async (navigation) => {
        const portalUrl = 'https://billing.stripe.com/p/session/test_123';
        let finish!: () => void;
        mockCreatePortalSession.mockReturnValueOnce(new Promise(resolve => {
          finish = () => resolve({ portal_url: portalUrl });
        }));
        mockGetOverview.mockResolvedValueOnce(portalOverview);
        wrapper = await mountComponent({ organizations: [ownerOrganization] });
        const button = wrapper.get('[data-testid="billing-portal-btn"]');
        await button.trigger('click');
        expect(mockCreatePortalSession).toHaveBeenCalledTimes(1);

        if (navigation === 'unmount') {
          wrapper.unmount();
        } else {
          // A slow destination leaves Overview mounted while the request finishes.
          expect(navigation === 'switch' ? canSwitch() : canLeave()).toBe(true);
          expect(button.attributes('disabled')).toBeDefined();
        }
        finish();
        await flushPromises();
        expect(window.location.href).toBe('');

        if (navigation !== 'unmount') {
          // A later guard can cancel the navigation. An explicit retry still works.
          mockCreatePortalSession.mockResolvedValueOnce({ portal_url: portalUrl });
          await button.trigger('click');
          await flushPromises();
          expect(window.location.href).toBe(portalUrl);
        }
      }
    );

    it.each(['pending', 'canceled', 'error'] as const)(
      'ignores a portal reply when a global guard delays a workspace switch (%s)',
      async (outcome) => {
        const { createRouter, createMemoryHistory } =
          await vi.importActual<typeof import('vue-router')>('vue-router');
        const router = createRouter({
          history: createMemoryHistory(),
          routes: [{ path: '/billing/:extid/overview', component: {} }],
        });
        watchNavigationAttempts(router);
        await router.push('/billing/on1abc123/overview');
        let cancel!: () => void;
        router.beforeEach(() => new Promise<false>(resolve => { cancel = () => resolve(false); }));
        vi.mocked(useRouter).mockReturnValueOnce(router);

        let reply!: () => void;
        mockCreatePortalSession.mockReturnValueOnce(new Promise((resolve, reject) => {
          reply = () => outcome === 'error'
            ? reject(new Error('Old workspace error'))
            : resolve({ portal_url: 'https://billing.stripe.com/p/session/test_123' });
        }));
        mockGetOverview.mockResolvedValueOnce(portalOverview);
        wrapper = await mountComponent({ organizations: [ownerOrganization] });
        const button = wrapper.get('[data-testid="billing-portal-btn"]');
        await button.trigger('click');
        const switching = router.push('/billing/on2def456/overview');
        await flushPromises();
        expect(cancel).toBeTypeOf('function');
        if (outcome === 'canceled') {
          cancel();
          await switching;
        }
        reply();
        await flushPromises();
        expect(window.location.href).toBe('');
        expect(wrapper.text()).not.toContain('Old workspace error');
        if (outcome !== 'canceled') {
          // No new session while the previous page is still visible mid-switch.
          await button.trigger('click');
          expect(mockCreatePortalSession).toHaveBeenCalledTimes(1);
          cancel();
          await switching;
        }
      }
    );

    it('ignores a late portal error when an unsaved email keeps the owner on Overview', async () => {
      const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false);
      let fail!: () => void;
      mockCreatePortalSession.mockReturnValueOnce(new Promise((_, reject) => {
        fail = () => reject(new Error('Previous request failed'));
      }));
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      wrapper = await mountComponent({ organizations: [ownerOrganization] });
      const button = wrapper.get('[data-testid="billing-portal-btn"]');
      await button.trigger('click');
      await wrapper.get('[data-testid="billing-email-edit-btn"]').trigger('click');
      const input = wrapper.get<HTMLInputElement>('#billing-email');
      await input.setValue('draft@example.com');
      expect(canSwitch()).toBe(false);
      confirm.mockRestore();

      fail();
      await flushPromises();
      expect(wrapper.text()).not.toContain('Previous request failed');
      expect(input.element.value).toBe('draft@example.com');
      expect(button.attributes('disabled')).toBeUndefined();
    });

    it('keeps a failed billing edit visible when portal navigation is canceled', async () => {
      const portalUrl = 'https://billing.stripe.com/p/session/test_123';
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      mockUpdateOrganization.mockRejectedValueOnce(new Error('Save failed'));
      mockCreatePortalSession.mockResolvedValueOnce({ portal_url: portalUrl });
      wrapper = await mountComponent({ organizations: [ownerOrganization] });
      await wrapper.get('[data-testid="billing-email-edit-btn"]').trigger('click');
      const input = wrapper.get<HTMLInputElement>('#billing-email');
      await input.setValue('draft@example.com');
      await wrapper.get('[data-testid="billing-email-field"] form').trigger('submit');
      await flushPromises();

      // The location stub leaves the editor mounted, as declining the browser prompt does.
      await wrapper.get('[data-testid="billing-portal-btn"]').trigger('click');
      await flushPromises();
      expect(window.location.href).toBe(portalUrl);
      expect(input.element.value).toBe('draft@example.com');
      expect(wrapper.text()).toContain('Save failed');
    });

    it('does not navigate to a portal_url outside the allowlist', async () => {
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      mockCreatePortalSession.mockResolvedValueOnce({
        portal_url: 'https://evil.example.com/p/session/test_123',
      });
      wrapper = await mountComponent({ organizations: [ownerOrganization] });

      await wrapper.find('[data-testid="billing-portal-btn"]').trigger('click');
      await flushPromises();

      expect(window.location.href).toBe('');
      expect(wrapper.text()).toContain('web.billing.portal.open_error');
    });

    it('shows the API error when the portal session cannot be created', async () => {
      mockGetOverview.mockResolvedValueOnce(portalOverview);
      mockCreatePortalSession.mockRejectedValueOnce(new Error('Failed to open billing portal'));
      wrapper = await mountComponent({ organizations: [ownerOrganization] });

      await wrapper.find('[data-testid="billing-portal-btn"]').trigger('click');
      await flushPromises();

      expect(window.location.href).toBe('');
      expect(wrapper.text()).toContain('Failed to open billing portal');
      expect(
        wrapper.find('[data-testid="billing-portal-btn"]').attributes('disabled')
      ).toBeUndefined();
    });
  });
});

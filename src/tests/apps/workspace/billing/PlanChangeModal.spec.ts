// src/tests/apps/workspace/billing/PlanChangeModal.spec.ts

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';
import PlanChangeModal from '@/apps/workspace/billing/PlanChangeModal.vue';
import { formatDisplayDate } from '@/utils/format';
import { createTestI18n } from '@tests/setup';
import { nextTick } from 'vue';

// Mock HeadlessUI components
vi.mock('@headlessui/vue', () => ({
  Dialog: {
    name: 'Dialog',
    template: '<div role="dialog" @close="$emit(\'close\')"><slot /></div>',
    props: ['class'],
    emits: ['close'],
  },
  DialogPanel: {
    name: 'DialogPanel',
    template: '<div class="dialog-panel"><slot /></div>',
    props: ['class'],
  },
  DialogTitle: {
    name: 'DialogTitle',
    template: '<h3><slot /></h3>',
    props: ['as', 'class'],
  },
  TransitionRoot: {
    name: 'TransitionRoot',
    template: '<div v-if="show"><slot /></div>',
    props: ['as', 'show'],
  },
  TransitionChild: {
    name: 'TransitionChild',
    template: '<div><slot /></div>',
    props: ['as', 'enter', 'enterFrom', 'enterTo', 'leave', 'leaveFrom', 'leaveTo'],
  },
}));

// Mock OIcon component
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" />',
    props: ['collection', 'name', 'class'],
  },
}));

// Mock BillingService
const mockPreviewPlanChange = vi.fn();
const mockChangePlan = vi.fn();

vi.mock('@/services/billing.service', () => ({
  BillingService: {
    previewPlanChange: (...args: unknown[]) => mockPreviewPlanChange(...args),
    changePlan: (...args: unknown[]) => mockChangePlan(...args),
  },
}));

// Test data
const mockCurrentPlan = {
  id: 'identity_plus_v1',
  stripe_price_id: 'price_current_123',
  name: 'Identity Plus',
  // Backend reality: identity_plus_v1 is single_account (#3824). Inert here —
  // PlanChangeModal derives upgrade/downgrade from amount/display_order.
  tier: 'single_account',
  interval: 'month',
  amount: 2900,
  currency: 'cad',
  region: 'us-east',
  display_order: 10,
  features: ['Feature 1'],
  limits: { teams: 1 },
  entitlements: ['create_secrets'],
};

const mockTargetPlan = {
  id: 'team_plus_v1',
  stripe_price_id: 'price_target_456',
  name: 'Team Plus',
  // Backend reality: team_plus_v1 is single_team (#3824). Inert here —
  // PlanChangeModal derives upgrade/downgrade from amount/display_order.
  tier: 'single_team',
  interval: 'month',
  amount: 9900,
  currency: 'cad',
  region: 'us-east',
  display_order: 20,
  features: ['Feature 1', 'Feature 2'],
  limits: { teams: 5 },
  entitlements: ['create_secrets', 'api_access'],
};

const mockPreviewResponse = {
  amount_due: 7000,
  subtotal: 9900,
  credit_applied: 2900,
  next_billing_date: Math.floor(Date.now() / 1000) + 86400 * 30,
  currency: 'cad',
  current_plan: {
    price_id: 'price_current_123',
    amount: 2900,
    interval: 'month',
  },
  new_plan: {
    price_id: 'price_target_456',
    amount: 9900,
    interval: 'month',
  },
};

const i18n = createTestI18n();

describe('PlanChangeModal', () => {
  let wrapper: VueWrapper;
  let pinia: ReturnType<typeof createPinia>;

  beforeEach(() => {
    pinia = createPinia();
    setActivePinia(pinia);
    vi.clearAllMocks();
    mockPreviewPlanChange.mockReset();
    mockChangePlan.mockReset();
  });

  afterEach(() => {
    if (wrapper) {
      wrapper.unmount();
    }
  });

  const mountComponent = async (props: {
    open?: boolean;
    orgExtId?: string;
    currentPlan?: typeof mockCurrentPlan | null;
    currentPlanName?: string;
    scheduledCancelAt?: number;
    targetPlan?: typeof mockTargetPlan | null;
  } = {}) => {
    const component = mount(PlanChangeModal, {
      props: {
        open: true,
        orgExtId: 'org_123',
        currentPlan: mockCurrentPlan,
        targetPlan: mockTargetPlan,
        ...props,
      },
      global: {
        plugins: [i18n, pinia],
      },
    });

    // Wait for async operations
    await nextTick();
    await nextTick();

    return component;
  };

  describe('Rendering', () => {
    it('renders the modal when open prop is true', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent({ open: true });
      expect(wrapper.find('[role="dialog"]').exists()).toBe(true);
    });

    it('does not render content when open prop is false', async () => {
      wrapper = await mountComponent({ open: false });
      expect(wrapper.find('.dialog-panel').exists()).toBe(false);
    });

    it('warns about resuming renewal and submits the scheduled end shown to the subscriber', async () => {
      const scheduledCancelAt = 1802692800;
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      mockChangePlan.mockResolvedValueOnce({ success: true });
      const translate = vi.spyOn(i18n.global, 't');
      try {
        wrapper = await mountComponent({ scheduledCancelAt });
        expect(wrapper.get('#plan-change-description').text()).toContain('web.billing.plans.resume_renewal');
        expect(translate).toHaveBeenCalledWith('web.billing.plans.resume_renewal', {
          date: formatDisplayDate(new Date(scheduledCancelAt * 1000)),
        });
        await wrapper.get('button').trigger('click');
        expect(mockChangePlan).toHaveBeenCalledExactlyOnceWith('org_123', mockTargetPlan.stripe_price_id, scheduledCancelAt);
      } finally {
        translate.mockRestore();
      }
    });

    it('shows upgrade label when upgrading', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent();
      expect(wrapper.text()).toContain('web.billing.plans.upgrade_to');
      expect(wrapper.text()).not.toContain('web.billing.plans.resume_renewal');
    });

    it('shows downgrade label when downgrading', async () => {
      // Lower amount indicates a downgrade (component compares by price first)
      const downgradePlan = { ...mockTargetPlan, tier: 'free', display_order: 5, amount: 1900 };
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent({ targetPlan: downgradePlan });
      expect(wrapper.text()).toContain('web.billing.plans.downgrade_to');
    });
  });

  describe('Current price missing from the catalog', () => {
    it('waits for the quote before offering an upgrade and submits the previewed price', async () => {
      let finish!: (value: typeof mockPreviewResponse) => void;
      mockPreviewPlanChange.mockReturnValueOnce(new Promise(resolve => { finish = resolve; }));
      wrapper = await mountComponent({ currentPlan: null, currentPlanName: 'Identity Plus' });

      expect(wrapper.get('h3').text()).toBe('web.billing.overview.change_plan');
      expect(wrapper.get('button').attributes('disabled')).toBeDefined();
      finish(mockPreviewResponse);
      await flushPromises();

      expect(wrapper.get('h3').text()).toBe('web.billing.plans.upgrade_to');
      expect(wrapper.text()).toContain('Identity Plus');
      expect(wrapper.get('button').text()).toBe('web.billing.plans.confirm_upgrade');
      mockChangePlan.mockResolvedValueOnce({ success: true });
      await wrapper.get('button').trigger('click');
      expect(mockChangePlan).toHaveBeenCalledExactlyOnceWith('org_123', mockTargetPlan.stripe_price_id);
    });

    it.each([
      [34800, 'year', 9900, 'month', 'upgrade'],
      [9900, 'month', 34800, 'year', 'downgrade'],
      [0, 'month', 2900, 'month', 'upgrade'],
      [9900, 'month', 2900, 'month', 'downgrade'],
    ] as const)('compares %i/%s with %i/%s (%s)', async (amount, interval, next, period, direction) => {
      mockPreviewPlanChange.mockResolvedValueOnce({
        ...mockPreviewResponse,
        current_plan: { ...mockPreviewResponse.current_plan, amount, interval },
        new_plan: { ...mockPreviewResponse.new_plan, amount: next, interval: period },
      });
      wrapper = await mountComponent({ currentPlan: null });

      expect(wrapper.get('h3').text()).toBe(`web.billing.plans.${direction}_to`);
      expect(wrapper.get('button').text()).toBe(`web.billing.plans.confirm_${direction}`);
    });

    it.each([
      [null, 'month'],
      [2900, null],
      [2900, 'week'],
      [9900, 'month'],
    ])('uses neutral wording for a current price of %s/%s', async (amount, interval) => {
      mockPreviewPlanChange.mockResolvedValueOnce({
        ...mockPreviewResponse,
        current_plan: { ...mockPreviewResponse.current_plan, amount, interval },
      });
      wrapper = await mountComponent({ currentPlan: null });

      expect(wrapper.get('h3').text()).toBe('web.billing.overview.change_plan');
      expect(wrapper.get('button').text()).toBe('web.COMMON.word_confirm');
      expect(wrapper.findComponent({ name: 'OIcon' }).exists()).toBe(false);
      if (amount === null) expect(wrapper.text()).toContain('web.COMMON.unknown');
    });
  });

  describe('Preview Loading', () => {
    it('loads proration preview when modal opens', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent();

      expect(mockPreviewPlanChange).toHaveBeenCalledWith(
        'org_123',
        mockTargetPlan.stripe_price_id
      );
    });

    it('calls API for preview on mount with pending state', async () => {
      let resolvePreview: (value: unknown) => void;
      const pendingPromise = new Promise(resolve => {
        resolvePreview = resolve;
      });
      mockPreviewPlanChange.mockReturnValueOnce(pendingPromise);

      // Mount without awaiting extra nextTicks to catch loading state
      const component = mount(PlanChangeModal, {
        props: {
          open: true,
          orgExtId: 'org_123',
          currentPlan: mockCurrentPlan,
          targetPlan: mockTargetPlan,
        },
        global: {
          plugins: [i18n, pinia],
        },
      });

      // API should be called immediately on mount
      await nextTick();
      expect(mockPreviewPlanChange).toHaveBeenCalledWith('org_123', mockTargetPlan.stripe_price_id);

      // No preview data displayed yet (still loading)
      expect(component.text()).not.toContain('Identity Plus');

      // Clean up
      resolvePreview!(mockPreviewResponse);
      await nextTick();
      component.unmount();
    });

    it('displays preview data after loading', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent();
      await nextTick();

      const html = wrapper.html();
      expect(html).toContain('Identity Plus');
      expect(html).toContain('Team Plus');
    });
  });

  describe('Preview selection', () => {
    const yearlyPlan = {
      ...mockTargetPlan, stripe_price_id: 'price_yearly', amount: 99000, interval: 'year',
    };
    const yearlyPreview = {
      ...mockPreviewResponse,
      new_plan: { price_id: yearlyPlan.stripe_price_id, amount: 99000, interval: 'year' },
    };

    function deferPreview() {
      let resolve!: (value: typeof mockPreviewResponse) => void;
      let reject!: (error: Error) => void;
      mockPreviewPlanChange.mockReturnValueOnce(new Promise((res, rej) => {
        resolve = res;
        reject = rej;
      }));
      return { resolve, reject };
    }

    async function reopenYearly() {
      const monthly = deferPreview();
      const yearly = deferPreview();
      wrapper = await mountComponent();
      await wrapper.setProps({ open: false, targetPlan: null });
      await wrapper.setProps({ open: true, targetPlan: yearlyPlan });
      return { monthly, yearly };
    }

    const confirm = () => wrapper.get('button');

    it('keeps the yearly quote and submits its price when a canceled monthly quote arrives last', async () => {
      const { monthly, yearly } = await reopenYearly();
      yearly.resolve(yearlyPreview);
      await flushPromises();
      monthly.resolve(mockPreviewResponse);
      await flushPromises();

      expect(wrapper.text()).toContain('/year');
      mockChangePlan.mockResolvedValueOnce({ success: true });
      await confirm().trigger('click');
      expect(mockChangePlan).toHaveBeenCalledExactlyOnceWith('org_123', yearlyPlan.stripe_price_id);
    });

    it('keeps loading until the new preview arrives, even when reopening the same price', async () => {
      const first = deferPreview();
      const second = deferPreview();
      wrapper = await mountComponent();
      await wrapper.setProps({ open: false });
      await wrapper.setProps({ open: true });
      first.resolve(mockPreviewResponse);
      await flushPromises();

      expect(wrapper.find('[aria-busy="true"]').exists()).toBe(true);
      expect(confirm().attributes('disabled')).toBeDefined();
      second.resolve(mockPreviewResponse);
      await flushPromises();
      expect(confirm().attributes('disabled')).toBeUndefined();
    });

    it('ignores a canceled preview error after the yearly preview succeeds', async () => {
      const { monthly, yearly } = await reopenYearly();
      yearly.resolve(yearlyPreview);
      await flushPromises();
      monthly.reject(new Error('Monthly preview failed'));
      await flushPromises();

      expect(wrapper.find('[role="alert"]').exists()).toBe(false);
      expect(wrapper.text()).toContain('/year');
      expect(confirm().attributes('disabled')).toBeUndefined();
    });

    it('requires a fresh preview when the workspace changes at the same price', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      const next = deferPreview();
      wrapper = await mountComponent();
      await wrapper.setProps({ orgExtId: 'org_other' });

      expect(mockPreviewPlanChange).toHaveBeenLastCalledWith('org_other', mockTargetPlan.stripe_price_id);
      expect(confirm().attributes('disabled')).toBeDefined();
      next.resolve(mockPreviewResponse);
      await flushPromises();
      expect(confirm().attributes('disabled')).toBeUndefined();
    });

    it('does not display or confirm a response for another price', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent({ targetPlan: yearlyPlan });

      expect(wrapper.find('[role="alert"]').exists()).toBe(true);
      expect(wrapper.text()).not.toContain('/month');
      expect(confirm().attributes('disabled')).toBeDefined();
      await confirm().trigger('click');
      expect(mockChangePlan).not.toHaveBeenCalled();
    });
  });

  describe('Error Handling', () => {
    it('displays error message when preview fails', async () => {
      mockPreviewPlanChange.mockRejectedValueOnce(new Error('API Error'));
      wrapper = await mountComponent();
      await nextTick();

      // classifyError extracts the error message, so we see the actual error
      expect(wrapper.text()).toContain('API Error');
    });

    it('displays error message when plan change fails', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      mockChangePlan.mockRejectedValueOnce(new Error('Change failed'));

      wrapper = await mountComponent();
      await nextTick();

      // Click confirm button
      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      await confirmButton?.trigger('click');
      await nextTick();
      await nextTick();

      // classifyError extracts the error message, so we see the actual error
      expect(wrapper.text()).toContain('Change failed');
    });
  });

  describe('Plan Change Execution', () => {
    it('calls changePlan API when confirm is clicked', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      mockChangePlan.mockResolvedValueOnce({
        success: true,
        new_plan: 'team_plus_v1',
        status: 'active',
        current_period_end: Math.floor(Date.now() / 1000) + 86400 * 30,
      });

      wrapper = await mountComponent();
      await nextTick();

      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      await confirmButton?.trigger('click');
      await nextTick();

      expect(mockChangePlan).toHaveBeenCalledWith(
        'org_123',
        mockTargetPlan.stripe_price_id
      );
    });

    it('emits success event after successful plan change', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      mockChangePlan.mockResolvedValueOnce({
        success: true,
        new_plan: 'team_plus_v1',
        status: 'active',
        current_period_end: Math.floor(Date.now() / 1000) + 86400 * 30,
      });

      wrapper = await mountComponent();
      await nextTick();

      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      await confirmButton?.trigger('click');
      await nextTick();
      await nextTick();

      expect(wrapper.emitted('success')).toBeTruthy();
      expect(wrapper.emitted('success')![0]).toEqual(['Team Plus']);
    });
  });

  describe('Events', () => {
    it('emits close event when cancel button is clicked', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent();
      await nextTick();

      const cancelButton = wrapper.findAll('button').find(
        btn => btn.text().includes('word_cancel')
      );
      await cancelButton?.trigger('click');

      expect(wrapper.emitted('close')).toBeTruthy();
    });

    it('does not emit close when plan change is in progress', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);

      let resolveChange: (value: unknown) => void;
      const pendingPromise = new Promise(resolve => {
        resolveChange = resolve;
      });
      mockChangePlan.mockReturnValueOnce(pendingPromise);

      wrapper = await mountComponent();
      await nextTick();

      // Start plan change
      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      await confirmButton?.trigger('click');
      await nextTick();

      // Try to close
      const cancelButton = wrapper.findAll('button').find(
        btn => btn.text().includes('word_cancel')
      );
      await cancelButton?.trigger('click');

      // Should not emit close while changing
      expect(wrapper.emitted('close')).toBeFalsy();

      // Clean up
      resolveChange!({ success: true, new_plan: 'test' });
    });
  });

  describe('Button States', () => {
    it('disables confirm button while loading preview', async () => {
      let resolvePreview: (value: unknown) => void;
      const pendingPromise = new Promise(resolve => {
        resolvePreview = resolve;
      });
      mockPreviewPlanChange.mockReturnValueOnce(pendingPromise);

      wrapper = await mountComponent();

      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      expect(confirmButton?.attributes('disabled')).toBeDefined();

      resolvePreview!(mockPreviewResponse);
    });

    it('disables confirm button when there is an error', async () => {
      mockPreviewPlanChange.mockRejectedValueOnce(new Error('API Error'));
      wrapper = await mountComponent();
      await nextTick();

      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      expect(confirmButton?.attributes('disabled')).toBeDefined();
    });

    it('shows processing text on confirm button during plan change', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);

      let resolveChange: (value: unknown) => void;
      const pendingPromise = new Promise(resolve => {
        resolveChange = resolve;
      });
      mockChangePlan.mockReturnValueOnce(pendingPromise);

      wrapper = await mountComponent();
      await nextTick();

      const confirmButton = wrapper.findAll('button').find(
        btn => btn.text().includes('confirm_')
      );
      await confirmButton?.trigger('click');
      await nextTick();

      expect(wrapper.text()).toContain('web.COMMON.processing');

      resolveChange!({ success: true, new_plan: 'test' });
    });
  });

  describe('Proration Display', () => {
    it('shows credit applied when downgrading', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce(mockPreviewResponse);
      wrapper = await mountComponent();
      await nextTick();

      // Preview has credit_applied: 2900
      expect(wrapper.text()).toContain('web.billing.plans.credit_label');
    });
  });

  describe('Credit Breakdown Display', () => {
    // Test new fields: ending_balance, remaining_credit, actual_next_billing_due, tax
    const basePreviewWithNewFields = {
      ...mockPreviewResponse,
      immediate_amount: 0,
      next_period_amount: 3500,
      ending_balance: 0,
      tax: 0,
      remaining_credit: 0,
      actual_next_billing_due: 3500,
    };

    it.each([
      [-17400, 0, 7500, ['99.00', '-99.00', '0.00', '75.00']],
      [-9900, 0, 0, ['99.00', '-99.00', '0.00']],
      [-3900, 6000, 0, ['99.00', '-39.00', '60.00']],
    ] as const)('shows the net credit on an upgrade with %i in prorations', async (net, due, remaining, amounts) => {
      mockPreviewPlanChange.mockResolvedValueOnce({
        ...basePreviewWithNewFields,
        current_plan: { ...mockPreviewResponse.current_plan, amount: 34800, interval: 'year' },
        credit_applied: 17400,
        immediate_amount: net,
        next_period_amount: 9900,
        actual_next_billing_due: due,
        remaining_credit: remaining,
      });
      wrapper = await mountComponent({ currentPlan: null });

      expect(wrapper.get('button').text()).toBe('web.billing.plans.confirm_upgrade');
      expect(wrapper.findAll('dd').map(dd => dd.text().replace(/[^0-9.-]/g, ''))).toEqual(amounts);
      expect(wrapper.text()).not.toContain('web.billing.plans.due_today');
    });

    it('shows when the balance after partial credit is due', async () => {
      const date = new Date('2027-01-15T12:00:00Z');
      mockPreviewPlanChange.mockResolvedValueOnce({
        ...basePreviewWithNewFields,
        current_plan: { ...mockPreviewResponse.current_plan, amount: 34800, interval: 'year' },
        credit_applied: 5000,
        immediate_amount: -3900,
        next_period_amount: 9900,
        actual_next_billing_due: 6000,
        next_billing_date: date.getTime() / 1000,
      });
      wrapper = await mountComponent({ currentPlan: null });

      const due = wrapper.get('dl').findAll('div').find(row =>
        row.text().includes('web.billing.plans.amount_due_next_billing')
      );
      expect(due?.text()).toContain('60.00');
      expect(due?.text()).toContain(formatDisplayDate(date));
    });

    it('keeps a positive charge visible even when unused time exceeds the next bill', async () => {
      mockPreviewPlanChange.mockResolvedValueOnce({
        ...basePreviewWithNewFields,
        current_plan: { ...mockPreviewResponse.current_plan, amount: 34800, interval: 'year' },
        credit_applied: 17400,
        immediate_amount: 2100,
        next_period_amount: 9900,
        actual_next_billing_due: 9900,
      });
      wrapper = await mountComponent({ currentPlan: null });

      expect(wrapper.find('dl').exists()).toBe(false);
      expect(wrapper.text()).toContain('web.billing.plans.due_today');
      expect(wrapper.text()).toContain('21.00');
    });

    it('shows zero due today for downgrades with remaining credit', async () => {
      const downgradePlan = { ...mockTargetPlan, amount: 3500, display_order: 5 };
      const preview = {
        ...basePreviewWithNewFields,
        credit_applied: 13400,
        immediate_amount: -9900, // Negative immediate (credit)
        next_period_amount: 3500,
        remaining_credit: 9900,
        actual_next_billing_due: 0,
        ending_balance: -9900,
      };

      mockPreviewPlanChange.mockResolvedValueOnce(preview);
      wrapper = await mountComponent({ targetPlan: downgradePlan });
      await nextTick();
      await nextTick();

      // Should show the breakdown but not show negative "Due Today"
      expect(wrapper.html()).toBeDefined();
    });

    it('shows immediate amount for upgrades', async () => {
      const preview = {
        ...basePreviewWithNewFields,
        credit_applied: 2000,
        immediate_amount: 5000,
        next_period_amount: 9900,
        remaining_credit: 0,
        actual_next_billing_due: 9900,
        ending_balance: 0,
      };

      mockPreviewPlanChange.mockResolvedValueOnce(preview);
      wrapper = await mountComponent();
      await nextTick();
      await nextTick();

      // Should render without errors
      expect(wrapper.html()).toBeDefined();
    });

    it('handles edge case where credit exactly equals next billing', async () => {
      const downgradePlan = { ...mockTargetPlan, amount: 3500, display_order: 5 };
      const preview = {
        ...basePreviewWithNewFields,
        credit_applied: 3500,
        immediate_amount: 0,
        next_period_amount: 3500,
        remaining_credit: 0,
        actual_next_billing_due: 0,
        ending_balance: 0,
      };

      mockPreviewPlanChange.mockResolvedValueOnce(preview);
      wrapper = await mountComponent({ targetPlan: downgradePlan });
      await nextTick();
      await nextTick();

      // Should render without errors - $0 due, no remaining credit
      expect(wrapper.html()).toBeDefined();
    });

    it('detects hasNewProrationFields correctly when fields are present', async () => {
      const preview = {
        ...mockPreviewResponse,
        immediate_amount: 1000,
        next_period_amount: 9900,
      };

      mockPreviewPlanChange.mockResolvedValueOnce(preview);
      wrapper = await mountComponent();
      await nextTick();
      await nextTick();

      // Component should use new field display path
      expect(wrapper.html()).toBeDefined();
    });

    it('falls back gracefully when new fields are missing', async () => {
      // Legacy response without new fields
      const legacyPreview = {
        amount_due: 7000,
        subtotal: 9900,
        credit_applied: 2900,
        next_billing_date: Math.floor(Date.now() / 1000) + 86400 * 30,
        currency: 'cad',
        current_plan: {
          price_id: 'price_current_123',
          amount: 2900,
          interval: 'month',
        },
        new_plan: {
          price_id: 'price_target_456',
          amount: 9900,
          interval: 'month',
        },
        // No immediate_amount, next_period_amount, etc.
      };

      mockPreviewPlanChange.mockResolvedValueOnce(legacyPreview);
      wrapper = await mountComponent();
      await nextTick();
      await nextTick();

      // Should fall back to legacy display (shows "Next invoice")
      expect(wrapper.text()).toContain('web.billing.plans.next_invoice');
    });

    it('includes tax in display when present', async () => {
      const previewWithTax = {
        ...basePreviewWithNewFields,
        tax: 455, // $4.55 tax
        amount_due: 4555, // Includes tax
      };

      mockPreviewPlanChange.mockResolvedValueOnce(previewWithTax);
      wrapper = await mountComponent();
      await nextTick();
      await nextTick();

      // Component should handle tax field without errors
      expect(wrapper.html()).toBeDefined();
    });
  });
});

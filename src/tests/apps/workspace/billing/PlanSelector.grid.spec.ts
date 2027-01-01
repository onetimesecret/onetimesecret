// src/tests/apps/workspace/billing/PlanSelector.grid.spec.ts

//
// Mounted tests for the authenticated plan-change grid.
//
// Why a separate file from PlanSelector.spec.ts / PlanSelector.currency.spec.ts:
// both of those are pure-logic specs that deliberately never mount the
// component ("to avoid complex Vue/Pinia/i18n setup"). The module mocks needed
// to mount are file-scoped and would apply to every pure-logic test in those
// files. Predicate-level coverage stays there; this file covers only what
// requires a real render.
//
// Context: GET /billing/api/plans used to drop every price-less plan, so
// free_v1 (defined with `prices: []`) never reached the frontend. Now that the
// endpoint emits a synthetic free record, PlanSelector's default
// `freePlanStandalone: false` puts a Free card in the authenticated grid for
// the first time. That is intended — planSelectorLogic has purpose-built
// free-tier branches and PlanSelector.vue:728 has free-specific card ordering —
// so these tests pin the rendered behavior of a surface that was dead code.
//

import { mount, VueWrapper, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createPinia, setActivePinia } from 'pinia';
import { nextTick, ref } from 'vue';
import PendingMigrationBanner from '@/apps/workspace/billing/PendingMigrationBanner.vue';
import PlanSelector from '@/apps/workspace/billing/PlanSelector.vue';
import type PlanCard from '@/shared/components/billing/PlanCard.vue';
import { captureConsole } from '@tests/utils/appLogs';
import { createTestI18n } from '@tests/setup';
import { mockPlans } from '@/tests/fixtures/billing.fixture';
import type { Plan as BillingPlan, SubscriptionStatusResponse } from '@/services/billing.service';

// --- Route: extid is required or onMounted skips the org + subscription load
// entirely, leaving selectedOrg null and every assertion below vacuous.
const routeQuery = vi.hoisted(() => ({ product: '', interval: '' }));
const routeGuards = vi.hoisted(() => ({
  leave: vi.fn<(guard: () => void) => void>(),
  update: vi.fn<(guard: () => void) => void>(),
}));
vi.mock('vue-router', () => ({
  onBeforeRouteLeave: routeGuards.leave,
  onBeforeRouteUpdate: routeGuards.update,
  useRoute: () => ({
    path: '/billing/on1abc123/plans',
    params: { extid: 'on1abc123' },
    query: routeQuery,
  }),
}));

// --- Presentational stubs. PlanCard is deliberately NOT stubbed: its
// data-testid, Current badge and disabled button are what we assert on.
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />', props: ['collection', 'name', 'class'] },
}));
vi.mock('@/shared/components/layout/BillingLayout.vue', () => ({
  default: { name: 'BillingLayout', template: '<div class="billing-layout"><slot /></div>' },
}));
vi.mock('@/shared/components/billing/PlanCardSkeleton.vue', () => ({
  default: { name: 'PlanCardSkeleton', template: '<div class="plan-card-skeleton" />' },
}));
vi.mock('@/shared/components/forms/BasicFormAlerts.vue', () => ({
  default: { name: 'BasicFormAlerts', template: '<div class="form-alerts">{{ error }}</div>', props: ['error'] },
}));

// --- Modals: stubbed so `open` is inspectable as a prop.
vi.mock('@/apps/workspace/billing/PlanChangeModal.vue', () => ({
  default: {
    name: 'PlanChangeModal',
    template: '<div class="plan-change-modal" />',
    props: ['open', 'orgExtId', 'currentPlan', 'currentPlanName', 'targetPlan', 'scheduledCancelAt'],
  },
}));
vi.mock('@/apps/workspace/billing/CancelSubscriptionModal.vue', () => ({
  default: {
    name: 'CancelSubscriptionModal',
    template: '<div class="cancel-subscription-modal" />',
    props: ['open', 'orgExtId', 'planName', 'periodEnd'],
  },
}));
vi.mock('@/apps/workspace/billing/CurrencyMigrationModal.vue', () => ({
  default: {
    name: 'CurrencyMigrationModal',
    template: '<div class="currency-migration-modal" />',
    props: ['open', 'orgExtId', 'conflict'],
  },
}));
// --- Services. extractCurrencyConflict is a NAMED import in PlanSelector.vue,
// and formatCurrency is called unconditionally by PlanCard.
const mockListPlans = vi.fn();
const mockGetSubscriptionStatus = vi.fn();
const mockCreateCheckoutSession = vi.fn();
const mockExtractCurrencyConflict = vi.fn();
const mockReactivateSubscription = vi.fn();
vi.mock('@/services/billing.service', () => ({
  BillingService: {
    listPlans: (...args: unknown[]) => mockListPlans(...args),
    getSubscriptionStatus: (...args: unknown[]) => mockGetSubscriptionStatus(...args),
    createCheckoutSession: (...args: unknown[]) => mockCreateCheckoutSession(...args),
    reactivateSubscription: (...args: unknown[]) => mockReactivateSubscription(...args),
  },
  extractCurrencyConflict: (err: unknown) => mockExtractCurrencyConflict(err),
}));

vi.mock('@/types/billing', () => ({
  formatCurrency: (amount: number, currency = 'cad') => `${currency.toUpperCase()} ${(amount / 100).toFixed(2)}`,
  isLegacyPlan: (planId: string) => planId === 'identity',
  getPlanLabel: (planId: string) => planId,
}));

// PlanCard imports the locale-aware wrapper (#4048); mock it the same way so
// assertions stay locale-independent.
vi.mock('@/utils/format/currency', () => ({
  formatCurrency: (amount: number, currency = 'cad') => `${currency.toUpperCase()} ${(amount / 100).toFixed(2)}`,
  activeIntlLocale: () => undefined,
}));

vi.mock('@/schemas/errors', () => ({
  classifyError: (err: unknown) => err instanceof Error ? err : { message: 'Unknown error' },
}));

vi.mock('@/services/diagnostics.service', () => ({
  captureMessage: vi.fn(),
  isDiagnosticsEnabled: () => false,
}));

// --- Org store
const mockFetchOrganization = vi.fn();
vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => ({
    fetchOrganization: mockFetchOrganization,
  }),
}));

// --- Entitlements. isLoadingDefinitions gates isLoadingContent, which gates the
// ENTIRE render behind PlanCardSkeleton — it must be a resolved ref(false).
const mockInitDefinitions = vi.fn();
const mockIsLoadingDefinitions = ref(false);
const mockDefinitionsError = ref('');
vi.mock('@/shared/composables/useEntitlements', () => ({
  useEntitlements: () => ({
    initDefinitions: mockInitDefinitions,
    isLoadingDefinitions: mockIsLoadingDefinitions,
    definitionsError: mockDefinitionsError,
  }),
}));

// --- Fixtures ---

// The grid as the wire now delivers it: the synthetic free record plus two paid
// monthly plans. mockPlans.free is the fixture pinned to the API contract.
const gridPlans: BillingPlan[] = [
  mockPlans.free,
  mockPlans.single_team, // identity_plus_v1, tier single_account, cad
  mockPlans.multi_team, // team_plus_v1, tier single_team, cad
];

interface MockOrg {
  objid: string;
  extid: string;
  display_name: string;
  planid: string;
  entitlements: string[];
  limits: Record<string, number>;
}

const makeOrg = (planid: string): MockOrg => ({
  objid: 'org_123',
  extid: 'on1abc123',
  display_name: 'Test Organization',
  planid,
  entitlements: [],
  limits: {},
});

const makeSubscription = (
  overrides: Partial<SubscriptionStatusResponse> = {}
): SubscriptionStatusResponse => ({
  has_active_subscription: true,
  current_plan: 'identity_plus_v1',
  current_price_id: 'price_single_monthly',
  subscription_status: 'active',
  current_currency: 'cad',
  cancel_at_period_end: false,
  ...overrides,
});

const freeSubscription: SubscriptionStatusResponse = {
  has_active_subscription: false,
  current_plan: 'free_v1',
};

const migrationSubscription: SubscriptionStatusResponse = {
  ...freeSubscription,
  pending_currency_migration: {
    target_price_id: 'price_yearly',
    target_plan_name: 'Identity Plus',
    target_currency: 'cad',
    target_plan_id: 'identity_plus_v1',
    target_interval: 'year',
    effective_after: 1800000000,
  },
};

const RELOAD = '[aria-describedby="plans-billing-error"]';
const UPGRADE = '[data-testid="plan-select-team_plus_v1"]';
const FREE_CARD = '[data-testid="plan-card-free_v1"]';
const FREE_BUTTON = '[data-testid="plan-select-free_v1"]';
const PAID_CARD = '[data-testid="plan-card-identity_plus_v1"]';
const PAID_BUTTON = '[data-testid="plan-select-identity_plus_v1"]';

let wrapper: VueWrapper;
let pinia: ReturnType<typeof createPinia>;
const i18n = createTestI18n();

beforeEach(() => {
  pinia = createPinia();
  setActivePinia(pinia);
  vi.clearAllMocks();
  mockGetSubscriptionStatus.mockReset();
  mockCreateCheckoutSession.mockReset();
  mockReactivateSubscription.mockReset().mockResolvedValue({ success: true, status: 'active' });
  routeQuery.product = '';
  routeQuery.interval = '';
  mockIsLoadingDefinitions.value = false;
  mockDefinitionsError.value = '';
  mockInitDefinitions.mockResolvedValue(undefined);
  mockListPlans.mockResolvedValue({ plans: gridPlans });
});

afterEach(() => {
  wrapper?.unmount();
});

const mountComponent = async (options: {
  planid?: string;
  subscription?: SubscriptionStatusResponse;
} = {}) => {
  mockFetchOrganization.mockResolvedValue(makeOrg(options.planid ?? 'identity_plus_v1'));
  mockGetSubscriptionStatus.mockResolvedValue(options.subscription ?? makeSubscription());

  wrapper = mount(PlanSelector, {
    attachTo: document.body,
    global: { plugins: [i18n, pinia] },
  });
  await flushPromises();
  await nextTick();
  return wrapper;
};

describe('PlanSelector — pending checkout', () => {
  it('returns focus to the selected plan after dismissing an unavailable quote', async () => {
    await mountComponent({ planid: 'free_v1', subscription: freeSubscription });
    mockExtractCurrencyConflict.mockReturnValueOnce({
      code: 'currency_conflict',
      details: { current_plan: null, requested_plan: null },
    });
    mockCreateCheckoutSession.mockRejectedValueOnce(new Error('Currency conflict'));
    const trigger = wrapper.get<HTMLButtonElement>(UPGRADE);
    trigger.element.focus();
    await trigger.trigger('click');
    await flushPromises();

    const dialog = wrapper.getComponent({ name: 'CurrencyMigrationModal' });
    expect(dialog.props('open')).toBe(true);
    // Disabling the checkout button while waiting can leave focus on the body.
    trigger.element.blur();
    dialog.vm.$emit('close');
    await nextTick();
    dialog.vm.$emit('afterLeave');
    await nextTick();
    expect(document.activeElement).toBe(trigger.element);
  });

  it.each(['leave', 'update', 'unmount'] as const)(
    'ignores a late checkout after %s, even before a new view finishes loading',
    async (navigation) => {
      await mountComponent({ planid: 'free_v1', subscription: migrationSubscription });
      const originalUrl = window.location.href;
      const checkoutUrl = new URL('#abandoned', originalUrl).href;
      let finish!: () => void;
      mockCreateCheckoutSession.mockReturnValueOnce(new Promise(resolve => {
        finish = () => resolve({ checkout_url: checkoutUrl });
      }));

      try {
        const button = navigation === 'update'
          ? wrapper.getComponent(PendingMigrationBanner).get('button')
          : wrapper.get(PAID_BUTTON);
        await button.trigger('click');
        expect(mockCreateCheckoutSession).toHaveBeenCalledTimes(1);
        if (navigation === 'unmount') {
          wrapper.unmount();
        } else {
          // A lazy destination can leave Plans mounted during navigation.
          for (const [guard] of routeGuards[navigation].mock.calls) guard();
          expect(button.attributes('disabled')).toBeDefined();
        }

        finish();
        await flushPromises();
        expect(window.location.href).toBe(originalUrl);

        if (navigation !== 'unmount') {
          // If navigation was cancelled, an explicit retry still works.
          expect(button.attributes('disabled')).toBeUndefined();
          const retryUrl = new URL('#retry', originalUrl).href;
          mockCreateCheckoutSession.mockResolvedValueOnce({ checkout_url: retryUrl });
          await button.trigger('click');
          await flushPromises();
          expect(window.location.href).toBe(retryUrl);
        }
      } finally {
        window.history.replaceState(null, '', originalUrl);
      }
    }
  );

  it.each(['back', 'timeout'])('keeps the selected checkout through navigation until %s', async (end) => {
    await mountComponent({ planid: 'free_v1', subscription: freeSubscription });
    const originalUrl = window.location.href;
    // A same-document destination leaves the controls in the DOM during the handoff.
    const checkoutUrl = new URL('#checkout', originalUrl).href;
    mockCreateCheckoutSession.mockResolvedValueOnce({ checkout_url: checkoutUrl });
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    try {
      await wrapper.get(PAID_BUTTON).trigger('click');
      await flushPromises();
      expect(window.location.href).toBe(checkoutUrl);
      expect(wrapper.get(UPGRADE).attributes('disabled')).toBeDefined();
      if (end === 'back') {
        window.dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
      } else {
        vi.advanceTimersByTime(15_000);
      }
      await nextTick();
      expect(wrapper.get(UPGRADE).attributes('disabled')).toBeUndefined();
    } finally {
      vi.useRealTimers();
      window.history.replaceState(null, '', originalUrl);
    }
  });

  it.each(['year', 'month'] as const)(
    'keeps the first %s checkout and allows another choice after failure',
    async (interval) => {
      await mountComponent({
        planid: 'free_v1',
        subscription: migrationSubscription,
      });
      const errors = captureConsole('error');
      let fail!: () => void;
      mockCreateCheckoutSession.mockReturnValueOnce(new Promise((_, reject) => {
        fail = () => reject(new Error('Unavailable'));
      }));
      mockCreateCheckoutSession.mockResolvedValue({ checkout_url: '' });

      const migration = wrapper.getComponent(PendingMigrationBanner).get('button');
      const upgrade = wrapper.get(PAID_BUTTON);
      const [first, other] = interval === 'year' ? [migration, upgrade] : [upgrade, migration];

      // A competing click and a repeat can precede Vue's next render.
      await Promise.all([
        first.trigger('click'),
        other.trigger('click'),
        first.trigger('click'),
      ]);
      expect(mockCreateCheckoutSession).toHaveBeenCalledExactlyOnceWith('on1abc123', {
        id: 'identity_plus_v1', interval,
      });
      for (const button of [first, other, wrapper.get(UPGRADE)]) {
        expect(button.attributes('disabled')).toBeDefined();
      }
      expect(first.text()).toBe('web.COMMON.processing');
      expect(other.text()).not.toBe('web.COMMON.processing');
      expect(wrapper.get(UPGRADE).text()).not.toBe('web.COMMON.processing');

      fail();
      await flushPromises();
      expect(errors).toHaveBeenCalledExactlyOnceWith(expect.any(String), new Error('Unavailable'));
      expect(wrapper.get('.form-alerts').text()).toContain('Unavailable');
      expect(first.attributes('disabled')).toBeUndefined();
      expect(other.attributes('disabled')).toBeUndefined();
      await other.trigger('click');
      await flushPromises();
      expect(mockCreateCheckoutSession).toHaveBeenCalledTimes(2);
      expect(mockCreateCheckoutSession).toHaveBeenLastCalledWith('on1abc123', {
        id: 'identity_plus_v1', interval: interval === 'year' ? 'month' : 'year',
      });
      expect(first.attributes('disabled')).toBeUndefined();
      expect(other.attributes('disabled')).toBeUndefined();
    }
  );
});

describe('PlanSelector — subscription lookup', () => {
  it('offers a reload after a failed lookup and recovers the paid plan actions', async () => {
    mockGetSubscriptionStatus.mockRejectedValueOnce(new Error('Unavailable'));
    await mountComponent();

    expect(wrapper.get('[role="alert"]').text()).toBe('web.billing.overview.load_error');
    expect(wrapper.find(UPGRADE).exists()).toBe(false);
    expect(wrapper.text()).not.toContain('web.billing.cancel.link_text');

    const reload = wrapper.get<HTMLButtonElement>(RELOAD);
    reload.element.focus();
    await reload.trigger('click');
    await flushPromises();

    expect(document.activeElement).toBe(wrapper.get('[data-testid="billing-interval-month"]').element);
    expect(mockGetSubscriptionStatus).toHaveBeenCalledTimes(2);
    expect(wrapper.find(RELOAD).exists()).toBe(false);
    expect(wrapper.text()).toContain('web.billing.cancel.link_text');
    await wrapper.get(UPGRADE).trigger('click');
    expect(wrapper.getComponent({ name: 'PlanChangeModal' }).props('open')).toBe(true);
    expect(mockCreateCheckoutSession).not.toHaveBeenCalled();
  });

  it.each([null, {}, { has_active_subscription: 'false' }])(
    'keeps checkout unavailable for an unreadable status %j',
    async (response) => {
      mockGetSubscriptionStatus.mockResolvedValueOnce(response);
      await mountComponent();

      expect(wrapper.find(UPGRADE).exists()).toBe(false);
      expect(wrapper.get(RELOAD).text()).toBe('web.LABELS.reload');
    }
  );

  it('allows checkout after an explicit inactive reply', async () => {
    await mountComponent({ planid: 'free_v1', subscription: freeSubscription });
    mockCreateCheckoutSession.mockResolvedValueOnce({ checkout_url: '' });

    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();

    expect(mockCreateCheckoutSession).toHaveBeenCalledExactlyOnceWith('on1abc123', {
      id: 'identity_plus_v1', interval: 'month',
    });
  });

  it('keeps a failed retry available without starting overlapping reads', async () => {
    mockGetSubscriptionStatus.mockRejectedValueOnce(new Error('Unavailable'));
    await mountComponent();

    mockGetSubscriptionStatus.mockRejectedValueOnce(new Error('Still unavailable'));
    const reload = wrapper.get<HTMLButtonElement>(RELOAD);
    reload.element.focus();
    await Promise.all([reload.trigger('click'), reload.trigger('click')]);
    await flushPromises();
    expect(mockGetSubscriptionStatus).toHaveBeenCalledTimes(2);
    expect(document.activeElement).toBe(wrapper.get(RELOAD).element);
    expect(wrapper.get(RELOAD).attributes('aria-disabled')).toBe('false');
    expect(wrapper.find(UPGRADE).exists()).toBe(false);
  });

  it('keeps reactivation success and drops the stale cancellation when refresh fails', async () => {
    await mountComponent({
      subscription: makeSubscription({ cancel_at_period_end: true, cancel_at: 1820000000 }),
    });
    expect(wrapper.text()).toContain('web.billing.cancel.scheduled_title');
    mockGetSubscriptionStatus.mockRejectedValueOnce(new Error('Unavailable'));

    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();

    expect(wrapper.text()).toContain('web.billing.cancel.reactivate_success');
    expect(wrapper.text()).not.toContain('web.billing.cancel.scheduled_title');
    expect(wrapper.find(PAID_BUTTON).exists()).toBe(false);
    mockGetSubscriptionStatus.mockResolvedValue(makeSubscription());
    await wrapper.get(RELOAD).trigger('click');
    await flushPromises();

    expect(wrapper.get(PAID_BUTTON).text()).toBe('web.billing.plans.current');
    expect(mockReactivateSubscription).toHaveBeenCalledTimes(1);
  });
});

describe('PlanSelector — interrupted reactivation', () => {
  const scheduled = makeSubscription({ cancel_at_period_end: true, cancel_at: 1900000000 });

  beforeEach(async () => {
    await mountComponent({ subscription: scheduled });
    mockReactivateSubscription.mockRejectedValueOnce(new Error('Network Error'));
  });

  it('checks the subscription once after a lost reply from the banner', async () => {
    mockGetSubscriptionStatus.mockResolvedValueOnce(makeSubscription());
    const banner = wrapper.findAll('button').find(btn => btn.text() === 'web.billing.cancel.reactivate_button');
    expect(banner).toBeDefined();
    await banner!.trigger('click');
    await flushPromises();

    expect(mockGetSubscriptionStatus).toHaveBeenCalledTimes(2);
    expect(mockGetSubscriptionStatus).toHaveBeenLastCalledWith('on1abc123');
    expect(mockReactivateSubscription).toHaveBeenCalledExactlyOnceWith('on1abc123');
    expect(wrapper.text()).not.toContain('web.billing.cancel.scheduled_title');
    expect(wrapper.get(PAID_BUTTON).text()).toBe('web.billing.plans.current');
    expect(wrapper.text()).toContain('web.billing.cancel.link_text');
    expect(wrapper.get('[role="status"]').text()).toBe('web.billing.cancel.no_longer_scheduled');
    expect(wrapper.find('.form-alerts').exists()).toBe(false);
  });

  it('keeps the owner requirement after a member receives a 403', async () => {
    const denied = Object.assign(new Error('Owner access required'), { code: 403 });
    mockReactivateSubscription.mockReset().mockRejectedValueOnce(denied);
    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();

    expect(wrapper.get('.form-alerts').text()).toBe('Owner access required');
    expect(wrapper.text()).toContain('web.billing.cancel.scheduled_title');
    expect(mockReactivateSubscription).toHaveBeenCalledTimes(1);
  });

  it('waits for consistent status when the workspace still reports a canceled subscription as active', async () => {
    mockGetSubscriptionStatus.mockResolvedValueOnce(makeSubscription({
      subscription_status: 'canceled', cancel_at: null,
    }));
    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();

    expect(wrapper.get('#plans-billing-error').text()).toBe('web.billing.cancel.reactivate_unconfirmed');
    expect(wrapper.find('[role="status"]').exists()).toBe(false);
    expect(wrapper.text()).not.toContain('web.billing.cancel.link_text');
    mockGetSubscriptionStatus.mockResolvedValueOnce(freeSubscription);
    await wrapper.get(RELOAD).trigger('click');
    await flushPromises();
    expect(wrapper.get('.form-alerts').text()).toBe('web.billing.cancel.no_active_subscription');
    expect(mockReactivateSubscription).toHaveBeenCalledTimes(1);
  });

  it('does not report reactivation when the subscription is no longer active', async () => {
    mockGetSubscriptionStatus.mockResolvedValueOnce(freeSubscription);
    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();

    expect(wrapper.find('[role="status"]').exists()).toBe(false);
    expect(wrapper.get('.form-alerts').text()).toBe('web.billing.cancel.no_active_subscription');
    expect(wrapper.text()).not.toContain('web.billing.cancel.scheduled_title');
    expect(mockReactivateSubscription).toHaveBeenCalledTimes(1);
  });

  it('checks an unreadable reply before announcing success', async () => {
    mockReactivateSubscription.mockReset().mockResolvedValueOnce({});
    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();

    expect(wrapper.find('[role="status"]').exists()).toBe(false);
    expect(wrapper.get('.form-alerts').text()).toBe('web.billing.cancel.reactivate_error');
    expect(wrapper.text()).toContain('web.billing.cancel.scheduled_title');
  });

  it('allows a deliberate retry only after confirming the cancellation is still scheduled', async () => {
    let finish!: () => void;
    mockGetSubscriptionStatus.mockReturnValueOnce(new Promise(resolve => {
      finish = () => resolve(scheduled);
    }));
    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();
    expect(wrapper.find(PAID_BUTTON).exists()).toBe(false);
    expect(wrapper.text()).not.toContain('web.billing.cancel.scheduled_title');

    finish();
    await flushPromises();
    expect(wrapper.text()).toContain('web.billing.cancel.scheduled_title');
    expect(wrapper.get('.form-alerts').text()).toBe('web.billing.cancel.reactivate_error');
    expect(mockReactivateSubscription).toHaveBeenCalledTimes(1);

    mockGetSubscriptionStatus.mockResolvedValueOnce(makeSubscription());
    await wrapper.get(PAID_BUTTON).trigger('click');
    await flushPromises();
    expect(mockReactivateSubscription).toHaveBeenCalledTimes(2);
    expect(wrapper.get('[role="status"]').text()).toBe('web.billing.cancel.reactivate_success');
    expect(wrapper.find('.form-alerts').exists()).toBe(false);
  });

  it.each(['unavailable', 'missing cancellation flag', 'conflicting date'])(
    'offers a read-only reload when the check fails (%s)',
    async (reason) => {
      if (reason === 'unavailable') mockGetSubscriptionStatus.mockRejectedValueOnce(new Error('Offline'));
      else mockGetSubscriptionStatus.mockResolvedValueOnce(makeSubscription(
        reason === 'conflicting date' ? { cancel_at: 1900000000 } : { cancel_at_period_end: undefined }
      ));
      await wrapper.get(PAID_BUTTON).trigger('click');
      await flushPromises();

      expect(wrapper.get('#plans-billing-error').text()).toBe('web.billing.cancel.reactivate_unconfirmed');
      expect(wrapper.find(PAID_BUTTON).exists()).toBe(false);
      expect(wrapper.text()).not.toContain('web.billing.cancel.scheduled_title');
      expect(wrapper.find('[role="status"]').exists()).toBe(false);
      mockGetSubscriptionStatus.mockResolvedValueOnce(makeSubscription());
      await wrapper.get(RELOAD).trigger('click');
      await flushPromises();
      expect(wrapper.find(RELOAD).exists()).toBe(false);
      expect(wrapper.get(PAID_BUTTON).text()).toBe('web.billing.plans.current');
      expect(wrapper.get('[role="status"]').text()).toBe('web.billing.cancel.no_longer_scheduled');
      expect(mockGetSubscriptionStatus).toHaveBeenCalledTimes(3);
      expect(mockReactivateSubscription).toHaveBeenCalledTimes(1);
    }
  );
});

describe('PlanSelector — authenticated grid', () => {
  // ============================================================
  // Rendering
  // ============================================================
  describe('rendering', () => {
    it('renders exactly one Free card in the grid (default freePlanStandalone: false)', async () => {
      await mountComponent();

      expect(wrapper.findAll(FREE_CARD)).toHaveLength(1);
      // The standalone banner branch must NOT be taken. Note it is a v-else-if
      // in the same chain as the grid, so if it ever fired the grid would
      // vanish — asserting the paid cards are present covers both.
      expect(wrapper.find(PAID_CARD).exists()).toBe(true);
      expect(wrapper.text()).not.toContain('web.pricing.free_tier_description');
    });

    it('keeps the Free card out of the interval filter (renders in the yearly view too)', async () => {
      await mountComponent();

      await wrapper.find('[data-testid="billing-interval-year"]').trigger('click');
      await nextTick();

      // Paid monthly cards drop out; the single free record stays, once.
      expect(wrapper.findAll(FREE_CARD)).toHaveLength(1);
      expect(wrapper.find(PAID_CARD).exists()).toBe(false);
    });
  });

  // ============================================================
  // Button state
  // ============================================================
  describe('button state', () => {
    it('disables the Free card for a customer with no active subscription', async () => {
      await mountComponent({ planid: 'free_v1', subscription: freeSubscription });

      const button = wrapper.find(FREE_BUTTON);
      expect(button.exists()).toBe(true);
      expect(button.attributes('disabled')).toBeDefined();
    });

    it('enables the Free card and labels it "cancel to downgrade" for an active subscriber', async () => {
      await mountComponent({ planid: 'identity_plus_v1', subscription: makeSubscription() });

      const button = wrapper.find(FREE_BUTTON);
      expect(button.attributes('disabled')).toBeUndefined();
      // canDowngrade resolves only because the org's planid is present in the
      // plans list (identity_plus_v1 → single_account, rank 1 > free rank 0).
      expect(button.text()).toBe('web.billing.plans.cancel_to_downgrade');
    });

    it('opens the cancel modal when an active subscriber clicks the Free card', async () => {
      await mountComponent({ planid: 'identity_plus_v1', subscription: makeSubscription() });

      const modal = wrapper.findComponent({ name: 'CancelSubscriptionModal' });
      expect(modal.props('open')).toBe(false);

      await wrapper.find(FREE_BUTTON).trigger('click');
      await nextTick();

      expect(modal.props('open')).toBe(true);
    });
  });

  // ============================================================
  // Current badge
  // ============================================================
  describe('current badge', () => {
    it('lands the Current badge on the Free card when org.planid is free_v1', async () => {
      await mountComponent({ planid: 'free_v1', subscription: freeSubscription });

      expect(wrapper.find(FREE_CARD).text()).toContain('web.billing.plans.current_badge');
      expect(wrapper.find(PAID_CARD).text()).not.toContain('web.billing.plans.current_badge');
    });

    it('does not badge the Free card for a paid subscriber', async () => {
      await mountComponent({ planid: 'identity_plus_v1', subscription: makeSubscription() });

      expect(wrapper.find(FREE_CARD).text()).not.toContain('web.billing.plans.current_badge');
      expect(wrapper.find(PAID_CARD).text()).toContain('web.billing.plans.current_badge');
    });
  });

  describe('monthly and yearly prices for the same paid plan', () => {
    const monthly = mockPlans.single_team;
    const yearly = {
      ...monthly,
      interval: 'year',
      stripe_price_id: 'price_single_yearly',
      amount: 29000,
    };

    beforeEach(() => {
      mockListPlans.mockResolvedValue({ plans: [...gridPlans, yearly] });
    });

    it('opens on the subscribed yearly price and refreshes it after reactivation', async () => {
      const subscription = makeSubscription({
        current_price_id: yearly.stripe_price_id,
        cancel_at_period_end: true,
      });
      await mountComponent({ subscription });

      const year = wrapper.get('[data-testid="billing-interval-year"]');
      expect(year.attributes('aria-pressed')).toBe('true');
      expect(wrapper.get(PAID_CARD).text()).toContain('CAD 290.00');
      expect(wrapper.get(PAID_CARD).text()).toContain('web.billing.plans.current_badge');
      expect(wrapper.get(PAID_BUTTON).text()).toBe('web.billing.plans.reactivate');

      mockGetSubscriptionStatus.mockResolvedValue({ ...subscription, cancel_at_period_end: false });
      await wrapper.get(PAID_BUTTON).trigger('click');
      await flushPromises();

      expect(mockReactivateSubscription).toHaveBeenCalledExactlyOnceWith('on1abc123');
      expect(wrapper.get(PAID_BUTTON).text()).toBe('web.billing.plans.current');
      expect(wrapper.get(PAID_BUTTON).attributes('disabled')).toBeDefined();
    });

    it.each([true, false])(
      'shows the subscribed price for comparison only (cancel scheduled: %s)',
      async (cancelScheduled) => {
        await mountComponent({
          subscription: makeSubscription({ cancel_at_period_end: cancelScheduled }),
        });
        await wrapper.get('[data-testid="billing-interval-year"]').trigger('click');

        expect(wrapper.get(PAID_CARD).text()).not.toContain('web.billing.plans.current_badge');
        expect(wrapper.get(PAID_CARD).text()).toContain('CAD 290.00');
        expect(wrapper.get(PAID_CARD).text()).toContain('web.billing.plans.current_plan_label');
        expect(wrapper.get(PAID_CARD).text()).toContain('CAD 29.00web.billing.plans.per_month');
        expect(wrapper.find(PAID_BUTTON).exists()).toBe(false);

        // Even a select event from the card must not start a billing operation.
        wrapper.getComponent<typeof PlanCard>(PAID_CARD).vm.$emit('select', yearly);
        await nextTick();
        expect(wrapper.getComponent({ name: 'PlanChangeModal' }).props('open')).toBe(false);
        expect(mockReactivateSubscription).not.toHaveBeenCalled();
        expect(mockCreateCheckoutSession).not.toHaveBeenCalled();
      }
    );

    it('respects a monthly pricing link for a yearly subscriber', async () => {
      routeQuery.product = monthly.id;
      routeQuery.interval = 'month';
      await mountComponent({
        subscription: makeSubscription({ current_price_id: yearly.stripe_price_id }),
      });

      expect(wrapper.get(PAID_CARD).text()).toContain('CAD 29.00');
      expect(wrapper.get(PAID_CARD).text()).toContain('CAD 290.00web.billing.plans.per_year');
      expect(wrapper.find(PAID_BUTTON).exists()).toBe(false);
    });

    it.each([
      [true, 1802692800, 1802692800],
      [true, null, 1802779200],
      [false, null, undefined],
    ] as const)('passes the scheduled end to the switch dialog (scheduled %s, date %s)', async (scheduled, date, expected) => {
      await mountComponent({
        subscription: makeSubscription({ cancel_at_period_end: scheduled, cancel_at: date, current_period_end: 1802779200 }),
      });
      await wrapper.get(UPGRADE).trigger('click');

      expect(wrapper.getComponent({ name: 'PlanChangeModal' }).props('scheduledCancelAt')).toBe(expected);
    });

    it('still previews a different paid plan at the chosen interval', async () => {
      await mountComponent();
      await wrapper.get('[data-testid="plan-select-team_plus_v1"]').trigger('click');

      const modal = wrapper.getComponent({ name: 'PlanChangeModal' });
      expect(modal.props('open')).toBe(true);
      expect(modal.props('currentPlan')).toEqual(monthly);
      expect(modal.props('targetPlan')).toEqual(mockPlans.multi_team);
    });

    it('keeps an interval without a price id out of reactivation and plan changes', async () => {
      mockListPlans.mockResolvedValue({
        plans: [...gridPlans, { ...yearly, stripe_price_id: null }],
      });
      await mountComponent({ subscription: makeSubscription({ cancel_at_period_end: true }) });
      await wrapper.get('[data-testid="billing-interval-year"]').trigger('click');

      expect(wrapper.get(PAID_CARD).text()).not.toContain('web.billing.plans.current_badge');
      expect(wrapper.find(PAID_BUTTON).exists()).toBe(false);
    });

    it('passes the plan name without substituting a replacement price for a retired one', async () => {
      await mountComponent({ subscription: makeSubscription({ current_price_id: 'price_retired' }) });
      expect(wrapper.get(UPGRADE).text()).toContain('web.billing.plans.upgrade');
      await wrapper.get(UPGRADE).trigger('click');

      const modal = wrapper.getComponent({ name: 'PlanChangeModal' });
      expect(modal.props('currentPlan')).toBeNull();
      expect(modal.props('currentPlanName')).toBe('Identity Plus');
    });

    it('does not mark a replacement price as current when the old price is absent', async () => {
      await mountComponent({
        subscription: makeSubscription({
          current_price_id: 'price_retired',
          cancel_at_period_end: true,
        }),
      });

      expect(wrapper.get(PAID_CARD).text()).not.toContain('web.billing.plans.current_badge');
      expect(wrapper.get(PAID_BUTTON).attributes('disabled')).toBeDefined();
    });
  });

  // ============================================================
  // Currency regression
  // ============================================================
  describe('subscriber on a non-default currency', () => {
    // The synthetic free record carries the deployment default currency ('cad'
    // in these fixtures). A subscriber whose subscription currency differs is a
    // real state — see the pending-currency-migration flow. Before the free-tier
    // exemption in isPlanCurrencyMismatch, isPlanButtonDisabled (which ORs the
    // currency predicate in with no free-tier ordering protection) rendered the
    // Free card permanently disabled with a misleading "region mismatch"
    // reason, making downgrade-to-free unreachable from the grid.
    const eurSubscriber = () => makeSubscription({ current_currency: 'eur' });

    it('leaves the Free card actionable and free of a region-mismatch reason', async () => {
      await mountComponent({ planid: 'identity_plus_v1', subscription: eurSubscriber() });

      const card = wrapper.find(FREE_CARD);
      expect(wrapper.find(FREE_BUTTON).attributes('disabled')).toBeUndefined();
      expect(card.text()).not.toContain('web.billing.plan_unavailable_region_mismatch');
      expect(wrapper.find(FREE_BUTTON).text()).toBe('web.billing.plans.cancel_to_downgrade');
    });

    it('still opens the cancel modal on click', async () => {
      await mountComponent({ planid: 'identity_plus_v1', subscription: eurSubscriber() });

      await wrapper.find(FREE_BUTTON).trigger('click');
      await nextTick();

      expect(wrapper.findComponent({ name: 'CancelSubscriptionModal' }).props('open')).toBe(true);
    });

    it('still blocks PAID cards with the region-mismatch reason (exemption is tier-scoped)', async () => {
      // Control: the exemption must not disarm the currency guard generally.
      // team_plus_v1 is a different plan than the org's, priced in cad.
      await mountComponent({ planid: 'identity_plus_v1', subscription: eurSubscriber() });

      const paidButton = wrapper.find('[data-testid="plan-select-team_plus_v1"]');
      expect(paidButton.attributes('disabled')).toBeDefined();
      expect(wrapper.find('[data-testid="plan-card-team_plus_v1"]').text()).toContain(
        'web.billing.plan_unavailable_region_mismatch'
      );
      // The org's own card is disabled for being current, not for currency.
      expect(wrapper.find(PAID_BUTTON).attributes('disabled')).toBeDefined();
    });
  });
});

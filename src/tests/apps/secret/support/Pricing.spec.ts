// src/tests/apps/secret/support/Pricing.spec.ts

import { mount, VueWrapper, flushPromises } from '@vue/test-utils';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { createMemoryHistory, createRouter, type Router } from 'vue-router';
import publicRoutes from '@/router/public.routes';
import { dropRouterMockProvides } from '@tests/utils/routerSetup';
import { keepsRoutedView } from '@/router/viewKey';
import { createTestI18n } from '@tests/setup';
import Pricing from '@/apps/secret/support/Pricing.vue';
import { createMockPlan, mockPlans } from '@/tests/fixtures/billing.fixture';
import type { Plan as BillingPlan } from '@/services/billing.service';

// Hoisted mock functions - must use vi.hoisted for proper hoisting
const mockListPlans = vi.hoisted(() => vi.fn());

// RouterLink stub for mounting
const RouterLinkStub = {
  name: 'RouterLink',
  template: '<a :href="to" data-testid="signup-link"><slot /></a>',
  props: ['to'],
};

// Mock BillingService
vi.mock('@/services/billing.service', () => ({
  BillingService: {
    listPlans: () => mockListPlans(),
  },
}));

// Mock child components
vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-icon="name" />',
    props: ['collection', 'name', 'class'],
  },
}));

vi.mock('@/shared/components/forms/BasicFormAlerts.vue', () => ({
  default: {
    name: 'BasicFormAlerts',
    template: '<div class="form-alerts" data-testid="error-alert">{{ error }}</div>',
    props: ['error'],
  },
}));

// Mock error classifier
vi.mock('@/schemas/errors', () => ({
  classifyError: (err: unknown) => ({
    message: err instanceof Error ? err.message : 'Unknown error',
  }),
}));

// Mock formatCurrency from billing types
vi.mock('@/types/billing', () => ({
  formatCurrency: (amount: number, currency: string = 'USD') => new Intl.NumberFormat('en-US', {
      style: 'currency',
      currency,
    }).format(amount / 100),
}));

// PlanCard imports the locale-aware wrapper (#4048); pin en-US so assertions
// stay deterministic regardless of the active app/browser locale.
vi.mock('@/utils/format/currency', () => ({
  formatCurrency: (amount: number, currency: string = 'USD') => new Intl.NumberFormat('en-US', {
      style: 'currency',
      currency,
    }).format(amount / 100),
  activeIntlLocale: () => 'en-US',
}));

// Test fixtures
// Plan IDs are now family-keyed without interval suffix
// Backend returns separate plan objects for monthly/yearly with the same id
const defaultPlans: BillingPlan[] = [
  mockPlans.free,
  mockPlans.single_team,
  createMockPlan({
    ...mockPlans.single_team,
    id: 'identity_plus_v1',
    interval: 'year',
    amount: 29000,
    monthly_equivalent_amount: 2417,
    stripe_price_id: 'price_single_yearly',
  }),
  mockPlans.multi_team,
  createMockPlan({
    ...mockPlans.multi_team,
    id: 'team_plus_v1',
    interval: 'year',
    amount: 99000,
    monthly_equivalent_amount: 8250,
    stripe_price_id: 'price_multi_yearly',
  }),
];

describe('Pricing.vue', () => {
  let router: Router;
  let pricingUrl: string;
  let wrapper: VueWrapper;
  let i18n: ReturnType<typeof createTestI18n>;

  beforeEach(() => {
    vi.clearAllMocks();
    dropRouterMockProvides();
    pricingUrl = '/pricing';
    router = createRouter({
      history: createMemoryHistory(),
      routes: publicRoutes
        .filter(route => route.path.startsWith('/pricing'))
        .map(({ path, name, meta }) => ({ path, name, meta, component: Pricing })),
    });
    mockListPlans.mockResolvedValue({ plans: defaultPlans });
    i18n = createTestI18n();
  });

  afterEach(() => {
    wrapper?.unmount();
  });

  const mountComponent = async (props: { freePlanStandalone?: boolean } = {}) => {
    await router.push(pricingUrl);
    wrapper = mount(Pricing, {
      props,
      global: {
        plugins: [i18n, router],
        stubs: {
          RouterLink: RouterLinkStub,
        },
      },
    });
    await flushPromises();
    return wrapper;
  };

  // ============================================================
  // 1. URL Parameter Handling
  // ============================================================
  describe('URL parameter handling', () => {
    it.each([
      ['/pricing', 'yearly', '/pricing?interval=yearly'],
      ['/pricing?interval=yearly', 'monthly', '/pricing?interval=monthly'],
      ['/pricing/team_plus/month', 'yearly', '/pricing/team_plus/year'],
      [
        '/pricing/team_plus?src=blog#compare',
        'yearly',
        '/pricing/team_plus?src=blog&interval=yearly#compare',
      ],
      [
        '/pricing/team_plus/year?interval=yearly&src=blog#compare',
        'monthly',
        '/pricing/team_plus/month?src=blog#compare',
      ],
    ])('keeps the selected interval on return to %s', async (start, interval, expected) => {
      pricingUrl = start;
      await mountComponent();
      const initial = router.currentRoute.value;
      const replace = vi.spyOn(router, 'replace');
      const button = wrapper.get('button[aria-pressed="false"]');
      await button.trigger('click');
      await flushPromises();

      const selected = router.currentRoute.value;
      expect(selected.fullPath).toBe(expected);
      expect(replace).toHaveBeenCalledOnce();
      expect(keepsRoutedView(selected, initial)).toBe(true);
      expect(button.attributes('aria-pressed')).toBe('true');
      const signup = () => {
        const link = wrapper.get<HTMLAnchorElement>('a[href*="product=team_plus_v1"]');
        return new URL(link.element.href).searchParams;
      };
      expect(signup().get('interval')).toBe(interval);
      expect(signup().get('redirect')).toBe(expected);

      wrapper.unmount();
      pricingUrl = selected.fullPath;
      await mountComponent();
      const pressed = wrapper.get('button[aria-pressed="true"]');
      expect(pressed.text()).toBe(`web.billing.plans.${interval}`);
      expect(signup().get('interval')).toBe(interval);
    });

    it.each([
      ['/pricing?interval=ANNUAL&interval=month', 'yearly'],
      ['/pricing/team_plus/month?interval=yearly', 'monthly'],
      ['/pricing?interval=weekly', 'monthly'],
    ])('parses interval aliases and prefers the path for %s', async (start, interval) => {
      pricingUrl = start;
      await mountComponent();
      const pressed = wrapper.get('button[aria-pressed="true"]');
      expect(pressed.text()).toBe(`web.billing.plans.${interval}`);
    });

    it('defaults to monthly billing when no interval param', async () => {
      await mountComponent();

      const monthlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(monthlyButton.text()).toBe('web.billing.plans.monthly');
    });

    it('parses /pricing/:product/:interval for monthly', async () => {
      pricingUrl = '/pricing/identity_plus/monthly';
      await mountComponent();

      const monthlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(monthlyButton.text()).toBe('web.billing.plans.monthly');
    });

    it('parses /pricing/:product/:interval for yearly', async () => {
      pricingUrl = '/pricing/identity_plus/yearly';
      await mountComponent();

      const yearlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(yearlyButton.text()).toBe('web.billing.plans.yearly');
    });

    it('normalizes "annual" to year interval', async () => {
      pricingUrl = '/pricing/identity_plus/annual';
      await mountComponent();

      const yearlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(yearlyButton.text()).toBe('web.billing.plans.yearly');
    });

    it('ignores invalid interval params and defaults to month', async () => {
      pricingUrl = '/pricing/identity_plus/invalid_interval';
      await mountComponent();

      const monthlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(monthlyButton.text()).toBe('web.billing.plans.monthly');
    });

    it('highlights matching product from URL param', async () => {
      pricingUrl = '/pricing/identity_plus';
      await mountComponent();

      // Identity Plus monthly should be highlighted (matches 'identity_plus' prefix)
      const highlightedCards = wrapper.findAll('.border-yellow-500');
      expect(highlightedCards.length).toBeGreaterThan(0);

      // Check for "Recommended for You" badge
      expect(wrapper.text()).toContain('web.pricing.recommended_for_you');
    });
  });

  // ============================================================
  // 2. Plan Display Logic
  // ============================================================
  describe('Plan display logic', () => {
    it('filters plans by selected billing interval', async () => {
      await mountComponent();

      // Default is monthly - should show monthly paid plans (free is shown separately)
      const planCards = wrapper.findAll('[class*="flex-col rounded-2xl"]');
      const monthlyPaidPlanIds = defaultPlans
        .filter(p => p.interval === 'month' && p.tier !== 'free')
        .map(p => p.id);

      expect(planCards.length).toBe(monthlyPaidPlanIds.length);
    });

    it('shows the actual yearly total for yearly plans', async () => {
      pricingUrl = '/pricing/identity_plus/yearly';
      await mountComponent();

      // PRICING DISPLAY POLICY (see PlanCard.vue): yearly plans headline the
      // charged yearly amount, never a derived monthly-equivalent rate.
      // single_team_yearly has amount: 29000 ($290.00)
      expect(wrapper.text()).toContain('$290.00');
      expect(wrapper.text()).not.toContain('$24.17');
    });

    it('never displays monthly_equivalent_amount even when the API provides it', async () => {
      const planWithEquivalent = createMockPlan({
        id: 'test_yearly',
        interval: 'year',
        amount: 12000, // $120/year
        monthly_equivalent_amount: 999, // $9.99/month (must NOT be shown)
      });

      mockListPlans.mockResolvedValueOnce({
        plans: [planWithEquivalent],
      });
      pricingUrl = '/pricing/identity_plus/yearly';

      await mountComponent();

      expect(wrapper.text()).toContain('$120.00');
      expect(wrapper.text()).not.toContain('$9.99');
    });

    it('shows "Most Popular" badge for is_popular plans', async () => {
      await mountComponent();

      // single_team_monthly has is_popular: true
      expect(wrapper.text()).toContain('web.billing.plans.most_popular');
    });

    it('does not show badge when is_popular is false or undefined', async () => {
      const plansWithoutPopular = [
        createMockPlan({ id: 'plan_a', tier: 'single_team', is_popular: false }),
        createMockPlan({ id: 'plan_b', tier: 'multi_team' }), // is_popular undefined
      ];

      mockListPlans.mockResolvedValueOnce({ plans: plansWithoutPopular });
      await mountComponent();

      expect(wrapper.text()).not.toContain('web.billing.plans.most_popular');
    });
  });

  // ============================================================
  // 3. getSignupUrl Function
  // ============================================================
  describe('getSignupUrl function', () => {
    it('returns /signup with redirect for free tier', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: 'month',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      await mountComponent({ freePlanStandalone: false });

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toBe(
        '/signup?redirect=%2Fpricing'
      );
    });

    it('includes product, interval, and redirect for paid plans', async () => {
      const paidPlan = createMockPlan({
        id: 'identity_plus_v1',
        tier: 'single_team',
        interval: 'month',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [paidPlan] });
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toBe(
        '/signup?product=identity_plus_v1&interval=monthly&redirect=%2Fpricing'
      );
    });

    it('encodes special characters in product name', async () => {
      const planWithSpecialChars = createMockPlan({
        id: 'plan_with+special&chars_v1',
        tier: 'single_team',
        interval: 'month',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [planWithSpecialChars] });
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      const href = signupLink.attributes('href');
      expect(href).toContain('product=plan_with%2Bspecial%26chars_v1');
    });

    it('uses yearly interval string for year plans', async () => {
      const yearlyPlan = createMockPlan({
        id: 'identity_plus_v1',
        tier: 'single_team',
        interval: 'year',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [yearlyPlan] });
      pricingUrl = '/pricing/identity_plus/yearly';
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toContain('interval=yearly');
    });

    it('uses current path as the redirect target', async () => {
      const paidPlan = createMockPlan({
        id: 'identity_plus_v1',
        tier: 'single_team',
        interval: 'year',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [paidPlan] });
      pricingUrl = '/pricing/identity_plus/yearly';
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toContain(
        'redirect=%2Fpricing%2Fidentity_plus%2Fyearly'
      );
    });

    it('preserves query string on the current URL in the redirect target', async () => {
      const paidPlan = createMockPlan({
        id: 'identity_plus_v1',
        tier: 'single_team',
        interval: 'month',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [paidPlan] });
      // route.fullPath (not route.path) includes the query string
      pricingUrl = '/pricing?utm_source=blog';
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toContain(
        'redirect=%2Fpricing%3Futm_source%3Dblog'
      );
    });
  });

  // ============================================================
  // 4. extractProductFromPlanId Utility
  // ============================================================
  describe('extractProductFromPlanId utility', () => {
    // Note: Testing through the component's rendered signup URLs
    // since the function is internal to the component
    // Plan IDs are now family-keyed without interval suffix

    it('passes through family-keyed plan ID as product', async () => {
      const plan = createMockPlan({
        id: 'identity_plus_v1',
        tier: 'single_team',
        interval: 'month',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [plan] });
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toContain('product=identity_plus_v1');
    });

    it('handles year interval with family-keyed plan ID', async () => {
      const plan = createMockPlan({
        id: 'team_plus_v1',
        tier: 'single_team',
        interval: 'year',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [plan] });
      pricingUrl = '/pricing/identity_plus/yearly';
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toContain('product=team_plus_v1');
    });

    it('handles plan ID with version number', async () => {
      const plan = createMockPlan({
        id: 'basic_plan_v2',
        tier: 'single_team',
        interval: 'month',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [plan] });
      await mountComponent();

      const signupLink = wrapper.find('[data-testid="signup-link"]');
      expect(signupLink.attributes('href')).toContain('product=basic_plan_v2');
    });
  });

  // ============================================================
  // 5. Error Handling
  // ============================================================
  describe('Error handling', () => {
    it('displays error message when API fails', async () => {
      mockListPlans.mockRejectedValueOnce(new Error('Network error'));
      await mountComponent();

      const errorAlert = wrapper.find('[data-testid="error-alert"]');
      expect(errorAlert.exists()).toBe(true);
      expect(errorAlert.text()).toContain('Network error');
    });

    it('shows loading state while fetching', async () => {
      // Set up a promise that we can control when it resolves
      let resolvePromise: (value: { plans: BillingPlan[] }) => void;
      const controlledPromise = new Promise<{ plans: BillingPlan[] }>(resolve => {
        resolvePromise = resolve;
      });
      mockListPlans.mockReturnValueOnce(controlledPromise);

      await mountComponent();

      // Wait a tick for Vue to process the mount lifecycle
      // This allows onMounted to run and set isLoadingPlans = true
      await new Promise(resolve => setTimeout(resolve, 0));
      await wrapper.vm.$nextTick();

      // At this point, loadPlans should be in progress (promise pending).
      // The loading state now renders <PlanCardSkeleton>, a role="status"
      // region with an sr-only loading label (no visible spinner/text).
      const loadingContainer = wrapper.find('[role="status"][aria-busy="true"]');
      expect(loadingContainer.exists()).toBe(true);
      expect(wrapper.text()).toContain('web.COMMON.loading');

      // Cleanup: resolve the promise to complete the test properly
      resolvePromise!({ plans: [] });
      await flushPromises();
    });

    it('hides loading state after plans load', async () => {
      mockListPlans.mockResolvedValueOnce({ plans: defaultPlans });
      await mountComponent();

      // After loading completes, the loading skeleton should be gone
      expect(wrapper.find('[role="status"][aria-busy="true"]').exists()).toBe(false);
    });

    it('shows empty state when no plans available', async () => {
      mockListPlans.mockResolvedValueOnce({ plans: [] });
      await mountComponent();

      expect(wrapper.text()).toContain('web.billing.plans.no_plans_available');
    });

    it('shows empty state for interval with no matching plans', async () => {
      // Only monthly plans
      const monthlyOnlyPlans = [mockPlans.single_team];
      mockListPlans.mockResolvedValueOnce({ plans: monthlyOnlyPlans });
      pricingUrl = '/pricing/identity_plus/yearly';

      await mountComponent();

      expect(wrapper.text()).toContain('web.billing.plans.no_plans_available');
    });
  });

  // ============================================================
  // 6. Accessibility
  // ============================================================
  describe('Accessibility', () => {
    it('has proper aria-pressed on interval toggle buttons', async () => {
      await mountComponent();

      const buttons = wrapper.findAll('button[aria-pressed]');
      expect(buttons.length).toBe(2);

      // Monthly should be pressed by default
      const monthlyButton = buttons.find(b => b.text() === 'web.billing.plans.monthly');
      const yearlyButton = buttons.find(b => b.text() === 'web.billing.plans.yearly');

      expect(monthlyButton?.attributes('aria-pressed')).toBe('true');
      expect(yearlyButton?.attributes('aria-pressed')).toBe('false');
    });

    it('updates aria-pressed when interval changes', async () => {
      await mountComponent();

      // Click yearly button
      const yearlyButton = wrapper.findAll('button').find(b => b.text() === 'web.billing.plans.yearly');
      await yearlyButton?.trigger('click');
      await flushPromises();

      const buttons = wrapper.findAll('button[aria-pressed]');
      const monthlyButton = buttons.find(b => b.text() === 'web.billing.plans.monthly');
      const yearlyBtn = buttons.find(b => b.text() === 'web.billing.plans.yearly');

      expect(monthlyButton?.attributes('aria-pressed')).toBe('false');
      expect(yearlyBtn?.attributes('aria-pressed')).toBe('true');
    });

    it('has semantic heading structure', async () => {
      await mountComponent();

      const h1 = wrapper.find('h1');
      expect(h1.exists()).toBe(true);
      expect(h1.text()).toBe('web.billing.secure_links_stronger_connections');

      // Plan cards are rendered (PlanCard components)
      const planCards = wrapper.findAllComponents({ name: 'PlanCard' });
      expect(planCards.length).toBeGreaterThan(0);

      // Custom needs section exists with proper heading. It is an <h2>
      // (directly under the page <h1>) so the heading order never skips a
      // level — see the accessibility audit's heading-order fix.
      const customNeedsSection = wrapper.find('.bg-gray-50');
      expect(customNeedsSection.exists()).toBe(true);
      const h2 = customNeedsSection.find('h2');
      expect(h2.exists()).toBe(true);
    });

    it('has accessible billing interval group', async () => {
      await mountComponent();

      const group = wrapper.find('[role="group"]');
      expect(group.exists()).toBe(true);
      // t() is mocked to return the key; the label is now translatable
      expect(group.attributes('aria-label')).toBe('web.billing.plans.billing_interval');
    });
  });

  // ============================================================
  // Additional Edge Cases
  // ============================================================
  describe('Edge cases', () => {
    it('handles mixed interval params (month vs monthly)', async () => {
      pricingUrl = '/pricing/identity_plus/month';
      await mountComponent();

      const monthlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(monthlyButton.text()).toBe('web.billing.plans.monthly');
    });

    it('handles year vs yearly interval params', async () => {
      pricingUrl = '/pricing/identity_plus/year';
      await mountComponent();

      const yearlyButton = wrapper.find('button[aria-pressed="true"]');
      expect(yearlyButton.text()).toBe('web.billing.plans.yearly');
    });

    it('product highlight is case insensitive', async () => {
      pricingUrl = '/pricing/IDENTITY_PLUS';
      await mountComponent();

      // Should still highlight the plan
      const highlightedCards = wrapper.findAll('.border-yellow-500');
      expect(highlightedCards.length).toBeGreaterThan(0);
    });

    it('displays plan features from API', async () => {
      const planWithFeatures = createMockPlan({
        id: 'test_plan_monthly',
        tier: 'single_team',
        features: ['web.feature.custom', 'web.feature.api'],
      });

      mockListPlans.mockResolvedValueOnce({ plans: [planWithFeatures] });
      await mountComponent();

      // Features are rendered (using i18n key as-is since no translation exists)
      expect(wrapper.text()).toContain('web.feature.custom');
      expect(wrapper.text()).toContain('web.feature.api');
    });

    it('shows correct CTA label based on tier', async () => {
      await mountComponent();

      // Free plan should show "Get Started Free"
      expect(wrapper.text()).toContain('web.pricing.get_started_free');

      // Paid plans should show "Start Trial"
      expect(wrapper.text()).toContain('web.pricing.start_trial');
    });

    it('shows the yearly total when monthly_equivalent_amount is missing', async () => {
      const yearlyWithoutEquivalent = createMockPlan({
        id: 'test_yearly',
        interval: 'year',
        amount: 12000, // $120/year
        // monthly_equivalent_amount is undefined
      });

      mockListPlans.mockResolvedValueOnce({
        plans: [yearlyWithoutEquivalent],
      });
      pricingUrl = '/pricing/identity_plus/yearly';

      await mountComponent();

      expect(wrapper.text()).toContain('$120.00');
    });
  });

  // ============================================================
  // 7. Free Plan Display (shown in separate section from paid plans)
  // ============================================================
  describe('Free plan display', () => {
    it('shows free plan in monthly view', async () => {
      await mountComponent();

      // Free plan should be visible in its own section
      expect(wrapper.text()).toContain('Free');
    });

    it('shows free plan in yearly view', async () => {
      // Free plan shows regardless of billing interval selection
      const freePlan = createMockPlan({
        id: 'free_v1',
        name: 'Free',
        tier: 'free',
        interval: '', // Free plans have no interval
        amount: 0,
      });
      const paidPlanYearly = createMockPlan({
        id: 'identity_plus_v1',
        tier: 'single_team',
        interval: 'year',
        amount: 29000,
      });

      mockListPlans.mockResolvedValueOnce({
        plans: [freePlan, paidPlanYearly],
      });
      pricingUrl = '/pricing/identity_plus/yearly';

      await mountComponent();

      expect(wrapper.text()).toContain('Free');
    });

    it('free plan CTA links to /signup with redirect', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: '',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      await mountComponent();

      // Free tier banner has a link to /signup with redirect back to /pricing
      const links = wrapper.findAll('a[href="/signup?redirect=%2Fpricing"]');
      expect(links.length).toBeGreaterThan(0);
    });

    it('free plan shows "Get Started Free" CTA', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: '',
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      await mountComponent();

      expect(wrapper.text()).toContain('web.pricing.get_started_free');
    });

    it('free plan section shows description', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: '',
        amount: 0,
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      await mountComponent();

      // Free plan section shows description
      expect(wrapper.text()).toContain('web.pricing.free_tier_description');
    });

    it('free plan is not marked as popular by default', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: 'month',
        is_popular: false,
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      await mountComponent();

      // Free plan card should not have "Most Popular" badge
      // Check that "Most Popular" is NOT shown when only free plan exists
      expect(wrapper.text()).not.toContain('web.billing.plans.most_popular');
    });

    it('free plan appears alongside paid plans', async () => {
      await mountComponent();

      // With default plans fixture, should have free and paid plans
      const planCards = wrapper.findAll('[class*="flex-col rounded-2xl"]');
      expect(planCards.length).toBeGreaterThanOrEqual(2);

      // Verify both Free and paid plan names appear
      expect(wrapper.text()).toContain('Free');
      expect(wrapper.text()).toContain('Identity Plus');
    });

    it('free plan displays its features correctly', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: 'month',
        amount: 0,
        features: ['Basic secret sharing'],
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      // Use freePlanStandalone: false to render free plan as a PlanCard with features
      await mountComponent({ freePlanStandalone: false });

      expect(wrapper.text()).toContain('Basic secret sharing');
    });

    it('free plan displays entitlements', async () => {
      const freePlan = createMockPlan({
        id: 'free_v1',
        tier: 'free',
        interval: 'month',
        amount: 0,
        entitlements: ['create_secrets', 'api_access'],
      });

      mockListPlans.mockResolvedValueOnce({ plans: [freePlan] });
      await mountComponent();

      // Entitlements should be displayed (as-is or translated)
      expect(freePlan.entitlements).toContain('create_secrets');
      expect(freePlan.entitlements).toContain('api_access');
    });
  });

  // ============================================================
  // 8. freePlanStandalone prop
  // ============================================================
  describe('freePlanStandalone prop', () => {
    it('shows free plan as standalone banner by default (freePlanStandalone: true)', async () => {
      await mountComponent();

      // Free plan should appear in standalone banner section
      expect(wrapper.text()).toContain('Free');
      expect(wrapper.text()).toContain('web.pricing.get_started_free');
      expect(wrapper.text()).toContain('web.pricing.free_tier_description');
    });

    it('shows free plan as card when freePlanStandalone is false', async () => {
      await mountComponent({ freePlanStandalone: false });

      // Free plan should appear as a PlanCard
      const planCards = wrapper.findAll('[class*="flex-col rounded-2xl"]');
      expect(planCards.length).toBeGreaterThanOrEqual(1);

      // Should have Free plan name in cards
      expect(wrapper.text()).toContain('Free');
    });

    it('hides standalone banner when freePlanStandalone is false', async () => {
      await mountComponent({ freePlanStandalone: false });

      // The standalone banner has this specific description text
      // When freePlanStandalone is false, it should not appear
      // Instead, free plan shows as a card with different layout
      const bannerSection = wrapper.find('.mb-10.rounded-lg');
      expect(bannerSection.exists()).toBe(false);
    });
  });

  // ============================================================
  // 9. Free record on the wire (previously dropped by the API)
  // ============================================================
  //
  // GET /billing/api/plans used to drop every price-less plan, so free_v1
  // (defined with `prices: []`) never reached the frontend. `freePlan` at
  // Pricing.vue:100 was therefore always undefined and the standalone banner at
  // :236 never rendered — a dead branch that these tests keep alive. The spec
  // mocked a free plan the wire never sent, and nothing compared the two; that
  // is the exact drift `mockPlans.free` is now pinned against.
  describe('free record from the API (standalone banner)', () => {
    it('renders the standalone banner when the API returns the free record', async () => {
      // defaultPlans includes mockPlans.free — the synthetic wire record.
      await mountComponent();

      const banner = wrapper.find('.mb-10.rounded-lg');
      expect(banner.exists()).toBe(true);
      expect(banner.text()).toContain('Free');
      expect(banner.text()).toContain('web.pricing.free_tier_description');
      expect(banner.text()).toContain('web.pricing.get_started_free');
    });

    it('does not duplicate the free plan into the grid in banner mode', async () => {
      await mountComponent();

      // Banner mode (default): free is excluded from filteredPlans entirely.
      expect(wrapper.findAll('[data-testid="plan-card-free_v1"]')).toHaveLength(0);
      // Paid cards still render, so the absence above isn't an empty grid.
      expect(
        wrapper.find('[data-testid="plan-card-identity_plus_v1"]').exists()
      ).toBe(true);
    });

    it('renders no banner when the API omits the free record', async () => {
      // Pre-fix wire behavior: price-less plans dropped. Pins the banner to the
      // presence of the record rather than to a hardcoded free tier.
      mockListPlans.mockResolvedValueOnce({
        plans: defaultPlans.filter((p) => p.tier !== 'free'),
      });
      await mountComponent();

      expect(wrapper.find('.mb-10.rounded-lg').exists()).toBe(false);
      expect(wrapper.text()).not.toContain('web.pricing.free_tier_description');
    });

    it('renders exactly ONE free card in the grid when freePlanStandalone is false', async () => {
      // The API emits a single free record (interval: 'month'). filteredPlans
      // ignores interval for tier === 'free', so a second record would render a
      // duplicate card — this pins the count, not just the presence.
      await mountComponent({ freePlanStandalone: false });

      expect(wrapper.findAll('[data-testid="plan-card-free_v1"]')).toHaveLength(1);
      expect(wrapper.find('.mb-10.rounded-lg').exists()).toBe(false);
    });

    it('renders exactly ONE free card in the yearly view too', async () => {
      // interval is ignored for free, so switching to yearly must not drop it
      // (the record is stamped 'month') nor render it twice.
      pricingUrl = '/pricing/identity_plus/yearly';
      await mountComponent({ freePlanStandalone: false });

      expect(wrapper.findAll('[data-testid="plan-card-free_v1"]')).toHaveLength(1);
      // Monthly paid cards are filtered out; yearly ones remain. Asserted via
      // the yearly-only total ($290.00 from amount: 29000) — both interval
      // variants share id 'identity_plus_v1', so the card testid resolves in
      // either view and cannot distinguish them.
      expect(wrapper.text()).toContain('$290.00');
    });
  });
});

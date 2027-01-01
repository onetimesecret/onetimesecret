<!-- src/apps/workspace/billing/PlanSelector.vue -->

<script setup lang="ts">
import { useI18n } from 'vue-i18n';
import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import PlanCardSkeleton from '@/shared/components/billing/PlanCardSkeleton.vue';
import BillingLayout from '@/shared/components/layout/BillingLayout.vue';
import OIcon from '@/shared/components/icons/OIcon.vue';
import PlanCard from '@/shared/components/billing/PlanCard.vue';
import CustomNeeds from '@/shared/components/billing/CustomNeeds.vue';
import PlanChangeModal from './PlanChangeModal.vue';
import CancelSubscriptionModal from './CancelSubscriptionModal.vue';
import CurrencyMigrationModal from './CurrencyMigrationModal.vue';
import PendingMigrationBanner from './PendingMigrationBanner.vue';
import {
  isPlanCurrent as isPlanCurrentLogic,
  isOtherPrice,
  isPlanCurrencyMismatch as isPlanCurrencyMismatchLogic,
  isPlanButtonDisabled as isPlanButtonDisabledLogic,
  canUpgrade as canUpgradeLogic,
  canDowngrade as canDowngradeLogic,
  isPlanRecommended,
  resolvePlanSelectAction,
  resolveCompletePendingMigrationAction,
  shouldShowCancelLink,
} from './planSelectorLogic';
import { useEntitlements } from '@/shared/composables/useEntitlements';
import { classifyError } from '@/schemas/errors';
import type { CurrencyConflictError } from '@/schemas/shapes/account/billing';
import { BillingService, extractCurrencyConflict, type Plan as BillingPlan, type SubscriptionStatusResponse } from '@/services/billing.service';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import type { BillingInterval } from '@/types/billing';
import { isLegacyPlan, getPlanLabel } from '@/types/billing';
import type { Organization } from '@/types/organization';
import { formatDisplayDate } from '@/utils/format';
import { isAllowedCheckoutUrl } from '@/utils/redirect';
import { captureMessage, isDiagnosticsEnabled } from '@/services/diagnostics.service';
import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
import { formatCurrency } from '@/utils/format/currency';
import { useEventListener, useTimeoutFn } from '@vueuse/core';
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue';
import { onBeforeRouteLeave, onBeforeRouteUpdate, useRoute } from 'vue-router';

const props = withDefaults(
  defineProps<{
    /** Display free plan as a standalone banner (true) or as a card in the grid (false) */
    freePlanStandalone?: boolean;
  }>(),
  {
    freePlanStandalone: false,
  }
);

const { t } = useI18n();
const route = useRoute();
const organizationStore = useOrganizationStore();

// Org extid comes from URL (e.g., /billing/:extid/plans)
const orgExtid = computed(() => route.params.extid as string);

const selectedInterval = ref<BillingInterval>();

type Checkout = Pick<BillingPlan, 'id' | 'interval'> & { source: 'card' | 'migration' };
const pendingCheckout = ref<(Checkout & { abandoned: boolean }) | null>(null);

// A lazy destination can leave Plans mounted while it loads. Ignore the
// old reply but keep both buttons locked until that request settles.
const abandonCheckout = () => {
  if (pendingCheckout.value) pendingCheckout.value.abandoned = true;
};
onBeforeRouteLeave(abandonCheckout);
onBeforeRouteUpdate(abandonCheckout);
onBeforeUnmount(abandonCheckout);

// Keep both actions disabled while checkout loads. Restore them on Back or
// after a cancelled navigation that leaves this document visible.
const redirectTimeout = useTimeoutFn(() => {
  pendingCheckout.value = null;
}, 15_000, { immediate: false });
useEventListener(window, 'pageshow', (event) => {
  if (event.persisted && redirectTimeout.isPending.value) {
    redirectTimeout.stop();
    pendingCheckout.value = null;
  }
});

const isLoadingPlans = ref(false);
const isLoadingOrg = ref(false);
const billingLoadFailed = ref(false);
const monthlyButton = ref<HTMLButtonElement | null>(null);
const yearlyButton = ref<HTMLButtonElement | null>(null);
const error = ref('');
const suggestedPlanId = ref<string | null>(null);
const successMessage = ref('');

// Plans loaded from API
const plans = ref<BillingPlan[]>([]);

// Selected organization loaded from route extid
const selectedOrg = ref<Organization | null>(null);

// Subscription status for plan switching
const subscriptionStatus = ref<SubscriptionStatusResponse | null>(null);
const hasActiveSubscription = computed(() => subscriptionStatus.value?.has_active_subscription ?? false);
const isCancelScheduled = computed(() => subscriptionStatus.value?.cancel_at_period_end ?? false);

const scheduledCancelAt = computed(() => {
  const status = subscriptionStatus.value;
  return status?.cancel_at_period_end ? status.cancel_at ?? status.current_period_end : undefined;
});

const cancelAtFormatted = computed(() => {
  const cancelAt = scheduledCancelAt.value;
  if (!cancelAt) return null;
  return formatDisplayDate(new Date(cancelAt * 1000));
});

// Plan change modal state
const showPlanChangeModal = ref(false);
const targetPlan = ref<BillingPlan | null>(null);

// Reactivation state
const isReactivating = ref(false);
const reactivationUnconfirmed = ref(false);

// Cancel subscription modal state
const showCancelModal = ref(false);

// Currency migration modal state
const showCurrencyMigrationModal = ref(false);
const currencyConflict = ref<CurrencyConflictError | null>(null);
let checkoutTrigger: HTMLButtonElement | null = null;
const restoreCheckoutFocus = useRestoreFocus(() => checkoutTrigger, showCurrencyMigrationModal);

// Pending migration state (from subscription status)
const pendingMigration = computed(() => subscriptionStatus.value?.pending_currency_migration ?? null);

// Early currency mismatch detection
const currentCurrency = computed(() => subscriptionStatus.value?.current_currency ?? null);

const isPlanCurrencyMismatch = (plan: BillingPlan): boolean =>
  isPlanCurrencyMismatchLogic(currentCurrency.value, plan);

const currentPriceId = computed(() => subscriptionStatus.value?.current_price_id);
const subscribedPlan = computed(() => {
  if (!currentPriceId.value) return null;
  return plans.value.find(p => p.stripe_price_id === currentPriceId.value) ?? null;
});

const subscribedPrice = computed(() => {
  const plan = subscribedPlan.value;
  if (!plan || plan.id !== selectedOrg.value?.planid) return null;
  const period = plan.interval === 'year'
    ? t('web.billing.plans.per_year')
    : t('web.billing.plans.per_month');
  return formatCurrency(plan.amount, plan.currency) + period;
});

// An explicit choice takes precedence, even while subscription status loads.
const billingInterval = computed<BillingInterval>(() => {
  if (selectedInterval.value) return selectedInterval.value;
  const plan = subscribedPlan.value;
  return plan?.interval === 'year' && plan.id === selectedOrg.value?.planid ? 'year' : 'month';
});

const focusInterval = useRestoreFocus(() =>
  billingInterval.value === 'year' ? yearlyButton.value : monthlyButton.value
);

// Current plan name for cancel modal
const currentPlanName = computed(() => subscribedPlan.value?.name ?? '');

// Use entitlements composable for definitions loading
const {
  initDefinitions,
  isLoadingDefinitions,
  definitionsError,
} = useEntitlements(selectedOrg);

/**
 * Resolve the organization's current plan by STRICT id match against the
 * loaded plans list. Returns null when the org's planid isn't present (legacy
 * or unmatched) — we never invent a tier for an unresolved plan (#3824).
 */
const currentPlan = computed(
  () => plans.value.find((p) => p.id === selectedOrg.value?.planid) ?? null
);

/**
 * Current tier, derived strictly from the resolved plan. Null for
 * unresolved/legacy plans so the free banner and upgrade/downgrade ordering
 * never badge or mis-order the wrong card.
 */
const currentTier = computed((): string | null => currentPlan.value?.tier ?? null);

/**
 * Diagnostic: an org carrying a non-legacy planid that isn't present in the
 * loaded plans list is a data/tier drift the team needs to see (this replaces
 * the old silent 'free' fallback). Fire once per unmatched planid (deduped)
 * through the shared diagnostics service.
 */
const reportedUnmatchedPlanids = new Set<string>();
watch(
  [currentPlan, selectedOrg, plans],
  () => {
    const planid = selectedOrg.value?.planid;
    if (!planid) return;
    // Plans not loaded yet — can't conclude the id is genuinely absent.
    if (plans.value.length === 0) return;
    if (currentPlan.value) return;
    // Legacy plans (e.g. 'identity') are expected to be absent from the list.
    if (isLegacyPlan(planid)) return;
    if (reportedUnmatchedPlanids.has(planid)) return;

    if (isDiagnosticsEnabled()) {
      // Mark as reported only when actually emitting, so dedup tracks
      // "sent" rather than "seen" (a disabled emit must not suppress a
      // later send once diagnostics are enabled).
      reportedUnmatchedPlanids.add(planid);
      captureMessage('current plan id not present in plans list', {
        service: 'web',
        errorType: 'technical',
        planid,
        orgExtid: selectedOrg.value?.extid,
      });
    }
  },
  { immediate: true }
);

// Legacy plan detection for grandfathered customers
const isLegacyCustomer = computed(() =>
  selectedOrg.value?.planid ? isLegacyPlan(selectedOrg.value.planid) : false
);

// Get display name for current plan (handles legacy naming)
const currentPlanDisplayName = computed(() =>
  selectedOrg.value?.planid ? getPlanLabel(selectedOrg.value.planid) : null
);

// Filter plans by selected billing interval
// When freePlanStandalone is true, exclude free plans (they show in banner)
// When freePlanStandalone is false, include free plans in the grid
const filteredPlans = computed(() =>
  plans.value.filter((plan) => {
    if (plan.tier === 'free') {
      return !props.freePlanStandalone;
    }
    return plan.interval === billingInterval.value;
  })
);

// Get the free plan (if available)
const freePlan = computed(() => plans.value.find((plan) => plan.tier === 'free'));

/**
 * Combined loading state for the component
 */
const isLoadingContent = computed(() => isLoadingPlans.value || isLoadingDefinitions.value || isLoadingOrg.value);

// Keep the badge, button state and click action on the same subscription.
const planState = computed(() => ({
  orgPlanId: selectedOrg.value?.planid,
  currentPriceId: currentPriceId.value,
  currentCurrency: currentCurrency.value,
  isCancelScheduled: isCancelScheduled.value,
  hasActiveSubscription: hasActiveSubscription.value,
}));

const isPlanCurrent = (plan: BillingPlan): boolean =>
  isPlanCurrentLogic(plan, planState.value.orgPlanId, planState.value.currentPriceId);

// Upgrade/downgrade direction is pure tier-rank logic (#3824). Bind the current
// tier here so all call sites (getButtonLabel, etc.) stay single-arg.
const canUpgrade = (plan: BillingPlan): boolean =>
  canUpgradeLogic(currentPlan.value?.tier, plan);

const canDowngrade = (plan: BillingPlan): boolean =>
  canDowngradeLogic(currentPlan.value?.tier, plan);

const isPlanButtonDisabled = (plan: BillingPlan): boolean =>
  isPlanButtonDisabledLogic(plan, {
    ...planState.value,
    isCreatingCheckout: pendingCheckout.value !== null,
    isReactivating: isReactivating.value,
  });

const isPlanProcessing = (plan: BillingPlan): boolean => {
  const checkout = pendingCheckout.value;
  if (checkout?.source === 'card') {
    return checkout.id === plan.id && checkout.interval === plan.interval;
  }
  return isReactivating.value && isPlanCurrent(plan);
};

// Cancel-link visibility is pure state logic; share it with the spec so the
// template condition can't drift out from under the tests (#3824).
const showCancelLink = computed(() =>
  shouldShowCancelLink({
    hasActiveSubscription: hasActiveSubscription.value,
    isLegacyCustomer: isLegacyCustomer.value,
    currentTier: currentTier.value,
    isCancelScheduled: isCancelScheduled.value,
  })
);

const getButtonLabel = (plan: BillingPlan): string => {
  if (isPlanCurrent(plan)) {
    // When cancellation is scheduled, show "Reactivate" instead of "Current Plan"
    if (isCancelScheduled.value) return t('web.billing.plans.reactivate');
    return t('web.billing.plans.current');
  }
  if (canUpgrade(plan)) return t('web.billing.plans.upgrade');

  if (canDowngrade(plan)) {
    // For Free plan: show "Cancel to downgrade" since there's no checkout for free
    if (plan.tier === 'free') {
      return t('web.billing.plans.cancel_to_downgrade');
    }
    return t('web.billing.plans.downgrade');
  }
  return t('web.billing.plans.select_plan');
};

const loadPlans = async () => {
  isLoadingPlans.value = true;
  error.value = '';
  try {
    const response = await BillingService.listPlans();
    plans.value = response.plans;
  } catch (err) {
    const classified = classifyError(err);
    error.value = classified.message || t('web.billing.plans.load_error');
    console.error('[PlanSelector] Error loading plans:', err);
  } finally {
    isLoadingPlans.value = false;
  }
};

const handlePlanSelect = async (plan: BillingPlan) => {
  if (!subscriptionStatus.value || pendingCheckout.value) return;

  // Pure decision first (shared with the currency spec), then side effects.
  const action = resolvePlanSelectAction(plan, {
    ...planState.value,
    orgExtid: selectedOrg.value?.extid,
  });

  switch (action) {
    case 'noop':
      return;

    case 'reactivate':
      // Current plan clicked while a cancellation is scheduled → reactivate.
      await handleReactivateSubscription();
      return;

    case 'open-cancel-modal':
      // Free plan for an active subscriber: cancel instead of checkout.
      showCancelModal.value = true;
      return;

    case 'currency-blocked':
      // Clear stale messages; the disabled button already explains the block.
      error.value = '';
      successMessage.value = '';
      return;

    case 'open-plan-change-modal':
      error.value = '';
      successMessage.value = '';
      targetPlan.value = plan;
      showPlanChangeModal.value = true;
      return;

    case 'checkout': {
      // The pending checkout disables the button before the dialog opens.
      const trigger = document.activeElement;
      checkoutTrigger = trigger instanceof HTMLButtonElement ? trigger : null;
      await startCheckoutSession({ source: 'card', id: plan.id, interval: plan.interval });
      return;
    }
  }
};

// Both entry points create a checkout for the same workspace. Set the guard
// before the first await, since a second click can precede Vue's DOM update.
const startCheckoutSession = async (checkout: Checkout) => {
  const extid = selectedOrg.value?.extid;
  if (!extid) return;

  const request = { ...checkout, abandoned: false };
  pendingCheckout.value = request;
  error.value = '';
  successMessage.value = '';
  try {
    const { id, interval } = checkout;
    const response = await BillingService.createCheckoutSession(extid, { id, interval });
    if (request.abandoned) return;

    // Security (M-9): host-allowlist the API-derived URL before navigating.
    if (isAllowedCheckoutUrl(response.checkout_url)) {
      window.location.href = response.checkout_url;
      redirectTimeout.start();
    } else {
      error.value = t('web.billing.checkout_session_failed');
    }
  } catch (err) {
    if (request.abandoned) return;
    // Only a new subscription can start the currency migration flow.
    const conflict = checkout.source === 'card' && extractCurrencyConflict(err);
    if (conflict) {
      currencyConflict.value = conflict;
      showCurrencyMigrationModal.value = true;
    } else {
      const classified = classifyError(err);
      error.value = classified.message || t('web.billing.checkout_initiate_failed');
      console.error('[PlanSelector] Checkout error:', err);
    }
  } finally {
    if (!redirectTimeout.isPending.value) pendingCheckout.value = null;
  }
};

const handlePlanChangeClose = () => {
  showPlanChangeModal.value = false;
  targetPlan.value = null;
};

// An active subscription can still be scheduled to end. After a lost reply,
// keep Reload available until the cancellation state is clear.
const hasCancellationStatus = (status: SubscriptionStatusResponse) => {
  if (!status.has_active_subscription) return true;
  // The workspace flag can lag behind the provider's subscription status.
  if (status.subscription_status !== 'active' && status.subscription_status !== 'trialing') return false;
  return status.cancel_at_period_end === true ||
    (status.cancel_at_period_end === false && status.cancel_at == null);
};

const showReactivationResult = (status: SubscriptionStatusResponse) => {
  if (!reactivationUnconfirmed.value) return;
  reactivationUnconfirmed.value = false;
  if (!status.has_active_subscription) {
    error.value = t('web.billing.cancel.no_active_subscription');
  } else if (status.cancel_at_period_end) {
    error.value = t('web.billing.cancel.reactivate_error');
  } else {
    successMessage.value = t('web.billing.cancel.no_longer_scheduled');
  }
};

// Only an explicit inactive status permits checkout. Publish the workspace
// and status together so a failed refresh cannot leave stale actions available.
const refreshBillingData = async () => {
  const extid = orgExtid.value;
  if (!extid || isLoadingOrg.value) return;

  isLoadingOrg.value = true;
  subscriptionStatus.value = null;
  selectedOrg.value = null;
  try {
    const org = await organizationStore.fetchOrganization(extid);
    const status = await BillingService.getSubscriptionStatus(extid);
    billingLoadFailed.value = typeof status?.has_active_subscription !== 'boolean' ||
      (reactivationUnconfirmed.value && !hasCancellationStatus(status));
    if (billingLoadFailed.value) return;

    selectedOrg.value = org;
    subscriptionStatus.value = status;

    showReactivationResult(status);
  } catch {
    billingLoadFailed.value = true;
  } finally {
    isLoadingOrg.value = false;
  }
};

const retryBillingData = async () => {
  await refreshBillingData();
  if (subscriptionStatus.value) await focusInterval();
};

const handlePlanChangeSuccess = async (newPlan: string) => {
  showPlanChangeModal.value = false;
  targetPlan.value = null;
  successMessage.value = t('web.billing.plan_switch_success', { plan: newPlan });
  await refreshBillingData();
};

// Cancel subscription handlers
const handleCancelSubscriptionClick = () => {
  showCancelModal.value = true;
};

const handleCancelModalClose = () => {
  showCancelModal.value = false;
};

const handleCancelSuccess = async () => {
  showCancelModal.value = false;
  successMessage.value = t('web.billing.cancel.success');
  await refreshBillingData();
};

const requestReactivation = async (extid: string) => {
  try {
    const reply = await BillingService.reactivateSubscription(extid);
    return reply?.success === true ? 'confirmed' : 'unconfirmed';
  } catch (cause) {
    const { code, message } = classifyError(cause);
    if (code === 403) {
      // Preserve the owner requirement instead of suggesting a retry.
      error.value = message;
      return 'denied';
    }
    return 'unconfirmed';
  }
};
const handleReactivateSubscription = async () => {
  const extid = selectedOrg.value?.extid;
  if (!extid || isReactivating.value) return;

  isReactivating.value = true;
  error.value = '';
  successMessage.value = '';

  try {
    // A failed response can follow a completed change. Check the current
    // subscription before offering another attempt.
    const result = await requestReactivation(extid);
    if (result === 'denied' || orgExtid.value !== extid) return;
    reactivationUnconfirmed.value = result === 'unconfirmed';
    if (!reactivationUnconfirmed.value) successMessage.value = t('web.billing.cancel.reactivate_success');
    await refreshBillingData();
  } finally {
    isReactivating.value = false;
  }
};

// Currency migration handlers
const handleCurrencyMigrationClose = () => {
  showCurrencyMigrationModal.value = false;
  currencyConflict.value = null;
};

const handleGracefulConfirmed = async (_cancelAt: number) => {
  showCurrencyMigrationModal.value = false;
  currencyConflict.value = null;
  successMessage.value = t('web.billing.currency_migration.graceful_success');
  await refreshBillingData();
};

const handleImmediateRedirect = (checkoutUrl: string) => {
  showCurrencyMigrationModal.value = false;
  currencyConflict.value = null;
  // Redirect to Stripe Checkout for the new currency subscription.
  // Security (M-9): host-allowlist the API-derived URL before navigating.
  if (isAllowedCheckoutUrl(checkoutUrl)) {
    window.location.href = checkoutUrl;
  } else {
    error.value = t('web.billing.checkout_session_failed');
  }
};

// Handle "Complete Migration" from the PendingMigrationBanner
const handleCompletePendingMigration = async () => {
  if (pendingCheckout.value) return;

  // Pure decision first (shared with the currency spec), then side effects.
  // 'currency-blocked' means the old subscription hasn't been cancelled yet, so
  // its currency still differs from the migration target — creating a checkout
  // would trigger a currency conflict from Stripe.
  const action = resolveCompletePendingMigrationAction(pendingMigration.value, {
    orgExtid: selectedOrg.value?.extid,
    currentCurrency: currentCurrency.value,
  });

  if (action === 'currency-blocked') {
    error.value = t('web.billing.plan_unavailable_region_mismatch');
    return;
  }
  const migration = pendingMigration.value;
  if (action !== 'checkout' || !migration) return;

  await startCheckoutSession({
    source: 'migration',
    id: migration.target_plan_id,
    interval: migration.target_interval ?? 'month',
  });
};

onMounted(async () => {
  try {
    // Load entitlement definitions and plans in parallel
    await Promise.all([
      initDefinitions(),
      loadPlans(),
    ]);

    await refreshBillingData();

    // Check for product/interval query params (from billing redirect flow)
    // These come from /pricing page -> signup/login -> redirect here
    const productParam = route.query.product as string;
    const intervalParam = route.query.interval as string;

    if (productParam) {
      selectedInterval.value ??= intervalParam === 'yearly' || intervalParam === 'year'
        ? 'year'
        : 'month';

      // Find the matching plan based on product (family ID like 'identity_plus_v1')
      // Plan IDs are now family-keyed without interval suffix
      const matchingPlan = plans.value.find(
        p => p.id === productParam || p.id.startsWith(productParam)
      );

      if (matchingPlan) {
        suggestedPlanId.value = matchingPlan.id;
      }
    }

    // Legacy: Check for upgrade_to query param (backwards compatibility)
    const upgradeToParam = route.query.upgrade_to as string;
    if (upgradeToParam && !suggestedPlanId.value) {
      suggestedPlanId.value = upgradeToParam;
    }
  } catch (err) {
    const classified = classifyError(err);
    error.value = classified.message || t('web.billing.plans.load_error');
    console.error('[PlanSelector] Error loading billing data:', err);
  }
});
</script>

<template>
  <BillingLayout>
    <div class="space-y-8">
      <!-- Pending Currency Migration Banner -->
      <PendingMigrationBanner
        v-if="pendingMigration && !isLoadingContent"
        :target-plan-name="pendingMigration.target_plan_name"
        :target-currency="pendingMigration.target_currency"
        :effective-date="pendingMigration.effective_after"
        :disabled="pendingCheckout !== null"
        :is-completing-migration="pendingCheckout?.source === 'migration'"
        @complete-migration="handleCompletePendingMigration"
      />

      <!-- Cancellation Scheduled Notice (most prominent placement - top of page) -->
      <div
        v-if="isCancelScheduled && cancelAtFormatted && !isLoadingContent"
        class="rounded-lg border-2 border-amber-300 bg-amber-50 p-5 dark:border-amber-600 dark:bg-amber-900/30">
        <div class="flex items-start gap-4">
          <div class="flex size-10 shrink-0 items-center justify-center rounded-full bg-amber-100 dark:bg-amber-800">
            <OIcon
              collection="heroicons"
              name="exclamation-triangle"
              class="size-6 text-amber-600 dark:text-amber-300"
              aria-hidden="true" />
          </div>
          <div class="flex-1">
            <h3 class="text-base font-semibold text-amber-800 dark:text-amber-200">
              {{ t('web.billing.cancel.scheduled_title') }}
            </h3>
            <p class="mt-1 text-sm text-amber-700 dark:text-amber-300">
              {{ t('web.billing.cancel.scheduled_description', { date: cancelAtFormatted }) }}
            </p>
            <p class="mt-2 text-sm text-amber-600 dark:text-amber-400">
              {{ t('web.billing.cancel.scheduled_note') }}
            </p>
            <button
              type="button"
              :disabled="isReactivating"
              @click="handleReactivateSubscription"
              class="mt-3 inline-flex items-center rounded-md bg-amber-600 px-3.5 py-2 text-sm font-semibold text-white shadow-sm hover:bg-amber-500 disabled:opacity-50 dark:bg-amber-500 dark:hover:bg-amber-400">
              <span v-if="isReactivating">{{ t('web.COMMON.processing') }}</span>
              <span v-else>{{ t('web.billing.cancel.reactivate_button') }}</span>
            </button>
          </div>
        </div>
      </div>

      <!-- Legacy Plan Notice (Early Supporter) -->
      <div
        v-if="isLegacyCustomer && !isLoadingContent"
        class="rounded-lg border-2 border-amber-300 bg-amber-50 p-5 dark:border-amber-600 dark:bg-amber-900/30">
        <div class="flex items-start gap-4">
          <div class="flex size-10 shrink-0 items-center justify-center rounded-full bg-amber-100 dark:bg-amber-800">
            <OIcon
              collection="mdi"
              name="star-outline"
              class="size-6 text-amber-600 dark:text-amber-300"
              aria-hidden="true" />
          </div>
          <div class="flex-1">
            <h3 class="text-base font-semibold text-amber-800 dark:text-amber-200">
              {{ currentPlanDisplayName }}
            </h3>
            <p class="mt-1 text-sm text-amber-700 dark:text-amber-300">
              {{ t('web.billing.plans.legacy_plan_info') }}
            </p>
            <p class="mt-2 text-sm text-amber-600 dark:text-amber-400">
              {{ t('web.billing.plans.legacy_plan_warning') }}
            </p>
          </div>
        </div>
      </div>

      <!-- Billing Interval Toggle -->
      <div
        class="flex items-center justify-center gap-3"
        data-testid="billing-interval-toggle"
        role="group"
        aria-label="Billing interval">
        <button
          ref="monthlyButton"
          @click="selectedInterval = 'month'"
          data-testid="billing-interval-month"
          :aria-pressed="billingInterval === 'month'"
          :class="[
            'rounded-md px-4 py-2 text-sm font-medium transition-colors',
            billingInterval === 'month'
              ? 'bg-brand-600 text-white dark:bg-brand-500'
              : 'bg-gray-100 text-gray-700 hover:bg-gray-200 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700',
          ]">
          {{ t('web.billing.plans.monthly') }}
        </button>
        <button
          ref="yearlyButton"
          @click="selectedInterval = 'year'"
          data-testid="billing-interval-year"
          :aria-pressed="billingInterval === 'year'"
          :class="[
            'rounded-md px-4 py-2 text-sm font-medium transition-colors',
            billingInterval === 'year'
              ? 'bg-brand-600 text-white dark:bg-brand-500'
              : 'bg-gray-100 text-gray-700 hover:bg-gray-200 dark:bg-gray-800 dark:text-gray-300 dark:hover:bg-gray-700',
          ]">
          {{ t('web.billing.plans.yearly') }}
        </button>
      </div>



      <!-- Organization Selector (hidden - billing uses default org) -->

      <!-- Success Message -->
      <div v-if="successMessage"
class="rounded-md bg-green-50 p-4 dark:bg-green-900/20"
role="status"
aria-live="polite">
        <div class="flex">
          <OIcon
            collection="heroicons"
            name="check-circle"
            class="size-5 text-green-400"
            aria-hidden="true" />
          <div class="ml-3">
            <p class="text-sm font-medium text-green-800 dark:text-green-200">{{ successMessage }}</p>
          </div>
        </div>
      </div>

      <!-- Error Alerts -->
      <BasicFormAlerts v-if="error" :error="error" />
      <BasicFormAlerts v-if="definitionsError" :error="definitionsError" />

      <div
        v-if="billingLoadFailed"
        class="rounded-md bg-red-50 p-4 text-red-800 dark:bg-red-900 dark:text-red-100">
        <p
          id="plans-billing-error"
          role="alert"
          class="font-medium">
          {{ reactivationUnconfirmed
            ? t('web.billing.cancel.reactivate_unconfirmed')
            : t('web.billing.overview.load_error') }}
        </p>
        <button
          type="button"
          aria-describedby="plans-billing-error"
          :aria-disabled="isLoadingOrg"
          class="mt-2 font-medium underline"
          @click="retryBillingData">
          {{ isLoadingOrg ? t('web.COMMON.loading') : t('web.LABELS.reload') }}
        </button>
      </div>

      <PlanCardSkeleton v-else-if="isLoadingContent" />

      <!-- Free Tier Section (standalone banner mode) -->
      <div
        v-else-if="freePlanStandalone && freePlan"
        class="rounded-lg border border-gray-200/60 bg-gray-50/60 p-6 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-900/50">
        <div class="flex flex-col items-center justify-between gap-4 sm:flex-row">
          <div>
            <h3 class="text-lg font-medium text-gray-600 dark:text-gray-300">
              {{ freePlan.name }}
            </h3>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {{ t('web.pricing.free_tier_description') }}
            </p>
          </div>
          <span
            v-if="freePlan && isPlanCurrent(freePlan)"
            class="shrink-0 rounded-md bg-green-100 px-4 py-2 text-sm font-semibold text-green-800 dark:bg-green-900/30 dark:text-green-300">
            {{ t('web.billing.plans.current') }}
          </span>
        </div>
      </div>

      <!-- No Plans Message -->
      <div v-else-if="filteredPlans.length === 0" class="rounded-lg border border-gray-200/60 bg-gray-50/60 p-8 text-center shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-900/50">
        <p class="text-gray-600 dark:text-gray-400">
          {{ t('web.billing.plans.no_plans_available', { interval: billingInterval === 'year' ? t('web.billing.plans.yearly').toLowerCase() : t('web.billing.plans.monthly').toLowerCase() }) }}
        </p>
      </div>

      <!-- Plan Cards -->
      <div
        v-else-if="subscriptionStatus"
        class="mx-auto flex max-w-[1600px] flex-wrap justify-center gap-6">
        <div
          v-for="plan in filteredPlans"
          :key="plan.id"
          :class="[
            'flex w-full max-w-sm',
            plan.tier === 'free' ? 'order-last sm:order-none' : '',
          ]">
          <PlanCard
            :plan="plan"
            :is-current="isPlanCurrent(plan)"
            :is-recommended="isPlanRecommended(plan)"
            :is-suggested="suggestedPlanId === plan.id"
            :button-label="getButtonLabel(plan)"
            :button-disabled="isPlanButtonDisabled(plan)"
            :disabled-reason="isPlanCurrencyMismatch(plan) ? $t('web.billing.plan_unavailable_region_mismatch') : undefined"
            :is-processing="isPlanProcessing(plan)"
            @select="handlePlanSelect">
            <template
              v-if="subscribedPrice && isOtherPrice(plan, planState)"
              #action>
              <p class="text-center text-sm text-gray-700 dark:text-gray-200">
                {{ t('web.billing.plans.current_plan_label') }}
                <strong class="inline-block">{{ subscribedPrice }}</strong>
              </p>
            </template>
          </PlanCard>
        </div>
      </div>

      <!-- Cancel Subscription (shown for active paid subscriptions OR legacy customers, NOT already scheduled for cancellation) -->
      <div
        v-if="showCancelLink"
        class="text-center">
        <button
          type="button"
          @click="handleCancelSubscriptionClick"
          class="text-sm text-gray-500 underline decoration-gray-300 underline-offset-2 hover:text-gray-700 hover:decoration-gray-400 dark:text-gray-400 dark:decoration-gray-600 dark:hover:text-gray-300 dark:hover:decoration-gray-500">
          {{ t('web.billing.cancel.link_text') }}
        </button>
      </div>

      <!-- Custom Needs -->
      <CustomNeeds heading-tag="h3" />
    </div>

    <!-- Plan Change Modal (for existing subscribers) -->
    <PlanChangeModal
      :open="showPlanChangeModal"
      :org-ext-id="selectedOrg?.extid ?? ''"
      :current-plan="subscribedPlan"
      :current-plan-name="currentPlan?.name"
      :scheduled-cancel-at="scheduledCancelAt"
      :target-plan="targetPlan"
      @close="handlePlanChangeClose"
      @success="handlePlanChangeSuccess"
    />

    <!-- Cancel Subscription Modal -->
    <CancelSubscriptionModal
      :open="showCancelModal"
      :org-ext-id="selectedOrg?.extid ?? ''"
      :plan-name="currentPlanName"
      :period-end="subscriptionStatus?.current_period_end ?? null"
      @close="handleCancelModalClose"
      @success="handleCancelSuccess"
    />

    <!-- Currency Migration Modal -->
    <CurrencyMigrationModal
      :open="showCurrencyMigrationModal"
      :org-ext-id="selectedOrg?.extid ?? ''"
      :conflict="currencyConflict"
      @close="handleCurrencyMigrationClose"
      @after-leave="restoreCheckoutFocus"
      @graceful-confirmed="handleGracefulConfirmed"
      @immediate-redirect="handleImmediateRedirect"
    />
  </BillingLayout>
</template>

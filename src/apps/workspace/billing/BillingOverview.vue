<!-- src/apps/workspace/billing/BillingOverview.vue -->

<script setup lang="ts">
import { useI18n } from 'vue-i18n';
import { onBeforeRouteLeave, onBeforeRouteUpdate, useRoute, useRouter } from 'vue-router';
import { navigationAttempt } from '@/router/navigationAttempts';
import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import SettingsSkeleton from '@/shared/components/closet/SettingsSkeleton.vue';
import OIcon from '@/shared/components/icons/OIcon.vue';
import BillingLayout from '@/shared/components/layout/BillingLayout.vue';
import FederationNotification from './FederationNotification.vue';
import { useEntitlements } from '@/shared/composables/useEntitlements';
import { classifyError } from '@/schemas/errors';
import {
  BillingService,
  type BillingOverviewResponse,
  type FederationNotification as FederationNotificationData,
} from '@/services/billing.service';
import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
import { useUnsavedRouteGuard } from '@/shared/composables/useUnsavedRouteGuard';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import type { PaymentMethod } from '@/types/billing';
import { getPlanLabel, isFreePlan, isLegacyPlan } from '@/types/billing';
import type { Organization } from '@/types/organization';
import { formatDisplayDate } from '@/utils/format';
import { parseDateValue } from '@/utils/parse';
import { isAllowedBillingPortalUrl } from '@/utils/redirect';
import { useEventListener, useNow } from '@vueuse/core';
import { computed, getCurrentScope, onBeforeUnmount, onMounted, ref } from 'vue';

const { t } = useI18n();
const route = useRoute();
const router = useRouter();
const organizationStore = useOrganizationStore();

// Org extid comes from URL (e.g., /billing/:extid/overview)
const orgExtid = computed(() => route.params.extid as string);

const selectedOrg = ref<Organization | null>(null);
const paymentMethod = ref<PaymentMethod | null>(null);
const subscription = ref<BillingOverviewResponse['subscription']>(null);
const planFeatures = ref<string[]>([]);
const federationNotification = ref<FederationNotificationData | null>(null);
const portalAvailable = ref(false);
const pendingPortal = ref<{ abandoned: boolean } | null>(null);
const isOpeningPortal = computed(() => pendingPortal.value !== null);
// Best practice: Initialize loading states to `true` to prevent uninitialized
// content or empty states from briefly flashing on mount.
const isLoading = ref(true);
const error = ref('');
const success = ref('');
const overviewError = ref('');
const isLoadingOverview = ref(false);
const planHeading = ref<HTMLElement | null>(null);
const focusPlan = useRestoreFocus(planHeading);

// Billing email editing state
const isSavingBillingEmail = ref(false);
const isEditingBillingEmail = ref(false);
const billingEmailError = ref('');
const billingEmailInput = ref<HTMLInputElement | null>(null);
const billingEmailEdit = ref<HTMLButtonElement | null>(null);
const restoreBillingFocus = useRestoreFocus(() =>
  isEditingBillingEmail.value ? billingEmailInput.value : billingEmailEdit.value
);
const billingEmailForm = ref({
  email: '',
});

const currentBillingEmail = computed(() =>
  selectedOrg.value?.billing_email || selectedOrg.value?.contact_email || ''
);
const hasUnsavedBillingEmail = computed(() =>
  isEditingBillingEmail.value && billingEmailForm.value.email.trim() !== currentBillingEmail.value
);

// The destination can still be loading when the portal replies. Cancel the
// redirect even if the owner then decides to keep an unsaved email edit.
const abandonPortal = () => {
  if (pendingPortal.value) pendingPortal.value.abandoned = true;
};
onBeforeRouteLeave(abandonPortal);
onBeforeRouteUpdate(abandonPortal);
onBeforeUnmount(abandonPortal);

useUnsavedRouteGuard(hasUnsavedBillingEmail, 'web.domains.unsaved_changes_confirmation');
useUnsavedInputGuard(hasUnsavedBillingEmail);

const organizations = computed(() => organizationStore.organizations);

const {
  entitlements,
  formatEntitlement,
  initDefinitions,
} = useEntitlements(selectedOrg);

const planName = computed(() => {
  if (!selectedOrg.value?.planid) return t('web.billing.plans.free_plan');
  return getPlanLabel(selectedOrg.value.planid);
});

const hasPaidPlan = computed(() => !isFreePlan(selectedOrg.value?.planid));

const subscriptionStatus = computed(() => {
  const sub = subscription.value;
  if (!hasPaidPlan.value || !sub) return null;
  if (sub.canceled) return 'canceled';
  if (sub.past_due) return 'past_due';
  return sub.active ? 'active' : null;
});

// Back from the portal can restore this document without a router navigation.
const checkoutReturn = ref(
  route.redirectedFrom?.query.upgraded === 'true' && route.redirectedFrom.path === route.path
);
useEventListener(window, 'pageshow', (event) => {
  if (event.persisted) checkoutReturn.value = false;
});

// Only confirm the plan shown on this visit once both reads agree.
const overviewPlanId = ref<string>();
const showUpgradeSuccess = computed(() =>
  checkoutReturn.value &&
  subscriptionStatus.value === 'active' &&
  overviewPlanId.value === selectedOrg.value?.planid
);

// A scheduled cancellation stays active through period_end. Overview
// has no renewal information, so this date cannot predict a charge.
const now = useNow({ interval: 30_000 });
const currentPeriod = computed(() => {
  if (subscriptionStatus.value !== 'active') return null;
  const end = parseDateValue(subscription.value?.period_end);
  if (!end) return null;

  const remaining = end.getTime() - now.value.getTime();
  if (remaining <= 0) return null;
  return { end, days: Math.ceil(remaining / 86_400_000) };
});

// Plans shows scheduled cancellations and lets the owner reactivate.
const showManageSubscription = computed(() =>
  subscriptionStatus.value === 'active' || isLegacyPlan(selectedOrg.value?.planid ?? '')
);

// The portal endpoint is owner-only and needs a Stripe customer; hide the
// card when either is missing rather than offer a button that fails.
const canOpenPortal = computed(() =>
  portalAvailable.value && selectedOrg.value?.current_user_role === 'owner'
);

// Extract billing overview state updates to reduce complexity
const applyBillingOverview = (overview: BillingOverviewResponse) => {
  subscription.value = overview.subscription;
  overviewPlanId.value = overview.plan?.id;
  planFeatures.value = overview.plan?.features || [];
  paymentMethod.value = overview.payment_method || null;
  federationNotification.value = overview.federation_notification || null;
  portalAvailable.value = overview.portal_available === true;
};

// A failed overview does not prevent editing the workspace's billing email.
const loadBillingOverview = async () => {
  const extid = selectedOrg.value?.extid;
  if (!extid || isLoadingOverview.value) return;

  isLoadingOverview.value = true;
  try {
    applyBillingOverview(await BillingService.getOverview(extid));
    overviewError.value = '';
  } catch (err) {
    overviewError.value = classifyError(err).message || t('web.billing.overview.load_error');
  } finally {
    isLoadingOverview.value = false;
  }
};

const retryBillingOverview = async () => {
  await loadBillingOverview();
  if (!overviewError.value) await focusPlan();
};

const _formatCardBrand = (brand: string): string => brand.charAt(0).toUpperCase() + brand.slice(1);

// Billing email inline edit handlers
const handleEditBillingEmail = () => {
  billingEmailForm.value.email = currentBillingEmail.value;
  isEditingBillingEmail.value = true;
  void restoreBillingFocus();
};

const handleCancelBillingEmailEdit = () => {
  if (isSavingBillingEmail.value) return;
  billingEmailForm.value.email = currentBillingEmail.value;
  billingEmailError.value = '';
  isEditingBillingEmail.value = false;
  void restoreBillingFocus();
};

const handleSaveBillingEmail = async () => {
  if (!selectedOrg.value || isSavingBillingEmail.value) return;

  const newEmail = billingEmailForm.value.email.trim();
  if (newEmail === currentBillingEmail.value) {
    handleCancelBillingEmailEdit();
    return;
  }

  // Keep focus in the editor when the Save button becomes disabled.
  billingEmailInput.value?.focus({ preventScroll: true });
  isSavingBillingEmail.value = true;
  billingEmailError.value = '';
  success.value = '';

  try {
    // The update returns the confirmed record. A second read can fail after a successful save.
    selectedOrg.value = await organizationStore.updateOrganization(orgExtid.value, {
      billing_email: newEmail,
    });

    success.value = t('web.organizations.billing_email_updated');
    isEditingBillingEmail.value = false;
    void restoreBillingFocus();
  } catch (err) {
    const classified = classifyError(err);
    billingEmailError.value = classified.message || t('web.organizations.update_error');
    console.error('[BillingOverview] Error updating billing email:', err);
  } finally {
    isSavingBillingEmail.value = false;
  }
};

// Security (M-9): host-allowlist the API-derived URL before navigating.
const redirectToPortal = (url: string) => {
  if (isAllowedBillingPortalUrl(url)) {
    window.location.href = url;
  } else {
    error.value = t('web.billing.portal.open_error');
  }
};

// Open the Stripe Customer Portal for this organization
const handleOpenPortal = async () => {
  // A workspace switch can pause in a global guard before the update guard runs.
  const attempt = navigationAttempt(router);
  if (attempt === null || !orgExtid.value || isOpeningPortal.value) return;

  const request = { abandoned: false };
  const isCurrent = () => !request.abandoned && attempt === navigationAttempt(router);
  pendingPortal.value = request;
  error.value = '';

  try {
    const response = await BillingService.createPortalSession(orgExtid.value);
    if (isCurrent()) redirectToPortal(response.portal_url);
  } catch (err) {
    if (!isCurrent()) return;
    const classified = classifyError(err);
    error.value = classified.message || t('web.billing.portal.open_error');
    console.error('[BillingOverview] Error opening billing portal:', err);
  } finally {
    pendingPortal.value = null;
  }
};

// Handle federation notification dismissal
const handleFederationNotificationDismissed = () => {
  federationNotification.value = null;
};

const pageScope = getCurrentScope();

onMounted(async () => {
  const extid = orgExtid.value;
  const isCurrent = () => pageScope?.active === true && orgExtid.value === extid;
  try {
    await initDefinitions();
    if (!extid || !isCurrent()) return;

    // The store also updates the workspace used by the Dashboard draft.
    const org = await organizationStore.fetchOrganization(extid, isCurrent);
    if (!isCurrent()) return;
    selectedOrg.value = org;
    await loadBillingOverview();
  } catch (err) {
    if (!isCurrent()) return;
    const classified = classifyError(err);
    error.value = classified.message || t('web.billing.overview.load_error');
    console.error('[BillingOverview] Error loading billing data:', err);
  } finally {
    isLoading.value = false;
  }
});
</script>

<template>
  <BillingLayout>
    <div class="space-y-6">
      <!-- Upgrade Success Banner -->
      <div
        v-if="showUpgradeSuccess"
        class="rounded-lg border border-green-200 bg-green-50 p-4 dark:border-green-800 dark:bg-green-900/20">
        <div class="flex items-center gap-3">
          <OIcon
            collection="heroicons"
            name="check-circle"
            class="size-6 text-green-500 dark:text-green-400"
            aria-hidden="true" />
          <div>
            <p class="font-medium text-green-800 dark:text-green-300">
              {{ t('web.billing.overview.upgrade_success') }}
            </p>
            <p class="mt-1 text-sm text-green-700 dark:text-green-400">
              {{ t('web.billing.overview.upgrade_success_description') }}
            </p>
          </div>
        </div>
      </div>

      <!-- Federation Notification (cross-region subscription sync) -->
      <FederationNotification
        v-if="federationNotification?.show"
        :org-extid="orgExtid"
        :notification="federationNotification"
        @dismissed="handleFederationNotificationDismissed" />

      <!-- Error Alert -->
      <BasicFormAlerts v-if="error" :error="error" />

      <!-- Success Alert -->
      <BasicFormAlerts v-if="success" :success="success" />

      <!-- Loading State -->
      <SettingsSkeleton v-if="isLoading" />

      <!-- Empty State: No Workspaces -->
      <div v-else-if="organizations.length === 0" class="rounded-lg border border-gray-200/60 bg-white/60 p-12 text-center shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
        <OIcon
          collection="heroicons"
          name="building-office-2"
          class="mx-auto size-12 text-gray-400"
          aria-hidden="true" />
        <h3 class="mt-4 text-lg font-semibold text-gray-900 dark:text-white">
          {{ t('web.billing.overview.no_organizations_title') }}
        </h3>
        <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
          {{ t('web.billing.overview.no_organizations_description') }}
        </p>
        <div class="mt-6">
          <router-link
            :to="{ name: 'Organizations' }"
            class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-4 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 dark:bg-brand-500 dark:hover:bg-brand-400">
            <OIcon
              collection="heroicons"
              name="plus"
              class="size-4"
              aria-hidden="true" />
            {{ t('web.organizations.create_workspace') }}
          </router-link>
        </div>
      </div>

      <!-- Content -->
      <div v-else-if="selectedOrg" class="space-y-6">
        <!-- Current Plan Card -->
        <div class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <h2
              ref="planHeading"
              tabindex="-1"
              class="text-lg font-semibold text-gray-900 dark:text-white">
              {{ t('web.billing.overview.current_plan') }}
            </h2>
          </div>
          <div class="p-6">
            <div
              v-if="overviewError"
              class="mb-4 rounded-md bg-red-50 p-4 text-red-800 dark:bg-red-900 dark:text-red-100">
              <div id="billing-overview-error" role="alert">
                <p class="font-medium">
                  {{ t('web.billing.overview.load_error') }}
                </p>
                <p v-if="overviewError !== t('web.billing.overview.load_error')">
                  {{ overviewError }}
                </p>
              </div>
              <button
                type="button"
                data-testid="billing-overview-retry"
                aria-describedby="billing-overview-error"
                :aria-disabled="isLoadingOverview"
                class="mt-2 font-medium underline"
                @click="retryBillingOverview">
                {{ isLoadingOverview ? t('web.COMMON.loading') : t('web.LABELS.reload') }}
              </button>
            </div>
            <div class="flex flex-col items-start justify-between gap-3 sm:flex-row">
              <div>
                <p class="text-2xl font-bold text-gray-900 dark:text-white">
                  {{ planName }}
                </p>
                <span
                  v-if="subscriptionStatus"
                  class="mt-2 inline-block rounded-full px-2.5 py-0.5 text-xs font-medium"
                  :class="subscriptionStatus === 'active'
                    ? 'bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400'
                    : 'bg-amber-100 text-amber-800 dark:bg-amber-900/30 dark:text-amber-400'">
                  <template v-if="subscriptionStatus === 'canceled'">
                    {{ t('web.billing.subscription.canceled') }}
                  </template>
                  <template v-else-if="subscriptionStatus === 'past_due'">
                    {{ t('web.billing.subscription.past_due') }}
                  </template>
                  <template v-else>{{ t('web.billing.subscription.active') }}</template>
                </span>
                <p
                  v-if="currentPeriod"
                  class="mt-2 text-sm text-gray-600 dark:text-gray-400"
                  data-testid="billing-period-end">
                  {{ t('web.billing.currency_migration.current_period_ends') }}
                  {{ formatDisplayDate(currentPeriod.end) }}
                  <span class="text-gray-500 dark:text-gray-500">
                    ({{ currentPeriod.days }} {{ t('web.UNITS.ttl_remaining.time.day', currentPeriod.days) }})
                  </span>
                </p>
              </div>
              <router-link
                :to="{ name: 'Billing Plans', params: { extid: orgExtid } }"
                class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 dark:bg-brand-500 dark:hover:bg-brand-400">
                <OIcon
                  collection="heroicons"
                  :name="showManageSubscription ? 'cog-6-tooth' : 'arrow-up-circle'"
                  class="size-4"
                  aria-hidden="true" />
                <template v-if="!hasPaidPlan">
                  {{ t('web.billing.overview.upgrade_plan') }}
                </template>
                <template v-else-if="showManageSubscription">
                  {{ t('web.billing.overview.manage_subscription') }}
                </template>
                <template v-else>
                  {{ t('web.billing.overview.change_plan') }}
                </template>
              </router-link>
            </div>

            <!-- Plan Features -->
            <div class="mt-6 border-t border-gray-200 pt-6 dark:border-gray-700">
              <p class="mb-3 text-sm font-medium text-gray-700 dark:text-gray-300">
                {{ t('web.billing.overview.plan_features') }}
              </p>

              <!-- Loading skeleton -->
              <div v-if="isLoading" class="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <div
                  v-for="i in 4"
                  :key="i"
                  class="flex animate-pulse motion-reduce:animate-none items-center gap-2">
                  <div class="size-5 rounded-full bg-gray-200 dark:bg-gray-700"></div>
                  <div class="h-4 w-32 rounded bg-gray-200 dark:bg-gray-700"></div>
                </div>
              </div>

              <!-- Features list (i18n locale keys) -->
              <div v-else-if="planFeatures.length > 0" class="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <div
                  v-for="feature in planFeatures"
                  :key="feature"
                  class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300">
                  <OIcon
                    collection="heroicons"
                    name="check-circle"
                    class="size-5 text-green-500 dark:text-green-400"
                    aria-hidden="true" />
                  {{ t(feature) }}
                </div>
              </div>

              <!-- Fallback to entitlements if no features -->
              <div v-else-if="entitlements.length > 0" class="grid grid-cols-1 gap-2 sm:grid-cols-2">
                <div
                  v-for="ent in entitlements"
                  :key="ent"
                  class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300">
                  <OIcon
                    collection="heroicons"
                    name="check-circle"
                    class="size-5 text-green-500 dark:text-green-400"
                    aria-hidden="true" />
                  {{ formatEntitlement(ent) }}
                </div>
              </div>

              <!-- No features -->
              <div v-else class="text-sm text-gray-500 dark:text-gray-400">
                {{ t('web.billing.overview.no_entitlements') }}
              </div>
            </div>
          </div>
        </div>

        <!-- Billing Portal Card - payment method, billing details, subscription -->
        <div
          v-if="canOpenPortal"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60"
          data-testid="billing-portal-card">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white">
              {{ t('web.billing.portal.title') }}
            </h2>
          </div>
          <div class="flex flex-col gap-4 p-6 sm:flex-row sm:items-center sm:justify-between">
            <p class="text-sm text-gray-600 dark:text-gray-400">
              {{ t('web.billing.portal.description') }}
            </p>
            <button
              type="button"
              data-testid="billing-portal-btn"
              :disabled="isOpeningPortal"
              @click="handleOpenPortal"
              class="inline-flex shrink-0 items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-inset ring-gray-300 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-100 dark:ring-gray-600 dark:hover:bg-gray-600">
              <OIcon
                v-if="isOpeningPortal"
                collection="heroicons"
                name="arrow-path"
                class="size-4 animate-spin motion-reduce:animate-none"
                aria-hidden="true" />
              <OIcon
                v-else
                collection="heroicons"
                name="arrow-top-right-on-square"
                class="size-4"
                aria-hidden="true" />
              {{ isOpeningPortal ? t('web.billing.portal.redirecting') : t('web.billing.portal.open_portal') }}
            </button>
          </div>
        </div>

        <!-- Billing Contact Card - only for paid plans -->
        <div
          v-if="hasPaidPlan"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60"
          data-testid="billing-contact-card">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white">
              {{ t('web.billing.overview.billing_contact') }}
            </h2>
          </div>
          <div class="p-6">
            <div data-testid="billing-email-field">
              <label
                :for="isEditingBillingEmail ? 'billing-email' : undefined"
                class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                {{ t('web.organizations.contact_email') }}
              </label>

              <!-- Display Mode: Show email as text with Edit button -->
              <div v-if="!isEditingBillingEmail" class="mt-2 flex items-center gap-3">
                <span class="text-sm text-gray-900 dark:text-white">
                  {{ currentBillingEmail || t('web.COMMON.not_set') }}
                </span>
                <button
                  ref="billingEmailEdit"
                  type="button"
                  data-testid="billing-email-edit-btn"
                  @click="handleEditBillingEmail"
                  class="text-sm font-medium text-brand-600 hover:text-brand-500 dark:text-brand-400 dark:hover:text-brand-300">
                  {{ t('web.COMMON.word_edit') }}
                </button>
              </div>

              <!-- Edit Mode: Inline form -->
              <form
                v-else
                class="mt-2"
                @submit.prevent="handleSaveBillingEmail">
                <BasicFormAlerts
                  id="billing-email-error"
                  role="alert"
                  :error="billingEmailError" />
                <div class="flex flex-wrap items-center gap-2 sm:flex-nowrap">
                  <input
                    ref="billingEmailInput"
                    id="billing-email"
                    data-testid="billing-email-input"
                    v-model="billingEmailForm.email"
                    :readonly="isSavingBillingEmail"
                    :aria-describedby="billingEmailError ? 'billing-email-error' : undefined"
                    type="email"
                    required
                    :placeholder="t('web.organizations.contact_email')"
                    class="block w-full min-w-0 rounded-md border-gray-300 shadow-sm
                           read-only:cursor-wait focus:border-brand-500 focus:ring-brand-500
                           sm:max-w-md sm:text-sm dark:border-gray-600 dark:bg-gray-700
                           dark:text-white dark:placeholder:text-gray-400"
                    @input="billingEmailError = ''"
                    @keyup.escape="handleCancelBillingEmailEdit" />
                  <button
                    type="submit"
                    data-testid="billing-email-save-btn"
                    :disabled="isSavingBillingEmail"
                    class="rounded-md bg-brand-600 px-3 py-1.5 text-sm font-semibold text-white shadow-sm hover:bg-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-brand-500 dark:hover:bg-brand-400">
                    <span v-if="!isSavingBillingEmail">{{ t('web.COMMON.word_save') }}</span>
                    <OIcon
                      v-else
                      collection="heroicons"
                      name="arrow-path"
                      class="size-4 animate-spin motion-reduce:animate-none"
                      aria-hidden="true" />
                    <span
                      v-if="isSavingBillingEmail"
                      class="sr-only"
                      >{{ t('web.COMMON.loading') }}</span>
                  </button>
                  <button
                    type="button"
                    data-testid="billing-email-cancel-btn"
                    @click="handleCancelBillingEmailEdit"
                    :disabled="isSavingBillingEmail"
                    class="rounded-md bg-white px-3 py-1.5 text-sm font-semibold text-gray-700 shadow-sm ring-1 ring-inset ring-gray-300 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-200 dark:ring-gray-600 dark:hover:bg-gray-600">
                    {{ t('web.COMMON.word_cancel') }}
                  </button>
                </div>
              </form>

              <p class="mt-2 text-xs text-gray-500 dark:text-gray-400">
                {{ t('web.organizations.contact_email_help') }}
              </p>
            </div>
          </div>
        </div>
      </div>
    </div>
  </BillingLayout>
</template>

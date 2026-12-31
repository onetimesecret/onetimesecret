<!-- src/apps/workspace/domains/DomainIncoming.vue -->

<script setup lang="ts">
/**
 * Domain Incoming Secrets Configuration Page
 *
 * Page-level component that wires together the incoming config composable
 * and form component. Follows the DomainEmail page structure: header ->
 * entitlement gate -> form.
 */
import { useI18n } from 'vue-i18n';
import { computed, ref, watch } from 'vue';
import { useRouter, RouterLink } from 'vue-router';
import OIcon from '@/shared/components/icons/OIcon.vue';
import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
import DomainHeader from '@/apps/workspace/components/dashboard/DomainHeader.vue';
import DomainIncomingConfigForm from '@/apps/workspace/components/domains/DomainIncomingConfigForm.vue';
import SettingsSkeleton from '@/shared/components/closet/SettingsSkeleton.vue';
import SettingsCard from '@/shared/components/ui/SettingsCard.vue';
import { useDomain } from '@/shared/composables/useDomain';

import { useIncomingConfig } from '@/shared/composables/useIncomingConfig';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useTargetDomainPermissions } from '@/shared/composables/useResourcePermissions';
import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
import { useUnsavedRouteGuard } from '@/shared/composables/useUnsavedRouteGuard';
import { isOrgsIncomingSecretsEnabled } from '@/utils/features';

const { t } = useI18n();
const router = useRouter();

const props = defineProps<{
  orgid: string;
  extid: string;
}>();

// ---------------------------------------------------------------------------
// Domain data
// ---------------------------------------------------------------------------

const {
  domain: customDomainRecord,
  isLoading: domainLoading,
  error: domainError,
  initialize: initializeDomain,
} = useDomain(props.extid);

// ---------------------------------------------------------------------------
// Entitlement check
// ---------------------------------------------------------------------------

const { permission, isLoading: permissionLoading } = useTargetDomainPermissions(() => props.orgid, () => props.extid);
const bootstrapStore = useBootstrapStore();
const canManageIncoming = computed(() => permission.value?.permissions.can_manage_incoming);
const canViewDomain = computed(() => permission.value?.permissions.can_view === true);
const featureRequired = computed(() => canManageIncoming.value === false &&
  permission.value?.permissions.incoming_feature_required === true);
const billingRoute = computed(() => `/billing/${props.orgid}/plans`);
const canUpgrade = computed(() => permission.value?.membership.role === 'owner');
const incomingSecretsEnabled = computed(() => isOrgsIncomingSecretsEnabled());

// ---------------------------------------------------------------------------
// Incoming config composable
// ---------------------------------------------------------------------------

const {
  isLoading: incomingLoading,
  isInitialized,
  isSaving,
  isDeleting,
  needsReload,
  reloadReason,
  error: incomingError,
  formState,
  savedFormState,
  hasUnsavedChanges,
  maxRecipients,
  initialize: initializeIncomingConfig,
  saveConfig,
  deleteConfig,
  addRecipient,
  removeRecipient,
  discardChanges,
  updateEnabled,
} = useIncomingConfig(props.extid);

// ---------------------------------------------------------------------------
// Event handlers
// ---------------------------------------------------------------------------

// Adding a recipient, removing one, and toggling enabled are all deliberate
// actions, so they persist immediately without saving other drafts.
// Success toasts are suppressed to avoid one-per-action noise; the
// updated list is its own feedback. On failure the error surfaces and
// hasUnsavedChanges flips true, re-exposing the Save button as a retry.

const handleAddRecipient = async (email: string, name?: string) => {
  if (addRecipient(email, name)) {
    await saveConfig({ immediate: 'recipients' });
  }
};

const handleRemoveRecipient = async (index: number) => {
  removeRecipient(index);
  await saveConfig({ immediate: 'recipients' });
};

const handleUpdateEnabled = async (enabled: boolean) => {
  if (isSaving.value) return;
  updateEnabled(enabled);
  await saveConfig({ immediate: 'enabled' });
};

// ---------------------------------------------------------------------------
// Navigation
// ---------------------------------------------------------------------------

const handleBack = () => {
  const role = permission.value?.membership.role;
  const canOpenDetail = canViewDomain.value && (role === 'owner' || role === 'admin');
  router.push(canOpenDetail ? `/org/${props.orgid}/domains/${props.extid}` : '/dashboard');
};

/**
 * The domain's public homepage currently presents the incoming form.
 * Surfaced as a notice because edits here can un-ready incoming (disable,
 * remove all recipients, delete config) — the write is deliberately
 * allowed, and the public homepage then degrades to the private landing
 * page until incoming is ready again.
 */
const homepageUsesIncoming = computed(() => {
  const config = customDomainRecord.value?.homepage_config;
  return (config?.enabled ?? false) && config?.secrets_mode === 'incoming';
});

const reloadButton = ref<HTMLButtonElement | null>(null);
const reloadCount = ref(0);
watch(needsReload, (stale) => {
  if (stale) reloadButton.value?.focus();
}, { flush: 'post' });

async function reloadSettings() {
  await initializeIncomingConfig();
  // Clear component-local recipient and lifetime drafts only after a good read.
  if (!needsReload.value) reloadCount.value++;
}

// An unfinished recipient needs a warning, but only Add Recipient should submit it.
const configForm = ref<InstanceType<typeof DomainIncomingConfigForm> | null>(null);
const hasUnsavedInput = computed(() => hasUnsavedChanges.value || !!configForm.value?.hasRecipientDraft);
useUnsavedRouteGuard(hasUnsavedInput, 'web.domains.unsaved_changes_confirmation');
useUnsavedInputGuard(hasUnsavedInput);

// ---------------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------------

// The workspace router mounts a fresh page for each domain.
watch(canViewDomain, allowed => { if (allowed) void initializeDomain(); }, { immediate: true });
watch(canManageIncoming, allowed => {
  if (allowed && incomingSecretsEnabled.value) void initializeIncomingConfig();
}, { immediate: true });
</script>

<template>
  <div class="min-h-screen bg-gray-50 dark:bg-gray-900">
    <!-- Manual settings have their own Save action in the form. -->
    <div class="sticky top-[var(--stale-session-notice-height,0px)] z-30">
      <DomainHeader
        :domain="customDomainRecord"
        :has-unsaved-changes="hasUnsavedChanges"
        :orgid="props.orgid"
        external-path="/incoming"
        back-visible
        @back="handleBack" />
    </div>

    <!-- Content -->
    <div class="mx-auto max-w-4xl px-4 py-8 sm:px-6 lg:px-8">
      <!-- Loading State -->
      <SettingsSkeleton v-if="permissionLoading || domainLoading" />

      <!-- Error State -->
      <div v-else-if="domainError" class="rounded-lg bg-white p-6 shadow dark:bg-gray-800">
        <BasicFormAlerts :error="domainError.message" />
      </div>

      <!-- Feature Disabled at Install Level -->
      <div
        v-else-if="!incomingSecretsEnabled || (featureRequired && !bootstrapStore.billing_enabled)"
        class="rounded-lg border border-gray-200 bg-white p-8 text-center dark:border-gray-700 dark:bg-gray-800">
        <OIcon
          collection="heroicons"
          name="x-circle"
          class="mx-auto size-12 text-gray-400"
          aria-hidden="true" />
        <h3 class="mt-4 text-lg font-semibold text-gray-900 dark:text-white">
          {{ t('web.domains.incoming.feature_disabled') }}
        </h3>
        <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
          {{ t(incomingSecretsEnabled ? 'incoming.feature_disabled_description' : 'web.domains.incoming.feature_disabled_description') }}
        </p>
      </div>

      <!-- Upgrade Required: org plan lacks incoming_secrets entitlement -->
      <div
        v-else-if="featureRequired"
        class="rounded-lg border border-gray-200 bg-white p-8 text-center dark:border-gray-700 dark:bg-gray-800">
        <OIcon
          collection="heroicons"
          name="sparkles"
          class="mx-auto size-12 text-gray-400"
          aria-hidden="true" />
        <h3 class="mt-4 text-lg font-semibold text-gray-900 dark:text-white">
          {{ t('incoming.upgrade_required_title') }}
        </h3>
        <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
          {{ t(canUpgrade ? 'web.domains.incoming.upgrade_to_configure' : 'web.domains.entitlement_required_member') }}
        </p>
        <RouterLink
          v-if="canUpgrade"
          :to="billingRoute"
          class="mt-4 inline-flex items-center gap-1 text-sm font-medium text-brand-600 hover:text-brand-500 dark:text-brand-400 dark:hover:text-brand-300">
          {{ t('web.billing.invoices.view_plans') }}
          <OIcon
            collection="heroicons"
            name="arrow-right"
            class="size-4"
            aria-hidden="true" />
        </RouterLink>
      </div>

      <!-- Access Denied: user lacks manage_org capability (has plan, but not owner) -->
      <div
        v-else-if="canManageIncoming !== true"
        class="rounded-lg border border-gray-200 bg-white p-8 text-center dark:border-gray-700 dark:bg-gray-800">
        <OIcon
          collection="heroicons"
          name="lock-closed"
          class="mx-auto size-12 text-gray-400"
          aria-hidden="true" />
        <h3 class="mt-4 text-lg font-semibold text-gray-900 dark:text-white">
          {{ t('web.domains.incoming.access_denied') }}
        </h3>
        <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
          {{ t(canManageIncoming === undefined ? 'web.organizations.access_unconfirmed_notice' : 'web.domains.incoming.access_denied_description') }}
        </p>
      </div>

      <!-- Incoming Secrets Configuration Form -->
      <SettingsCard
        v-else
        icon="inbox-arrow-down"
        :title="t('web.domains.incoming.title')">
        <div class="space-y-6">
          <!-- Homepage coupling notice: this domain's public homepage presents
               the incoming form, so un-readying incoming degrades it -->
          <div
            v-if="homepageUsesIncoming"
            class="flex items-start gap-3 rounded-md bg-amber-50 px-4 py-3 dark:bg-amber-900/20"
            data-testid="homepage-incoming-coupling-notice">
            <OIcon
              collection="heroicons"
              name="information-circle"
              class="mt-0.5 size-5 shrink-0 text-amber-500 dark:text-amber-400"
              aria-hidden="true" />
            <p class="text-sm text-amber-800 dark:text-amber-200">
              {{ t('web.domains.homepage.homepage_uses_incoming_warning') }}
            </p>
          </div>

          <!-- Incoming config loading -->
          <SettingsSkeleton
            v-if="!isInitialized && (incomingLoading || !incomingError)"
            :heading="false" />

          <div v-else-if="!isInitialized" class="space-y-3">
            <BasicFormAlerts :error="incomingError?.message" />
            <button
              type="button"
              class="btn-secondary"
              data-testid="incoming-retry"
              @click="initializeIncomingConfig()">
              {{ t('web.domains.incoming.retry') }}
            </button>
          </div>
          <fieldset
            v-else
            :disabled="needsReload || incomingLoading"
            class="min-w-0">
            <DomainIncomingConfigForm
              :key="reloadCount"
              ref="configForm"
              :form-state="formState"
              :saved-form-state="savedFormState"
              :is-loading="incomingLoading"
              :is-saving="isSaving"
              :is-deleting="isDeleting"
              :needs-reload="needsReload"
              :has-unsaved-changes="hasUnsavedChanges"
              :max-recipients="maxRecipients"
              :error="needsReload ? undefined : incomingError?.message"
              :orgid="props.orgid"
              :domain-passphrase-required="customDomainRecord?.brand?.passphrase_required === true"
              @save="saveConfig"
              @delete="deleteConfig"
              @discard="discardChanges"
              @add-recipient="handleAddRecipient"
              @remove-recipient="handleRemoveRecipient"
              @update:passphrase-required="formState.passphrase_required = $event"
              @update:max-ttl="formState.max_ttl = $event"
              @update:memo-label="formState.memo_label = $event"
              @update:memo-prompt="formState.memo_prompt = $event"
              @update:memo-required="formState.memo_required = $event"
              @update:enabled="handleUpdateEnabled" />
          </fieldset>
          <div v-if="needsReload" class="space-y-3">
            <p id="incoming-changed" role="alert">
              {{ reloadReason === 'recipients'
                ? t('web.domains.incoming.recipient_conflict')
                : t('web.domains.incoming.delete_conflict') }}
            </p>
            <BasicFormAlerts v-if="incomingError" :error="incomingError.message" />
            <button
              ref="reloadButton"
              type="button"
              class="btn-secondary"
              data-testid="incoming-reload"
              aria-describedby="incoming-changed"
              :disabled="incomingLoading"
              @click="reloadSettings">
              {{ t('web.domains.incoming.reload_settings') }}
            </button>
          </div>
        </div>
      </SettingsCard>
    </div>
  </div>
</template>

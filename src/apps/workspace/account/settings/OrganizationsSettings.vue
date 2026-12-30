<!-- src/apps/workspace/account/settings/OrganizationsSettings.vue -->

<!--
  Organizations list page - workspace feature for managing organizations.
  Uses WorkspaceLayout via route meta (not BillingLayout).
-->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import CreateOrganizationModal from '@/apps/workspace/components/organizations/CreateOrganizationModal.vue';
  import { useWorkspaceLabels } from '@/apps/workspace/composables/useWorkspaceLabels';
  import ListSkeleton from '@/shared/components/closet/ListSkeleton.vue';
  import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
  import { useEntitlements } from '@/shared/composables/useEntitlements';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { useNotificationsStore } from '@/shared/stores/notificationsStore';
  import { useOrganizationStore } from '@/shared/stores/organizationStore';
  import type { Organization } from '@/types/organization';
  import { getPlanLabel, isLegacyPlan } from '@/types/billing';
  import axios from 'axios';
  import { computed, onMounted, ref } from 'vue';
  import { useRouter } from 'vue-router';

  const { t } = useI18n();
  const router = useRouter();
  const organizationStore = useOrganizationStore();
  const bootstrapStore = useBootstrapStore();
  const notifications = useNotificationsStore();

  // Best practice: Initialize loading states to `true` to prevent uninitialized
  // content or empty states from briefly flashing on mount.
  const isLoading = ref(true);
  const loadFailed = ref(false);
  const pageTitle = ref<HTMLElement | null>(null);
  const focusTitle = useRestoreFocus(pageTitle);
  const showCreateModal = ref(false);
  const createTrigger = ref<HTMLButtonElement | null>(null);
  const restoreCreateFocus = useRestoreFocus(createTrigger, showCreateModal);
  // objid of the org whose "Make default" request is in flight
  const pendingDefaultObjid = ref<string | null>(null);

  /**
   * Check if billing is enabled
   */
  const billingEnabled = computed(() => bootstrapStore.billing_enabled);

  /**
   * Check if an organization has a paid plan
   * Paid = planid exists and doesn't start with "free"
   */
  const hasPaidPlan = (org: Organization): boolean => {
    if (!org.planid) return false;
    return !org.planid.toLowerCase().startsWith('free');
  };

  /**
   * Get display-friendly plan name for an organization
   */
  const getOrgPlanName = (org: Organization): string => {
    if (!org.planid) return t('web.billing.plans.free_plan');
    return getPlanLabel(org.planid);
  };

  // Use the first organization to check entitlements for single-org users
  const primaryOrg = computed(() => organizationStore.organizations[0] || null);
  const primaryOrgRef = computed(() => primaryOrg.value);
  const { can, ENTITLEMENTS } = useEntitlements(primaryOrgRef);

  // Filter out default orgs for individual plan users (future plan-gating logic)
  const visibleOrganizations = computed(
    () =>
      // For now, show all orgs. In future, filter by:
      // - User's plan (hide default org for individual plans)
      // - User's role (show only orgs where user is owner/admin)
      organizationStore.organizations
  );

  const hasOrganizations = computed(() => visibleOrganizations.value.length > 0);
  const { workspaceLabel } = useWorkspaceLabels(visibleOrganizations);

  /**
   * Determine if user can create multiple organizations based on entitlements.
   * Uses entitlement-based framework instead of hardcoded plan checks.
   */
  const canCreateMultipleOrgs = computed(() =>
    can(ENTITLEMENTS.MANAGE_ORGS)
  );

  const loadOrganizations = async () => {
    isLoading.value = true;
    try {
      await organizationStore.refreshDirectory();
      loadFailed.value = false;
    } catch {
      // The shared store keeps its last list on failure. Its names may be stale.
      loadFailed.value = true;
    } finally {
      isLoading.value = false;
    }
  };

  const reloadOrganizations = async () => {
    if (isLoading.value) return;
    await loadOrganizations();
    if (!loadFailed.value) await focusTitle();
  };

  onMounted(loadOrganizations);

  const handleCreateOrganization = () => {
    showCreateModal.value = true;
  };

  const handleOrganizationCreated = (orgExtid: string) => {
    showCreateModal.value = false;
    // Navigate to the new organization's settings (using extid for URL)
    router.push(`/org/${orgExtid}`);
  };

  const handleManageOrganization = (org: Organization) => {
    // IMPORTANT: Always use extid (not id) for URL paths
    router.push(`/org/${org.extid}`);
  };

  /**
   * Make `org` this user's default. The server also selects it for the
   * session; the store moves the badge and makes it current in this tab.
   */
  const handleMakeDefault = async (org: Organization, event: MouseEvent) => {
    if (pendingDefaultObjid.value) return;
    const action = event.currentTarget;
    const name = workspaceLabel(org);
    pendingDefaultObjid.value = org.objid;
    try {
      const result = await organizationStore.setDefaultOrganization(org);
      const saved = visibleOrganizations.value.find(
        (item) => item.objid === org.objid && item.is_current_user_default
      );
      // A badge replaces the button even if another tab made the same
      // choice. Only move focus if the user is still on the button.
      if (saved && document.activeElement === action) {
        document.getElementById(`org-link-${saved.extid}`)?.focus();
      }
      if (result.changedElsewhere || result.unavailable) {
        notifications.show(
          result.changedElsewhere
            ? t('web.organizations.make_default_changed')
            : t('web.organizations.make_default_unavailable', { name }),
          'info',
          'top'
        );
        return;
      }
      // Another session may have changed the default before the list refreshed.
      if (!saved) return;
      notifications.show(
        t('web.organizations.make_default_success', { name: workspaceLabel(saved) }),
        'success',
        'top'
      );
    } catch (error) {
      // Signed out while the change waited its turn; nothing to report.
      if (axios.isCancel(error)) return;
      console.error('[OrganizationsSettings] Error setting default organization:', error);
      notifications.show(
        organizationStore.defaultUnconfirmed
          ? t('web.organizations.make_default_unconfirmed')
          : t('web.organizations.make_default_error', { name }),
        'error',
        'top'
      );
    } finally {
      pendingDefaultObjid.value = null;
    }
  };
</script>

<template>
  <div class="mx-auto max-w-4xl px-4 py-8 sm:px-6 lg:px-8">
    <!-- Page Header -->
    <div class="mb-8">
      <div class="flex items-center justify-between">
        <div>
          <h1
            ref="pageTitle"
            tabindex="-1"
            class="text-xl font-medium text-gray-900 dark:text-white">
            {{ t('web.organizations.manage_organizations') }}
          </h1>
          <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
            {{ t('web.organizations.page_description_short') }}
          </p>
        </div>
        <!--
          Organization CTA Logic:
          - Show "+ Create Organization" button ONLY when user has existing organizations
          - Show "+ Create First Organization" button ONLY in empty state (no organizations)
          - This prevents both CTAs from appearing simultaneously and provides contextual action based on user state
        -->
        <button
          v-if="!isLoading && !loadFailed && hasOrganizations && canCreateMultipleOrgs"
          ref="createTrigger"
          @click="handleCreateOrganization"
          class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-brand-600 dark:bg-brand-500 dark:hover:bg-brand-400">
          <OIcon
            collection="heroicons"
            name="plus"
            class="size-4"
            aria-hidden="true" />
          {{ t('web.organizations.create_workspace') }}
        </button>
      </div>
    </div>

    <div class="space-y-8">
      <!-- Organizations List -->
      <section
        class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
        <div class="p-6">
          <!-- Keep Reload mounted during a retry so a second failure preserves focus. -->
          <div v-if="loadFailed">
            <BasicFormAlerts
              id="organizations-load-error"
              role="alert"
              :error="t('web.organizations.fetch_organizations_error')" />
            <button
              type="button"
              aria-describedby="organizations-load-error"
              :aria-disabled="isLoading"
              class="font-medium text-brand-600 underline dark:text-brand-400"
              @click="reloadOrganizations">
              {{ isLoading ? t('web.COMMON.loading') : t('web.LABELS.reload') }}
            </button>
          </div>

          <ListSkeleton v-else-if="isLoading" />

          <!-- Organizations List -->
          <div
            v-else-if="hasOrganizations"
            class="space-y-4"
            data-testid="organizations-list">
            <div
              v-for="org in visibleOrganizations"
              :key="org.objid"
              :data-testid="`org-card-${org.extid}`"
              class="rounded-lg border border-gray-200/60 bg-white/60 p-4 shadow-sm backdrop-blur-sm transition-colors hover:border-brand-300 dark:border-gray-700/60 dark:bg-gray-800/60 dark:hover:border-brand-600">
              <!-- Header row: Name + badges -->
              <div class="flex items-start justify-between">
                <div class="min-w-0 flex-1">
                  <!--
                    The heading wraps the button, not the reverse: a button's
                    children are presentational, so a heading inside it is not
                    exposed as one. h2 sits directly under the page h1.
                  -->
                  <h2 class="text-base font-medium">
                    <button
                      type="button"
                      :id="`org-link-${org.extid}`"
                      @click="handleManageOrganization(org)"
                      class="group flex items-center gap-2 text-left"
                      :data-testid="`org-link-${org.extid}`">
                      <span
                        class="text-gray-900 group-hover:text-brand-600 dark:text-white dark:group-hover:text-brand-400"
                        data-testid="org-name">
                        {{ workspaceLabel(org) }}
                      </span>
                      <OIcon
                        collection="heroicons"
                        name="chevron-right"
                        class="size-4 text-gray-400 transition-transform group-hover:translate-x-0.5 group-hover:text-brand-500"
                        aria-hidden="true" />
                    </button>
                  </h2>
                  <p
                    v-if="org.description"
                    class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                    {{ org.description }}
                  </p>
                </div>
                <div class="ml-4 flex shrink-0 items-center gap-2">
                  <!-- Early Supporter badge for legacy plans -->
                  <span
                    v-if="org.planid && isLegacyPlan(org.planid)"
                    class="inline-flex items-center rounded bg-amber-100 px-1.5 py-0.5 text-xs font-semibold uppercase tracking-wide text-amber-700 dark:bg-amber-900/50 dark:text-amber-300">
                    {{ t('web.organizations.early_supporter_badge') }}
                  </span>
                  <!-- Pro badge for other paid plans -->
                  <span
                    v-else-if="hasPaidPlan(org)"
                    class="inline-flex items-center rounded bg-brand-100 px-1.5 py-0.5 text-xs font-semibold uppercase tracking-wide text-brand-700 dark:bg-brand-900/50 dark:text-brand-300">
                    {{ t('web.organizations.paid_badge') }}
                  </span>
                  <!--
                    This user's default (is_current_user_default), not the
                    owner's auto-created workspace (is_default), which reads
                    true on someone else's default workspace too.
                    Keep the action mounted during the refresh so the temporary
                    flag change cannot drop keyboard focus before a retry.
                  -->
                  <span
                    v-if="
                      org.is_current_user_default &&
                        !organizationStore.defaultUnconfirmed &&
                        pendingDefaultObjid !== org.objid
                    "
                    :data-testid="`org-default-badge-${org.extid}`"
                    class="inline-flex items-center rounded-full bg-blue-50 px-2 py-1 text-xs font-medium text-blue-700 dark:bg-blue-900/20 dark:text-blue-400">
                    {{ t('web.organizations.default') }}
                  </span>
                  <button
                    v-else
                    type="button"
                    :aria-disabled="pendingDefaultObjid !== null"
                    :aria-busy="pendingDefaultObjid === org.objid"
                    :aria-label="
                      t('web.organizations.make_default_label', { name: workspaceLabel(org) })
                    "
                    :data-testid="`org-make-default-${org.extid}`"
                    class="inline-flex items-center rounded-md px-2 py-1 text-xs font-medium
                      text-gray-600 ring-1 ring-gray-300 ring-inset hover:bg-gray-50
                      focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2
                      focus-visible:outline-brand-600 aria-disabled:cursor-not-allowed
                      aria-disabled:opacity-50 dark:text-gray-300 dark:ring-gray-600
                      dark:hover:bg-gray-700"
                    @click="handleMakeDefault(org, $event)">
                    {{ t('web.organizations.make_default') }}
                  </button>
                </div>
              </div>

              <!-- Stats row: Plan, Members, Domains -->
              <div class="mt-3 flex flex-wrap items-center gap-4 text-sm">
                <!-- Plan (links to billing if enabled) -->
                <router-link
                  v-if="billingEnabled && org.extid"
                  :to="`/billing/${org.extid}/overview`"
                  class="inline-flex items-center gap-1.5 text-gray-500 hover:text-brand-600 dark:text-gray-400 dark:hover:text-brand-400"
                  @click.stop>
                  <OIcon
                    collection="heroicons"
                    name="credit-card"
                    class="size-4"
                    aria-hidden="true" />
                  <span>{{ getOrgPlanName(org) }}</span>
                </router-link>
                <span
                  v-else
                  class="inline-flex items-center gap-1.5 text-gray-500 dark:text-gray-400">
                  <OIcon
                    collection="heroicons"
                    name="credit-card"
                    class="size-4"
                    aria-hidden="true" />
                  <span>{{ getOrgPlanName(org) }}</span>
                </span>

                <router-link
                  v-if="org.extid"
                  :to="`/org/${org.extid}/members`"
                  class="inline-flex items-center gap-1.5 text-gray-500 hover:text-brand-600 dark:text-gray-400 dark:hover:text-brand-400"
                  @click.stop>
                  <OIcon
                    collection="heroicons"
                    name="users"
                    class="size-4"
                    aria-hidden="true" />
                  <span>{{ t('web.organizations.member_count', { count: org.member_count ?? 1 }) }}</span>
                </router-link>

                <!-- Domains (links to org settings page, domains tab is default) -->
                <router-link
                  v-if="org.extid"
                  :to="`/org/${org.extid}`"
                  class="inline-flex items-center gap-1.5 text-gray-500 hover:text-brand-600 dark:text-gray-400 dark:hover:text-brand-400"
                  @click.stop>
                  <OIcon
                    collection="heroicons"
                    name="globe-alt"
                    class="size-4"
                    aria-hidden="true" />
                  <span>{{
                    t('web.organizations.domain_count', { count: org.domain_count ?? 0 })
                  }}</span>
                </router-link>
              </div>
            </div>
          </div>

          <!--
            Empty State. Not the first-run path its copy suggests: /orgs is
            owner-only (handleOrgRoleRequirement), so a user who owns no org is
            redirected with a notice before this mounts. It renders only when
            the refetch above disagrees with the list the guard saw: the last
            owned workspace was deleted elsewhere, for example.
            Opening /orgs to users with no org, so this becomes their way to
            create one, is an access decision, not a UI fix (#4566).
          -->
          <div
            v-else
            class="py-12 text-center">
            <OIcon
              collection="ph"
              name="building-office-bold"
              class="mx-auto size-12 text-gray-400"
              aria-hidden="true" />
            <h2 class="mt-2 text-sm font-semibold text-gray-900 dark:text-white">
              {{ t('web.organizations.no_organizations') }}
            </h2>
            <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
              {{ t('web.organizations.no_organizations_description') }}
            </p>
            <div class="mt-6">
              <button
                ref="createTrigger"
                @click="handleCreateOrganization"
                class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-brand-600 dark:bg-brand-500 dark:hover:bg-brand-400">
                <OIcon
                  collection="heroicons"
                  name="plus"
                  class="size-4"
                  aria-hidden="true" />
                {{ t('web.organizations.create_first_organization') }}
              </button>
            </div>
          </div>
        </div>
      </section>
    </div>

    <!-- Create Organization Modal -->
    <CreateOrganizationModal
      :open="showCreateModal"
      @close="showCreateModal = false"
      @after-leave="restoreCreateFocus"
      @created="handleOrganizationCreated" />
  </div>
</template>

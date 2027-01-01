<!-- src/apps/workspace/account/settings/OrganizationSettings.vue -->

<script setup lang="ts">
  import DomainsTable from '@/apps/workspace/components/domains/DomainsTable.vue';
  import MembersTable from '@/apps/workspace/components/members/MembersTable.vue';
  import SecretActivityTable from '@/apps/workspace/components/organizations/SecretActivityTable.vue';
  import SharingPolicyForm from '@/apps/workspace/components/organizations/SharingPolicyForm.vue';
  import { preloadDomainAdd } from '@/apps/workspace/domains/loadDomainAdd';
  import type { OrganizationPermissions } from '@/schemas/api/account/responses/permissions';
  import { classifyError } from '@/schemas/errors';
  import { BillingService } from '@/services/billing.service';
  import ListSkeleton from '@/shared/components/closet/ListSkeleton.vue';
  import SettingsSkeleton from '@/shared/components/closet/SettingsSkeleton.vue';
  import BasicFormAlerts from '@/shared/components/forms/BasicFormAlerts.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import CopyButton from '@/shared/components/ui/CopyButton.vue';
  import ConfirmDialog from '@/shared/components/modals/ConfirmDialog.vue';
  import EmptyState from '@/shared/components/ui/EmptyState.vue';
  import TableSkeleton from '@/shared/components/closet/TableSkeleton.vue';
  import { useDomainsManager } from '@/shared/composables/useDomainsManager';
  import { useEntitlements } from '@/shared/composables/useEntitlements';
  import { useContactUrl } from '@/shared/composables/useFooterConfig';
  import { useOrgPermissions } from '@/shared/composables/useOrgPermissions';
  import { useOrganizationPermissionLookup, useResourcePermissions } from '@/shared/composables/useResourcePermissions';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { useUnsavedInputGuard } from '@/shared/composables/useUnsavedInputGuard';
  import { useUnsavedRouteGuard } from '@/shared/composables/useUnsavedRouteGuard';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { useMembersStore } from '@/shared/stores/membersStore';
  import { type InvitationChange, useOrganizationStore } from '@/shared/stores/organizationStore';
  import type { Subscription } from '@/types/billing';
  import {
    getPlanLabel,
    getSubscriptionStatusLabel,
    isFreePlan,
    isLegacyPlan,
  } from '@/types/billing';
  import type {
    CreateInvitationPayload,
    Organization,
    OrganizationInvitation,
    OrganizationRole,
    UpdateOrganizationPayload,
  } from '@/types/organization';
  import {
    INVITATION_STATUSES,
    effectiveInvitationStatus,
    invitationStatusLabelKey,
  } from '@/types/organization';
  import { isOrgsAuditLogsEnabled, isOrgsSsoEnabled } from '@/utils/features';
  import { formatDisplayDateTime } from '@/utils/format';
  import { parseDateValue } from '@/utils/parse';
  import { useConfirmDialog, useNow } from '@vueuse/core';
  import { isAxiosError, isCancel } from 'axios';
  import { storeToRefs } from 'pinia';
  import { SsoService } from '@/services/sso.service';
  import { computed, nextTick, onBeforeUnmount, onMounted, ref, shallowRef, watch } from 'vue';
  import { useI18n } from 'vue-i18n';
  import { useRoute, useRouter } from 'vue-router';
  import { z } from 'zod';

  type TabType =
    | 'general'
    | 'members'
    | 'domains'
    | 'subscription'
    | 'sso'
    | 'activity'
    | 'sharing';

  // URL tab names map to internal tab names
  // URL: members -> internal: members (team kept as backwards-compat alias)
  // URL: settings -> internal: general
  // URL: subscription -> internal: subscription (billing kept as backwards-compat alias)
  // URL: sso -> internal: sso
  // URL: activity -> internal: activity
  // URL: sharing -> internal: sharing
  const URL_TO_TAB: Record<string, TabType> = {
    members: 'members',
    team: 'members', // backwards compatibility for old URLs
    domains: 'domains',
    subscription: 'subscription',
    billing: 'subscription', // backwards compatibility for old URLs
    settings: 'general',
    sso: 'sso',
    activity: 'activity',
    sharing: 'sharing',
  };

  const TAB_TO_URL: Record<TabType, string> = {
    members: 'members',
    domains: 'domains',
    subscription: 'subscription',
    general: 'settings',
    sso: 'sso',
    activity: 'activity',
    sharing: 'sharing',
  };

  const props = withDefaults(
    defineProps<{
      initialTab?: TabType;
    }>(),
    {
      initialTab: 'domains',
    }
  );

  const { t } = useI18n();
  const { contactUrl, contactUrlIsExternal } = useContactUrl();
  const route = useRoute();
  const router = useRouter();
  const organizationStore = useOrganizationStore();
  const membersStore = useMembersStore();

  // Reactive clock so expiry-derived display (invitation status badge + countdown)
  // refreshes on its own instead of going stale until the next user action. Ticks
  // coarsely — these values change on a minute/hour scale, not per frame.
  const now = useNow({ interval: 30_000 });

  const orgId = computed(() => route.params.extid as string);

  // Resolve initial tab from route param or prop.
  //
  // Only the INSTANCE flag is applied here — it's the one gate knowable
  // synchronously from the bootstrap snapshot. A deep link to /activity on an
  // install with ORGS_AUDIT_LOGS_ENABLED=false would otherwise seat
  // activeTab='activity' with no matching tab or panel until onMounted's three
  // awaits resolve and checkInitialTabRedirect() fires. Nothing is painted in
  // that window today — isLoading starts true so the skeleton covers the
  // content area, and the tab bar is v-if'd on `organization`, which is still
  // null — but guarding here removes the invalid state rather than leaving it
  // to depend on that await ordering. SSO actions use the permissions returned for each domain.
  //
  // Calls isOrgsAuditLogsEnabled() rather than the orgAuditLogsFeatureEnabled
  // computed below — that binding is declared later and is still in its TDZ
  // when this runs during setup.
  const resolveInitialTab = (): TabType => {
    const urlTab = route.params.tab as string | undefined;
    if (urlTab && URL_TO_TAB[urlTab]) {
      const resolved = URL_TO_TAB[urlTab];
      if (resolved === 'activity' && !isOrgsAuditLogsEnabled()) {
        return props.initialTab;
      }
      return resolved;
    }
    return props.initialTab;
  };
  const organization = ref<Organization | null>(null);

  /**
   * The billing-overview endpoint is not the subscription endpoint, so the
   * object assembled in loadBilling is a `Subscription` in shape only. The
   * overview carries a single `period_end` (an epoch-seconds string) and no
   * period start, and neither period field is read by this component or
   * handed to a child. They are widened to `Date | null` so the synthesis
   * does not have to invent one: before, an absent `period_end` produced
   * `new Date(0)` and a non-numeric one produced an Invalid Date.
   */
  type OverviewSubscription = Omit<Subscription, 'current_period_start' | 'current_period_end'> & {
    current_period_start: Date | null;
    current_period_end: Date | null;
  };

  const subscription = ref<OverviewSubscription | null>(null);
  const invitations = ref<OrganizationInvitation[]>([]);

  /**
   * UX Principle: Optimize for frequency of use
   *
   * Tab order and default selection follow the principle that the most frequently
   * performed actions should require the fewest clicks. The tab bar, in order:
   *
   *   1. Domains    - Most frequent: managing sender domains for platform operators
   *   2. Members    - Team management: invite members, manage roles, review team
   *   3. SSO        - Only with ORGS_SSO_ENABLED; configured once, rarely touched
   *   4. Activity   - Unless ORGS_AUDIT_LOGS_ENABLED=false; the org's secret activity
   *   5. Sharing    - Owner only: the organization's sharing controls; set once
   *   6. Settings   - Rare: set-and-forget details, membership help or deletion. Always last.
   *
   * Domains is the default tab (props.initialTab), which saves a click for the
   * most common workflow. Subscription has no tab: it is a view of this page
   * reached at /org/:extid/subscription (the header plan chip links there).
   *
   * This aligns with Fitts's Law corollary: reduce interaction cost for frequent
   * actions, accept higher cost for infrequent ones.
   */
  // Delegated actions are also available without the full organization settings.
  const { fetchAllPermissions } = useResourcePermissions();
  const targetPermissions = ref<OrganizationPermissions | null>(null);
  const checkingDomainPermissions = ref(false);
  let permissionRequest = 0;
  const refreshTargetPermissions = async () => {
    const target = orgId.value;
    const request = ++permissionRequest;
    checkingDomainPermissions.value = true;
    const result = await fetchAllPermissions();
    if (request === permissionRequest && stillViewing(target)) {
      targetPermissions.value = result?.organizations.find(org => org.extid === target) ?? null;
      checkingDomainPermissions.value = false;
    }
  };
  const fetchOrganizationPermissions = useOrganizationPermissionLookup();
  // Undefined while loading; null when the server could not confirm access.
  const canManageInvitations = ref<boolean | null>();
  // A tab switch rebuilds the list, but the outcome belongs to the invitation.
  // Replace the map on loss of access so in-flight callbacks can only update
  // the old map. Only the freshly authorized rows supply addresses and times.
  const resendResults = ref(new Map<string, 'success' | 'error'>());
  let previousPendingIds: OrganizationInvitation['id'][] = [];
  watch(canManageInvitations, (allowed) => {
    if (allowed === false || allowed === null) {
      resendResults.value = new Map();
      previousPendingIds = [];
    }
  });
  let invitationVisit = 0;
  const clearInvitationAccess = (permission?: false) => {
    invitationVisit++;
    canManageInvitations.value = permission;
    invitations.value = [];
    showInviteForm.value = false;
    inviteSubmitError.value = '';
    inviteDraftNotice.value = '';
    inviteGeneralError.value = '';
  };
  const regularMember = computed(() => targetPermissions.value?.membership.role === 'member');
  const assignableRoles = computed<OrganizationRole[]>(() =>
    (targetPermissions.value?.assignable_roles ?? ['member']) as OrganizationRole[]
  );
  const canUseOrgSettings = computed(() => {
    const org = organization.value;
    if (!org || regularMember.value || (org.extid && org.extid !== orgId.value)) return false;
    return org.current_user_role === 'owner' || org.current_user_role === 'admin';
  });
  const selectedTab = ref<TabType>(resolveInitialTab());
  const activeTab = computed(() => {
    if (selectedTab.value === 'sso' && isOrgsSsoEnabled()) return 'sso';
    return regularMember.value || (organization.value && !canUseOrgSettings.value)
      ? 'members' : selectedTab.value;
  });

  // Switch tabs and mirror the choice in the URL (no new history entry). The
  // route lists :tab in meta.keepMountedAcrossParams, so this navigation keeps
  // this instance: no refetch, and handleTabKeydown's focus() lands on the
  // live tab. It stays a router navigation so router.currentRoute names the
  // tab on screen for everything that reads it (the org switcher's 'same'
  // target, links to a tab, Back/Forward).
  //
  // No-op once unmounted: `route` is the app-wide current route, so an
  // onMounted continuation resuming after the user left (checkInitialTabRedirect
  // after its awaits) would otherwise navigate the NEXT page.
  let isUnmounted = false;
  const stillViewing = (target: string) => !isUnmounted && orgId.value === target;
  const stillViewingInvitations = (target: string, visit: number) =>
    stillViewing(target) && visit === invitationVisit;
  onBeforeUnmount(() => {
    isUnmounted = true;
  });
  const setActiveTab = (tab: TabType) => {
    if (isUnmounted || (!canUseOrgSettings.value && tab !== 'members' && tab !== 'sso')) return;
    selectedTab.value = tab;
    // Dropping a query or fragment would remount the view and discard the form.
    router.replace({
      params: { ...route.params, tab: TAB_TO_URL[tab] },
      query: route.query,
      hash: route.hash,
    });
  };

  // Seat the tab a route's :tab segment names. An absent or unknown segment
  // gets the default tab, as on mount (resolveInitialTab). Entitlement-gated
  // tabs the user can't access bounce to 'domains', URL included. So does
  // 'sharing' for anyone but the owner. Who the owner is isn't known until
  // the organization has loaded, so a route naming 'sharing' before then is
  // seated as on mount and left to checkInitialTabRedirect(). A reload after
  // a save keeps the organization on screen, so the gate applies as usual.
  // NOTE: 'activity' has two distinct gates on different axes:
  //  - instance flag OFF (ORGS_AUDIT_LOGS_ENABLED=false) → tab is absent
  //    entirely, so deep links bounce to the default tab here;
  //  - entitlement missing → tab stays reachable and renders an inline
  //    upgrade notice, so it is deliberately NOT entitlement-gated here.
  const showRouteTab = (urlTab: string | undefined) => {
    const resolved = urlTab ? URL_TO_TAB[urlTab] : undefined;
    if (!resolved) {
      selectedTab.value = props.initialTab;
      return;
    }
    const ownerUnknown = isLoading.value && !organization.value;
    if (
      (resolved === 'sso' && !isOrgsSsoEnabled()) ||
      (resolved === 'activity' && !orgAuditLogsFeatureEnabled.value) ||
      (resolved === 'sharing' && !ownerUnknown && !showSharingTab.value)
    ) {
      setActiveTab('domains');
      return;
    }
    selectedTab.value = resolved;
  };

  // A :tab change on this org keeps this instance mounted: our own
  // setActiveTab, Back/Forward between tabs, and links to another tab (the
  // user menu's Activity item). Seat the tab the route now names. Any other
  // route (another org, another page) remounts or replaces this view, and its
  // tab must not be gated with this org's permissions.
  const mountedExtid = route.params.extid;
  watch(
    () => route.params.tab,
    (newTab) => {
      if (route.params.extid !== mountedExtid) return;
      showRouteTab(newTab as string | undefined);
    }
  );

  // Domains management
  const {
    isLoading: isLoadingDomains,
    records: domainRecords,
    recordCount: domainCount,
    error: domainsError,
    refreshRecords: refreshDomains,
  } = useDomainsManager();

  // Best practice: Initialize loading states to `true` to prevent uninitialized
  // content, empty states, or gated upgrade notices from briefly flashing on mount.
  const isLoading = ref(true);
  const pendingSave = shallowRef<UpdateOrganizationPayload>();
  const isSaving = computed(() => !!pendingSave.value);
  const isLoadingBilling = ref(false);
  // Billing email editing has been moved to BillingOverview.vue
  const error = ref('');
  const success = ref('');
  const orgNotFound = ref(false);

  // Plan data from billing overview
  const planName = ref<string>('');
  const planFeatures = ref<string[]>([]);

  const showInviteForm = ref(false);
  const inviteButton = ref<HTMLButtonElement | null>(null);
  const inviteEmail = ref<HTMLInputElement | null>(null);
  const inviteSubmitError = ref('');
  const inviteDraftNotice = ref('');
  const emptyInvitation = (): CreateInvitationPayload => ({ email: '', role: 'member' });
  const inviteFormData = ref(emptyInvitation());
  const inviteErrors = ref<Record<string, string>>({});
  const inviteGeneralError = ref('');
  const { pendingInvitationActions, invitationFinished } = organizationStore;
  const isInviting = computed(() => pendingInvitationActions.has(orgId.value));

  const resetInviteForm = () => {
    inviteFormData.value = emptyInvitation();
    inviteErrors.value = {};
  };

  const focusInviteControl = (control: HTMLElement | null) => {
    control?.focus({ preventScroll: true });
    // Rendering the alert can push even an already focused input out of view.
    control?.scrollIntoView?.({ block: 'center', behavior: 'instant' });
  };

  const setInviteFormOpen = async (open: boolean, moveFocus = true) => {
    showInviteForm.value = open;
    inviteSubmitError.value = '';
    inviteDraftNotice.value = '';
    if (!open) resetInviteForm();
    if (!moveFocus) return;
    await nextTick();
    focusInviteControl(open ? inviteEmail.value : inviteButton.value);
  };

  const bootstrapStore = useBootstrapStore();
  const { billing_enabled } = storeToRefs(bootstrapStore);
  const billingEnabled = computed(() => billing_enabled.value ?? false);

  // Entitlements - formatEntitlement uses API-driven i18n keys
  const { entitlements, can, formatEntitlement, isStandaloneMode, initDefinitions, ENTITLEMENTS } =
    useEntitlements(organization);

  const sortedEntitlements = computed(() =>
    [...entitlements.value].sort((a, b) => formatEntitlement(a).localeCompare(formatEntitlement(b)))
  );

  const ssoDomains = computed(() => isOrgsSsoEnabled() && !checkingDomainPermissions.value
    ? targetPermissions.value?.domains.filter(domain => domain.permissions.can_manage_sso === true) ?? []
    : []);
  const ssoDomainIds = computed(() => new Set(ssoDomains.value.map(domain => domain.extid)));
  const incomingDomainIds = computed(() => new Set(checkingDomainPermissions.value ? [] :
    targetPermissions.value?.domains.filter(d => d.permissions.can_manage_incoming).map(d => d.extid)));
  const ssoAccessUnconfirmed = computed(() => !targetPermissions.value ||
    targetPermissions.value.domains.some(domain => domain.permissions.can_manage_sso === undefined));
  const showSsoTab = computed(() => isOrgsSsoEnabled() &&
    (canUseOrgSettings.value || ssoDomains.value.length > 0 || activeTab.value === 'sso'));
  const showMembersTab = computed(() => canUseOrgSettings.value || activeTab.value === 'members' ||
    targetPermissions.value?.permissions.can_manage_invitations === true);

  // Instance-level Secret Activity flag (default ON; ORGS_AUDIT_LOGS_ENABLED=false
  // turns it off). Distinct axis from the audit_logs ENTITLEMENT below:
  //  - flag OFF  → the Activity tab and panel are excluded entirely (unlike the
  //    SSO tab, which can explain a membership denial);
  //  - flag ON + entitlement missing → tab visible, panel shows upgrade notice.
  const orgAuditLogsFeatureEnabled = computed(() => isOrgsAuditLogsEnabled());

  // Secret Activity (audit trail) — gates the panel CONTENT only, never the
  // tab. Mirrors the backend contract (list_secret_activity.rb): the materialized
  // membership entitlements are plan ∩ role, and audit_logs sits in the
  // admin tier — so a plain member is 403'd server-side even on an entitled
  // plan. org.entitlements in the API payload is the PLAN-level set, so the
  // role must be checked separately here or members mount the table and land
  // in a generic error state.
  const isAuditRoleAllowed = computed(() =>
    ['owner', 'admin'].includes(organization.value?.current_user_role ?? '')
  );
  const canViewAuditLogs = computed(() => {
    if (!organization.value) return false;
    return isAuditRoleAllowed.value && can(ENTITLEMENTS.AUDIT_LOGS);
  });

  // Role-based gate: only owners and admins can add new domains (mirrors
  // route guard `requireDomainAdminRole` and backend check). Hides the UI
  // affordance so members don't see a dead-end link.
  const { canCreateDomain } = useOrgPermissions(organization);

  const isOwner = computed(() => organization.value?.current_user_role === 'owner');
  const canEditSharingPolicy = computed(() => isOwner.value &&
    targetPermissions.value?.permissions.can_manage_settings === true);
  // The Sharing tab and its panel exist only for an owner who can edit the
  // controls of the organization on screen.
  const showSharingTab = computed(() => canUseOrgSettings.value && canEditSharingPolicy.value &&
    !!organization.value?.sharing_policy && organization.value.extid === orgId.value);
  const hasDomains = computed(() => (organization.value?.domain_count ?? 0) > 0);

  // Delete guardrails mirrored from Onetime::Operations::Org::Delete. The
  // server refuses either case regardless; pre-disabling just stops the user
  // from walking through the confirm dialog only to be turned away.
  //
  // `active_subscription` is the wire name for the server's LIVENESS answer
  // (`Organization#billing_live?`), read from the org's stored
  // subscription_status — no Stripe call here or on the server. It is WIDER
  // than "actively billing": past_due and unpaid count too, because a
  // delinquent subscription is still charging the card and the server refuses
  // the delete on all of them. Missing on an older payload normalizes to false
  // (schema), which leaves the button live and defers to the server's refusal
  // rather than locking the owner out.
  const hasActiveSubscription = computed(() => organization.value?.active_subscription === true);
  const deleteBlocked = computed(() => hasDomains.value || hasActiveSubscription.value);

  const membersMatch = computed(() => membersStore.currentOrgExtid === orgId.value);
  const membersReady = computed(() => membersMatch.value && membersStore.isInitialized);

  const {
    isRevealed: isDeleteRevealed,
    reveal: revealDelete,
    confirm: confirmDelete,
    cancel: cancelDelete,
  } = useConfirmDialog();

  const handleDeleteOrganization = async () => {
    // The button is disabled in these states; this guards the programmatic
    // path so the confirm dialog can never open on a delete the server will
    // refuse.
    if (deleteBlocked.value) return;

    const target = orgId.value;
    const settingsRoute = route.name;
    const { isCanceled } = await revealDelete();
    if (isCanceled || !stillViewing(target)) return;

    try {
      await organizationStore.deleteOrganization(target);
      // Back can reopen the deleted workspace in a new settings instance.
      // Navigate by the live route, but only reset this instance's form.
      if (route.name !== settingsRoute || route.params.extid !== target) return;
      if (!isUnmounted) handleCancel();
      router.push('/dashboard');
    } catch (err) {
      if (!stillViewing(target)) return;
      const classified = classifyError(err);
      error.value = classified.message || t('web.organizations.delete_error');
      console.error('[OrganizationSettings] Error deleting organization:', err);
    }
  };

  // SSO status per domain — populated on-demand when SSO tab is shown
  interface DomainSsoStatus {
    configured: boolean;
    enabled: boolean;
  }
  const domainSsoStatus = ref<Record<string, DomainSsoStatus>>({});
  let ssoVisit = 0;

  const loadDomainSsoStatus = async (refreshPermissions = false) => {
    const visit = ++ssoVisit;
    const target = orgId.value;
    domainSsoStatus.value = {};
    if (refreshPermissions) await refreshTargetPermissions();
    if (visit !== ssoVisit || !stillViewing(target) || activeTab.value !== 'sso') return;
    await Promise.allSettled(ssoDomains.value.map(async domain => {
      const { record } = await SsoService.getConfigForDomain(domain.extid);
      if (visit === ssoVisit && stillViewing(target) && activeTab.value === 'sso') {
        domainSsoStatus.value[domain.extid] = { configured: record !== null, enabled: record?.enabled === true };
      }
    }));
  };

  // Form data
  const formData = ref({
    display_name: '',
    description: '',
    contact_email: '',
  });

  const resetForm = (org: Organization, name = org.display_name) => {
    formData.value = {
      display_name: name,
      description: org.description || '',
      contact_email: org.contact_email || '',
    };
  };

  const handleCancel = () => {
    pendingSave.value = undefined;
    if (organization.value) resetForm(organization.value);
  };

  // A tab switch must not unmount Sharing before it reports the saved policy.
  const sharingForm = ref<InstanceType<typeof SharingPolicyForm> | null>(null);
  const mountSharing = computed(() => activeTab.value === 'sharing' || sharingForm.value?.saving);

  const syncSavedSettings = (updated: Organization) => {
    if (!stillViewing(updated.extid)) return;

    // Keep local edits, including a return to the original name during a save.
    const edited = isSaving.value || formData.value.display_name !== organization.value?.display_name;
    organization.value = updated;
    resetForm(updated, edited ? formData.value.display_name : updated.display_name);
  };

  // A save from an earlier visit can finish after this editor loads. Use
  // its result for Cancel and change detection, even if the next save fails.
  watch(() => organizationStore.lastSettingsSave, (saved) => {
    if (saved && saved.extid === organization.value?.extid && !isLoading.value) {
      syncSavedSettings(saved);
    }
  });

  const isDirty = computed(() => {
    if (!organization.value) return false;
    return (
      formData.value.display_name !== organization.value.display_name ||
      formData.value.description !== (organization.value.description || '') ||
      formData.value.contact_email !== (organization.value.contact_email || '')
    );
  });

  // Typing the original name while a rename is pending is also an edit.
  const hasUnsavedName = computed(() => isDirty.value || isSaving.value);
  useUnsavedRouteGuard(hasUnsavedName, 'web.domains.unsaved_changes_confirmation');
  useUnsavedInputGuard(hasUnsavedName);

  // Clear success banner when user starts editing again
  watch(
    formData,
    () => {
      if (success.value && isDirty.value) {
        success.value = '';
      }
    },
    { deep: true }
  );

  const hasPaidPlan = computed(() => !isFreePlan(organization.value?.planid));

  // Legacy plan detection for grandfathered Early Supporter customers
  const isLegacyCustomer = computed(() =>
    organization.value?.planid ? isLegacyPlan(organization.value.planid) : false
  );

  const loadOrganization = async () => {
    const target = orgId.value;
    isLoading.value = true;
    error.value = '';
    orgNotFound.value = false;
    try {
      const org = await organizationStore.fetchOrganization(target, () => stillViewing(target));
      if (!stillViewing(target)) return;
      organization.value = org;
      resetForm(org);
    } catch (err) {
      if (!stillViewing(target)) return;
      organization.value = null;
      const classified = classifyError(err);
      // A known member can still see the invitation decision without the roster.
      if (classified.code === 403 && (activeTab.value === 'members' || activeTab.value === 'sso') && targetPermissions.value) return;
      if (classified.code === 404) {
        orgNotFound.value = true;
        error.value = t('web.organizations.not_found');
      } else {
        error.value = classified.message || t('web.organizations.load_error');
      }
      console.error('[OrganizationSettings] Error loading organization:', err);
    } finally {
      if (orgId.value === target) isLoading.value = false;
    }
  };

  const isTemporaryListFailure = (err: unknown, code: string | number | null) =>
    (isAxiosError(err) && !err.response && !isCancel(err)) ||
    (typeof code === 'number' && code >= 500);

  // The parallel roster read may predate an acceptance. A missing
  // invitation could also have been revoked, so ask for the roster once.
  const reconcileRoster = (records: OrganizationInvitation[]) => {
    if (!previousPendingIds.length) return;
    const currentIds = new Set(records.map(row => row.id));
    const disappeared = previousPendingIds.some(id => !currentIds.has(id));
    previousPendingIds = [];
    if (disappeared && !membersStore.loadFailed) refreshMembers();
  };

  // A send can finish while the list fetched on returning to Members is still in flight.
  let invitationRequest = 0;
  const loadInvitations = async (retryTransient = false): Promise<void> => {
    if (!canManageInvitations.value) return;
    const request = ++invitationRequest;
    const target = orgId.value;
    const visit = invitationVisit;
    try {
      const records = await organizationStore.fetchInvitations(target);
      if (request !== invitationRequest) return;
      if (stillViewingInvitations(target, visit) && canManageInvitations.value) {
        // The store also updates its array when mutations finish on other pages.
        invitations.value = [...records];
        reconcileRoster(records);
      }
    } catch (err) {
      if (!stillViewingInvitations(target, visit)) return;
      const { code } = classifyError(err);
      if (code === 403) {
        clearInvitationAccess(false);
      } else if (request === invitationRequest) {
        // A confirmed resend can outlive a temporary list failure. Retry
        // only the read, once, while this visit still owns the request.
        if (retryTransient && isTemporaryListFailure(err, code)) {
          return loadInvitations();
        }
        invitations.value = [];
        console.error('[OrganizationSettings] Error loading invitations:', err);
      }
    }
  };

  const refreshInvitations = async () => {
    const target = orgId.value;
    const visit = invitationVisit;
    const record = await fetchOrganizationPermissions(target);
    if (!stillViewingInvitations(target, visit)) return;
    canManageInvitations.value = record?.permissions.can_manage_invitations ?? null;
    await loadInvitations();
  };

  const loadMembers = async () => {
    try {
      await membersStore.fetchMembers(orgId.value);
    } catch {
      // The store exposes the failure to the Members panel. Invitations load separately.
    }
  };

  // A roster request started before an invitation was accepted can still
  // return the old rows. Let an in-flight member change or verification finish
  // before fetching again, so the table stays disabled during the change.
  let queuedRosterOrg: string | undefined;
  const refreshMembers = () => {
    if (!canUseOrgSettings.value) return;
    if (membersMatch.value && membersStore.loading) {
      queuedRosterOrg = orgId.value;
      return;
    }
    void loadMembers();
  };

  watch(() => membersStore.loading, (loading) => {
    if (loading || !queuedRosterOrg) return;
    const target = queuedRosterOrg;
    queuedRosterOrg = undefined;
    // A failed read already offers Retry.
    if (target === orgId.value && activeTab.value === 'members' && membersReady.value) {
      refreshMembers();
    }
  });

  const membersHeading = ref<HTMLElement | null>(null);
  const membersRetry = ref<HTMLButtonElement | null>(null);
  const focusMembers = useRestoreFocus(() => membersRetry.value ?? membersHeading.value);
  const viewMembers = async () => {
    setActiveTab('members');
    await nextTick();
    membersHeading.value?.focus();
  };

  const retryMembers = async () => {
    if (membersStore.loading || !canUseOrgSettings.value) return;
    await loadMembers();
    await focusMembers();
  };

  const loadBilling = async () => {
    if (!billingEnabled.value) return;

    isLoadingBilling.value = true;
    try {
      if (organization.value?.extid) {
        const overview = await BillingService.getOverview(organization.value.extid);

        // Convert API response to Subscription type
        if (overview.subscription && overview.plan) {
          subscription.value = {
            id: overview.subscription.id,
            org_id: organization.value.objid,
            plan_type: overview.plan.tier as any,
            status: overview.subscription.status as any,
            teams_limit: overview.plan.limits.teams || 0,
            teams_used: 0, // Teams removed from usage data for 0.24; will be re-added
            total_members_per_org_limit: overview.plan.limits.total_members_per_org || 0,
            billing_interval: overview.plan.interval as any,
            // See OverviewSubscription above for why both read the same value.
            current_period_start: parseDateValue(overview.subscription.period_end), // Placeholder
            current_period_end: parseDateValue(overview.subscription.period_end),
            cancel_at_period_end: overview.subscription.canceled,
            created_at: new Date(),
            updated_at: new Date(),
          };
          // Store plan name and features for display
          planName.value = overview.plan.name || '';
          planFeatures.value = overview.plan.features || [];
        } else {
          subscription.value = null;
          planName.value = '';
          planFeatures.value = [];
        }
      } else {
        subscription.value = null;
      }
    } catch (err) {
      console.error('[OrganizationSettings] Error loading billing:', err);
    } finally {
      isLoadingBilling.value = false;
    }
  };

  const applyRename = (updated: Organization, submittedName: string) => {
    if (!organization.value || updated.extid !== orgId.value) {
      error.value = t('web.organizations.update_error');
      return;
    }

    // Only this form's fields belong to the rename. Replacing the Sharing
    // policy resets its editor, even when the policy itself hasn't changed.
    const draft = formData.value.display_name;
    organization.value = {
      ...organization.value,
      display_name: updated.display_name,
      description: updated.description,
    };
    resetForm(organization.value, draft === submittedName ? updated.display_name : draft);
    if (!isDirty.value) success.value = t('web.organizations.update_success');
  };

  const handleSave = async () => {
    if (!organization.value || !isDirty.value || isSaving.value) return;

    const target = orgId.value;
    const payload = { display_name: formData.value.display_name };
    pendingSave.value = payload;
    error.value = '';
    success.value = '';

    try {
      const updated = await organizationStore.updateOrganization(target, payload);
      if (pendingSave.value === payload && stillViewing(target)) {
        applyRename(updated, payload.display_name);
      }
    } catch (err) {
      if (pendingSave.value !== payload || !stillViewing(target)) return;
      const classified = classifyError(err);
      error.value = classified.message || t('web.organizations.update_error');
      console.error('[OrganizationSettings] Error updating organization:', err);
    } finally {
      if (pendingSave.value === payload) pendingSave.value = undefined;
    }
  };

  const handleInvitationSent = async (
    submitted: CreateInvitationPayload,
    visit: number,
    focusTarget: () => HTMLElement | null
  ) => {
    const draft = inviteFormData.value;
    const unchanged = draft.email === submitted.email && draft.role === submitted.role;
    if (visit !== invitationVisit) {
      // The draft survives tab switches. Leave the new visit's form and focus alone.
      if (unchanged) resetInviteForm();
    } else if (unchanged) {
      void setInviteFormOpen(false, focusTarget() !== null);
      success.value = t('web.organizations.invitations.invite_sent');
    } else {
      inviteDraftNotice.value = t('web.organizations.invitations.sent_with_draft', {
        email: submitted.email,
        role: t(`web.organizations.invitations.roles.${submitted.role}`),
      });
      await nextTick();
      focusInviteControl(focusTarget());
    }

    if (activeTab.value === 'members') await loadInvitations();
  };

  const handleInviteFailure = (err: unknown) => {
    const classified = classifyError(err);
    if (classified.code === 403) {
      clearInvitationAccess(false);
      return;
    }
    inviteSubmitError.value =
      classified.message || t('web.organizations.invitations.invite_error');
    if (classified.details?.error_key === 'api.organizations.invitations.errors.user_already_member') {
      refreshMembers();
      void loadInvitations();
    }
  };

  const invitationActionKey = (id: string) => `${orgId.value}:${id}`;

  const failureOutcome = (err: unknown) => classifyError(err).code === 403 ? 'forbidden' : 'error';

  // Keep the lock through the refresh, even if another page takes over.
  // A store reset can discard the ticket while the request is in flight.
  const runInvitation = async (
    change: InvitationChange,
    write: () => Promise<unknown>,
    onSuccess: () => Promise<void>,
    onError: (err: unknown) => void | Promise<void>
  ) => {
    const target = orgId.value;
    const key = change.action === 'send' ? target : invitationActionKey(change.id);
    const ticket = Symbol();
    pendingInvitationActions.set(key, ticket);
    try {
      try {
        await write();
      } catch (err) {
        if (pendingInvitationActions.get(key) !== ticket) return;
        if (stillViewing(target)) await onError(err);
        else await invitationFinished.trigger({ target, change, outcome: failureOutcome(err) });
        return;
      }
      if (pendingInvitationActions.get(key) !== ticket) return;
      if (stillViewing(target)) await onSuccess();
      else await invitationFinished.trigger({ target, change, outcome: 'success' });
    } finally {
      if (pendingInvitationActions.get(key) === ticket) pendingInvitationActions.delete(key);
    }
  };

  const handleInviteMember = async (event: SubmitEvent) => {
    if (isInviting.value || !canManageInvitations.value) return;

    inviteErrors.value = {};
    inviteSubmitError.value = '';
    inviteGeneralError.value = '';
    inviteDraftNotice.value = '';
    success.value = '';
    const target = orgId.value;
    const email = inviteEmail.value;
    const focusTarget = () => {
      if (!email || email !== inviteEmail.value) return null;
      const active = document.activeElement;
      // Disabling Send can leave focus on the page body. Respect a move elsewhere.
      if (active === document.body || active === event.submitter) return email;
      return active instanceof HTMLElement && email.form?.contains(active) ? active : null;
    };
    const visit = invitationVisit;
    const draft = inviteFormData.value;
    const submitted = { ...draft };
    await runInvitation(
      { action: 'send' },
      () => organizationStore.createInvitation(target, submitted),
      async () => {
        if (inviteFormData.value === draft) await handleInvitationSent(submitted, visit, focusTarget);
      },
      async (err) => {
        if (visit !== invitationVisit) return;
        if (err instanceof z.ZodError) {
          err.issues.forEach((issue) => {
            const field = issue.path[0] as string;
            inviteErrors.value[field] = issue.message;
          });
        } else {
          handleInviteFailure(err);
        }
        await nextTick();
        focusInviteControl(focusTarget());
      }
    );
  };

  type InvitationAction = 'resend' | 'revoke';
  const handleInvitationUpdated = async (
    action: InvitationAction,
    id: string,
    { target, visit }: { target: string; visit: number }
  ) => {
    if (!stillViewing(target) || activeTab.value !== 'members') return;
    // A revoked invitation no longer has a row for its confirmation.
    if (action === 'revoke' && visit === invitationVisit) {
      success.value = t('web.organizations.invitations.revoke_success');
    }
    await loadInvitations(action === 'resend');
    // A newer list request can supersede this one. Don't unlock a revoked row
    // while that newer response is still pending.
    if (action === 'revoke' && stillViewing(target)) {
      invitations.value = invitations.value.filter(invitation => invitation.id !== id);
    }
  };

  // VueUse removes this listener with the page. If the sender is gone,
  // only the currently authorized Members view can reconcile the reply.
  invitationFinished.on(async ({ target, change, outcome }) => {
    if (!stillViewing(target) || activeTab.value !== 'members' || !canManageInvitations.value) return;
    if (outcome === 'forbidden') {
      clearInvitationAccess(false);
      return;
    }
    if (change.action === 'resend') {
      resendResults.value.set(change.id, outcome);
    } else if (outcome === 'error') {
      inviteGeneralError.value = change.action === 'send'
        ? t('web.organizations.invitations.invite_error')
        : t('web.organizations.invitations.revoke_error');
    }
    if (outcome !== 'success') return;
    if (change.action === 'send') {
      await loadInvitations();
    } else {
      await handleInvitationUpdated(change.action, change.id, { target, visit: invitationVisit });
    }
  });

  const updateInvitation = async (action: InvitationAction, id: string) => {
    // aria-disabled keeps keyboard focus on the button. Block both actions here.
    const key = invitationActionKey(id);
    if (!canManageInvitations.value || pendingInvitationActions.has(key)) return;
    const results = resendResults.value;
    results.delete(id);
    const target = orgId.value;
    const visit = invitationVisit;
    inviteGeneralError.value = '';
    success.value = '';
    await runInvitation(
      { action, id },
      () => action === 'resend'
        ? organizationStore.resendInvitation(target, id)
        : organizationStore.revokeInvitation(target, id),
      async () => {
        if (action === 'resend') results.set(id, 'success');
        await handleInvitationUpdated(action, id, { target, visit });
      },
      (err) => {
        if (results !== resendResults.value) return;
        if (action === 'revoke' && visit !== invitationVisit) return;
        if (classifyError(err).code === 403) {
          clearInvitationAccess(false);
        } else if (action === 'resend') {
          results.set(id, 'error');
        } else {
          inviteGeneralError.value = t('web.organizations.invitations.revoke_error');
        }
      }
    );
  };

  const formatTimeRemaining = (expiresAt: number, nowMs: number = Date.now()): string => {
    const remaining = expiresAt - Math.floor(nowMs / 1000);

    if (remaining <= 0) {
      return t('web.organizations.invitations.status.expired');
    }

    const days = Math.floor(remaining / 86400);
    const hours = Math.floor((remaining % 86400) / 3600);

    if (days > 0) {
      return t('web.organizations.invitations.expires_in_days', { days });
    } else if (hours > 0) {
      return t('web.organizations.invitations.expires_in_hours', { hours });
    } else {
      return t('web.organizations.invitations.expires_soon');
    }
  };

  /** Tailwind badge classes keyed to an invitation's effective status. */
  const invitationStatusBadgeClass = (status: string): string => {
    switch (status) {
      case INVITATION_STATUSES.ACCEPTED:
        return 'bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400';
      case INVITATION_STATUSES.DECLINED:
        return 'bg-red-100 text-red-800 dark:bg-red-900/30 dark:text-red-400';
      case INVITATION_STATUSES.PENDING:
        return 'bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400';
      // 'revoked' is deleted server-side today so it never reaches here, but keep
      // it explicit for symmetry with LOCALIZED_INVITATION_STATUSES.
      case 'revoked':
      case INVITATION_STATUSES.EXPIRED:
      default:
        return 'bg-gray-100 text-gray-700 dark:bg-gray-700 dark:text-gray-300';
    }
  };

  /**
   * Invitation rows decorated with their expiry-aware display fields. Resolving
   * the effective status once per row here (rather than in each template binding)
   * avoids recomputing it, and reading `now` makes every derived field — status
   * badge and countdown — refresh on the clock tick, so a pending invitation that
   * lapses while the tab stays open updates on its own instead of showing a stale
   * "Pending" badge.
   */
  const decoratedInvitations = computed(() => {
    const nowMs = now.value.getTime();
    return invitations.value.map((invitation) => {
      const status = effectiveInvitationStatus(invitation.status, invitation.expires_at, nowMs);
      const labelKey = invitationStatusLabelKey(status);
      return {
        invitation,
        statusLabel: labelKey ? t(labelKey) : status,
        statusBadgeClass: invitationStatusBadgeClass(status),
        timeRemaining: formatTimeRemaining(invitation.expires_at, nowMs),
        resendResult: resendResults.value.get(invitation.id),
        updating: pendingInvitationActions.has(invitationActionKey(invitation.id)),
      };
    });
  });

  // Raw 'pending' status, NOT the expiry-aware effective status: a lapsed
  // invitation stays pending on the backend until cleanup, so a row can read
  // "Expired" in its badge while still counting here — intentional.
  const pendingInvitationCount = computed(
    () => invitations.value.filter((inv) => inv.status === 'pending').length
  );

  const checkInitialTabRedirect = () => {
    // Redirect away from unavailable SSO, activity and sharing tabs.
    // 'activity' is entitlement-exempt (deep links land; the panel swaps in an
    // upgrade notice when unentitled). Its instance-flag clause below is
    // unreachable in practice — resolveInitialTab() rejects a flag-off
    // /activity deep link synchronously during setup, and showRouteTab()
    // bounces navigations that keep this instance — so it stands as defense
    // in depth against a future path that seats activeTab without passing
    // either gate.
    if (
      (activeTab.value === 'sso' && !isOrgsSsoEnabled()) ||
      (activeTab.value === 'activity' && !orgAuditLogsFeatureEnabled.value) ||
      (activeTab.value === 'sharing' && !showSharingTab.value)
    ) {
      setActiveTab('domains');
    }
  };

  const loadInitialTabData = async () => {
    if (activeTab.value === 'members') {
      refreshMembers();
      await loadInvitations();
    } else if (activeTab.value === 'domains') {
      await refreshDomains();
    } else if (activeTab.value === 'subscription' && billingEnabled.value) {
      await loadBilling();
    } else if (activeTab.value === 'sso') {
      await loadDomainSsoStatus();
    }
  };

  const loadPage = async () => {
    const target = orgId.value;
    organizationStore.enterOrganizationSettings(target);
    isLoading.value = true;
    await refreshTargetPermissions();
    if (!stillViewing(target)) return;
    canManageInvitations.value = targetPermissions.value?.permissions.can_manage_invitations ?? null;

    // A delegate's permissions already identify the organization and accessible
    // domains. The separate organization detail endpoint can require api_access.
    if (regularMember.value) {
      organization.value = null;
      isLoading.value = false;
      await loadInitialTabData();
      return;
    }

    await initDefinitions();
    if (!stillViewing(target)) return;
    await loadOrganization();
    if (!stillViewing(target) || error.value) return;
    checkInitialTabRedirect();
    await loadInitialTabData();
  };

  onMounted(loadPage);

  watch(
    () => canCreateDomain.value && (activeTab.value === 'domains' || activeTab.value === 'sso'),
    (showAddDomain) => {
      if (showAddDomain) preloadDomainAdd();
    },
    { immediate: true }
  );

  // Per-tab lazy loads on tab switch. 'activity' has no case here on purpose:
  // its panel is v-if'd on the active tab, so SecretActivityTable mounts on
  // activation and fetches its own first page (refetching fresh on each visit —
  // desirable for an audit trail).
  watch(activeTab, async (newTab, oldTab) => {
    if (isLoading.value) return;
    // Keep only IDs across visits, including a quick switch during the next read.
    if (oldTab === 'members' && invitations.value.length) {
      previousPendingIds = invitations.value.map(row => row.id);
    }
    clearInvitationAccess();
    ssoVisit++;
    if (newTab === 'members') {
      refreshMembers();
      await refreshInvitations();
    } else if (newTab === 'domains') {
      // Row actions use the current target-domain permission on each visit.
      await Promise.all([refreshDomains(), refreshTargetPermissions()]);
    } else if (newTab === 'subscription' && !subscription.value && billingEnabled.value) {
      await loadBilling();
    } else if (newTab === 'sso') {
      await loadDomainSsoStatus(true);
    }
  });

  // An org change (/org/A/domains -> /org/B/domains) does not reach this
  // watcher today: :extid is not in the route's meta.keepMountedAcrossParams,
  // so App.vue's routeViewKey changes and a fresh instance mounts, whose
  // onMounted loads org B. This watcher only acts if :extid changes while
  // this instance stays mounted: it then reloads the org (which updates
  // currentOrganization in the store) and the active tab's data.
  watch(orgId, (newOrgId, oldOrgId) => {
    if (newOrgId && newOrgId !== oldOrgId) {
      clearInvitationAccess();
      previousPendingIds = [];
      resendResults.value = new Map();
      resetInviteForm();
      ssoVisit++;
      targetPermissions.value = null;
      domainSsoStatus.value = {};
      organization.value = null;
      pendingSave.value = undefined;
      error.value = '';
      success.value = '';
      orgNotFound.value = false;
      return loadPage();
    }
  });

  // The tabs the user can open, in tab-bar order. 'activity' is included
  // whenever the instance flag is on: even unentitled users can open it (the
  // panel shows the upgrade prompt), so it must stay keyboard-reachable. When
  // the flag is off the tab doesn't render at all.
  const navigableTabs = computed<TabType[]>(() => {
    const tabs: TabType[] = [];
    if (canUseOrgSettings.value) tabs.push('domains');
    if (showMembersTab.value) tabs.push('members');
    if (showSsoTab.value) tabs.push('sso');
    if (!canUseOrgSettings.value) return tabs;
    if (orgAuditLogsFeatureEnabled.value) tabs.push('activity');
    if (showSharingTab.value) tabs.push('sharing');
    tabs.push('general');
    return tabs;
  });

  // Roving tabindex: the one tab in the page's Tab sequence, and the tab the
  // arrow keys move from. It is the active tab, except on the subscription
  // view, which has no tab: there the first tab stands in, so the tab list
  // stays reachable by keyboard while no tab is selected.
  const rovingTab = computed<TabType>(() =>
    navigableTabs.value.includes(activeTab.value) ? activeTab.value : navigableTabs.value[0]
  );

  // Keyboard navigation for tabs (WCAG 2.1 AA)
  const handleTabKeydown = (e: KeyboardEvent) => {
    const tabs = navigableTabs.value;
    const currentIndex = tabs.indexOf(rovingTab.value);

    switch (e.key) {
      case 'ArrowRight':
      case 'ArrowDown':
        e.preventDefault();
        setActiveTab(tabs[(currentIndex + 1) % tabs.length]);
        nextTick(() => document.getElementById(`org-tab-${activeTab.value}`)?.focus());
        break;
      case 'ArrowLeft':
      case 'ArrowUp':
        e.preventDefault();
        setActiveTab(tabs[(currentIndex - 1 + tabs.length) % tabs.length]);
        nextTick(() => document.getElementById(`org-tab-${activeTab.value}`)?.focus());
        break;
      case 'Home':
        e.preventDefault();
        setActiveTab(tabs[0]);
        nextTick(() => document.getElementById(`org-tab-${tabs[0]}`)?.focus());
        break;
      case 'End':
        e.preventDefault();
        setActiveTab(tabs[tabs.length - 1]);
        nextTick(() => document.getElementById(`org-tab-${tabs[tabs.length - 1]}`)?.focus());
        break;
    }
  };
</script>

<template>
  <div class="mx-auto max-w-4xl px-4 py-8 sm:px-6 lg:px-8">
    <div class="space-y-6">
      <!-- Page Header -->
      <div class="flex items-center justify-between">
        <div class="flex items-center gap-3">
          <router-link
            :to="canUseOrgSettings ? '/orgs' : '/dashboard'"
            class="flex items-center gap-2 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200"
            :title="organization?.display_name || targetPermissions?.display_name || t('web.organizations.title')">
            <OIcon
              collection="heroicons"
              name="arrow-left"
              class="size-5 shrink-0"
              aria-hidden="true" />
            <h1 class="m-0 truncate text-base font-medium text-gray-900 sm:text-xl dark:text-white">
              {{ organization?.display_name || targetPermissions?.display_name || t('web.COMMON.loading') }}
            </h1>
          </router-link>
        </div>
        <router-link
          v-if="organization && billingEnabled && canUseOrgSettings"
          :to="`/org/${organization.extid}/subscription`"
          class="inline-flex items-center gap-1.5 rounded-full border border-gray-200 bg-white px-3 py-1 text-xs font-medium text-gray-600 hover:border-gray-300 hover:text-gray-900 dark:border-gray-600 dark:bg-gray-800 dark:text-gray-400 dark:hover:border-gray-500 dark:hover:text-gray-200"
          data-testid="org-subscription-chip">
          <OIcon
            collection="heroicons"
            name="credit-card"
            class="size-3.5"
            aria-hidden="true" />
          {{
            organization.planid
              ? getPlanLabel(organization.planid)
              : t('web.billing.plans.free_plan')
          }}
        </router-link>
      </div>

      <!-- Tabs: Domains, Members, SSO (conditional), Activity (conditional),
           Sharing (owner only), Settings -->
      <div
        v-if="!isLoading && !orgNotFound && (organization || targetPermissions)"
        class="border-b border-gray-200 dark:border-gray-700">
        <nav
          role="tablist"
          aria-orientation="horizontal"
          aria-label="Organization settings tabs"
          class="-mb-px flex flex-wrap gap-x-4 sm:gap-x-8"
          @keydown="handleTabKeydown">
          <!-- Domains tab -->
          <button
            v-if="canUseOrgSettings"
            id="org-tab-domains"
            role="tab"
            :aria-selected="activeTab === 'domains'"
            :tabindex="rovingTab === 'domains' ? 0 : -1"
            aria-controls="org-panel-domains"
            data-testid="org-tab-domains"
            @click="setActiveTab('domains')"
            :class="[
              'border-b-2 px-1 py-4 text-sm font-medium whitespace-nowrap',
              activeTab === 'domains'
                ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
                : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
            ]">
            {{ t('web.organizations.tabs.domains') }}
          </button>
          <!-- Members and invitations -->
          <button
            v-if="showMembersTab"
            id="org-tab-members"
            role="tab"
            :aria-selected="activeTab === 'members'"
            :tabindex="rovingTab === 'members' ? 0 : -1"
            aria-controls="org-panel-members"
            data-testid="org-tab-members"
            @click="setActiveTab('members')"
            :class="[
              'border-b-2 px-1 py-4 text-sm font-medium whitespace-nowrap',
              activeTab === 'members'
                ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
                : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
            ]">
            {{ t('web.organizations.tabs.members') }}
          </button>
          <!-- Tenant SSO settings -->
          <button
            v-if="showSsoTab"
            id="org-tab-sso"
            role="tab"
            :aria-selected="activeTab === 'sso'"
            :tabindex="rovingTab === 'sso' ? 0 : -1"
            aria-controls="org-panel-sso"
            data-testid="org-tab-sso"
            @click="setActiveTab('sso')"
            :class="[
              'border-b-2 px-1 py-4 text-sm font-medium whitespace-nowrap',
              activeTab === 'sso'
                ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
                : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
            ]">
            {{ t('web.organizations.tabs.sso') }}
          </button>
          <!-- Activity tab — excluded entirely when the instance flag
               (ORGS_AUDIT_LOGS_ENABLED) is off; when on, always visible and
               the panel gates on the audit_logs entitlement (upgrade notice
               when unentitled) -->
          <button
            v-if="canUseOrgSettings && orgAuditLogsFeatureEnabled"
            id="org-tab-activity"
            role="tab"
            :aria-selected="activeTab === 'activity'"
            :tabindex="rovingTab === 'activity' ? 0 : -1"
            aria-controls="org-panel-activity"
            data-testid="org-tab-activity"
            @click="setActiveTab('activity')"
            :class="[
              'border-b-2 px-1 py-4 text-sm font-medium whitespace-nowrap',
              activeTab === 'activity'
                ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
                : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
            ]">
            {{ t('web.organizations.tabs.activity') }}
          </button>
          <!-- Sharing controls — owner only -->
          <button
            v-if="showSharingTab"
            id="org-tab-sharing"
            role="tab"
            :aria-selected="activeTab === 'sharing'"
            :tabindex="rovingTab === 'sharing' ? 0 : -1"
            aria-controls="org-panel-sharing"
            data-testid="org-tab-sharing"
            @click="setActiveTab('sharing')"
            :class="[
              'border-b-2 px-1 py-4 text-sm font-medium whitespace-nowrap',
              activeTab === 'sharing'
                ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
                : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
            ]">
            {{ t('web.organizations.tabs.sharing') }}
          </button>
          <!-- Settings tab - always last -->
          <button
            v-if="canUseOrgSettings"
            id="org-tab-general"
            role="tab"
            :aria-selected="activeTab === 'general'"
            :tabindex="rovingTab === 'general' ? 0 : -1"
            aria-controls="org-panel-general"
            data-testid="org-tab-settings"
            @click="setActiveTab('general')"
            :class="[
              'border-b-2 px-1 py-4 text-sm font-medium whitespace-nowrap',
              activeTab === 'general'
                ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
                : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
            ]">
            {{ t('web.organizations.tabs.general') }}
          </button>
        </nav>
      </div>

      <!-- Loading State -->
      <SettingsSkeleton v-if="isLoading" />

      <!--
        Error State: Organization not found or failed to load. A deep link to
        an unknown or foreign :extid never reaches this: the route guard
        (handleOrgRoleRequirement) fetches that org first and redirects to
        /dashboard with a notice when it rejects. This renders when the guard
        was satisfied from the cached list and loadOrganization then failed:
        the org was deleted elsewhere, or the request itself failed (#4566).
      -->
      <div
        v-else-if="orgNotFound || (error && !organization)"
        class="flex items-center justify-center py-12">
        <div class="text-center">
          <OIcon
            collection="heroicons"
            name="exclamation-triangle"
            class="mx-auto size-12 text-gray-400"
            aria-hidden="true" />
          <h3 class="mt-2 text-sm font-semibold text-gray-900 dark:text-white">
            {{ orgNotFound ? t('web.organizations.not_found') : t('web.organizations.load_error') }}
          </h3>
          <p
            v-if="error && !orgNotFound"
            class="mt-1 text-sm text-gray-500 dark:text-gray-400">
            {{ error }}
          </p>
          <router-link
            to="/orgs"
            class="mt-4 inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 dark:bg-brand-500 dark:hover:bg-brand-400">
            <OIcon
              collection="heroicons"
              name="arrow-left"
              class="size-4"
              aria-hidden="true" />
            {{ t('web.organizations.title') }}
          </router-link>
        </div>
      </div>

      <!-- Content -->
      <div
        v-else
        class="space-y-6">
        <!-- General Tab -->
        <section
          v-if="activeTab === 'general'"
          id="org-panel-general"
          role="tabpanel"
          aria-labelledby="org-tab-general"
          tabindex="0"
          data-testid="org-section-settings"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <h3 class="text-base font-semibold text-gray-900 dark:text-white">
              {{ t('web.organizations.general_settings') }}
            </h3>
          </div>

          <div class="p-6">
            <BasicFormAlerts
              v-if="error"
              :error="error" />
            <BasicFormAlerts
              v-if="success"
              :success="success" />

            <form
              @submit.prevent="handleSave"
              class="mt-4 space-y-6">
              <!-- Display Name -->
              <div>
                <label
                  for="display-name"
                  class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                  {{ t('web.organizations.display_name') }}
                  <span class="text-red-500">*</span>
                </label>
                <input
                  id="display-name"
                  v-model="formData.display_name"
                  type="text"
                  required
                  maxlength="100"
                  class="mt-1 block w-full rounded-md border-gray-300 shadow-sm focus:border-brand-500 focus:ring-brand-500 sm:text-sm dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400" />
              </div>

              <!-- Organization ID (read-only reference identifier, NOT a sign-in credential) -->
              <div
                v-if="organization?.extid"
                data-testid="org-extid-field">
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                  {{ t('web.organizations.organization_id') }}
                </label>
                <div class="mt-1 flex items-center gap-2">
                  <span
                    data-testid="org-extid-value"
                    class="rounded-md border border-gray-200 bg-gray-50 px-3 py-1.5 font-mono text-sm text-gray-800 dark:border-gray-600 dark:bg-gray-900/50 dark:text-gray-200">
                    {{ organization.extid }}
                  </span>
                  <CopyButton
                    :text="organization.extid"
                    testid="org-extid-copy" />
                </div>
                <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                  {{ t('web.organizations.organization_id_hint') }}
                </p>
              </div>

              <!-- Description (hidden for now) -->
              <div v-if="false">
                <label
                  for="description"
                  class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                  {{ t('web.organizations.description') }}
                </label>
                <textarea
                  id="description"
                  v-model="formData.description"
                  rows="3"
                  maxlength="500"
                  class="mt-1 block w-full rounded-md border-gray-300 shadow-sm focus:border-brand-500 focus:ring-brand-500 sm:text-sm dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400"></textarea>
                <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                  {{ formData.description.length }}/500
                </p>
              </div>

              <!-- Billing Email - read-only display for paid plans, editable on Billing Overview -->
              <div
                v-if="billingEnabled && hasPaidPlan"
                data-testid="org-billing-email-field">
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                  {{ t('web.organizations.contact_email') }}
                </label>
                <div class="mt-1 flex items-center gap-3">
                  <span class="text-sm text-gray-900 dark:text-white">
                    {{ organization?.contact_email || t('web.COMMON.not_set') }}
                  </span>
                  <router-link
                    :to="`/billing/${orgId}/overview`"
                    data-testid="org-billing-email-edit-link"
                    class="text-sm font-medium text-brand-600 hover:text-brand-500 dark:text-brand-400 dark:hover:text-brand-300">
                    {{ t('web.COMMON.word_edit') }}
                  </router-link>
                </div>
                <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                  {{ t('web.organizations.billing_email_managed_on_billing') }}
                </p>
              </div>

              <!-- Action Buttons -->
              <div class="flex items-center justify-end gap-3">
                <button
                  v-if="isDirty"
                  type="button"
                  @click="handleCancel"
                  :disabled="isSaving"
                  class="rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-gray-700 dark:text-gray-100 dark:ring-gray-600 dark:hover:bg-gray-600">
                  {{ t('web.COMMON.word_cancel') }}
                </button>
                <button
                  type="submit"
                  :disabled="!isDirty || isSaving"
                  class="rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-brand-600 disabled:cursor-not-allowed disabled:opacity-50 dark:bg-brand-500 dark:hover:bg-brand-400">
                  <span v-if="!isSaving">{{ t('web.COMMON.save_changes') }}</span>
                  <span v-else>{{ t('web.COMMON.saving') }}</span>
                </button>
              </div>
            </form>
          </div>
        </section>

        <!-- Organization Entitlements (General tab) -->
        <section
          v-if="activeTab === 'general' && !isStandaloneMode"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <h3
              class="flex items-center gap-3 text-base font-semibold text-gray-900 dark:text-white">
              <OIcon
                collection="heroicons"
                name="puzzle-piece"
                class="size-5 shrink-0 text-gray-500 dark:text-gray-400"
                aria-hidden="true" />
              {{ t('web.organizations.entitlements_title') }}
            </h3>
          </div>

          <div class="p-6">
            <div
              v-if="sortedEntitlements.length > 0"
              class="columns-1 gap-x-6 gap-y-2 sm:columns-2">
              <div
                v-for="ent in sortedEntitlements"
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

            <div
              v-else
              class="text-sm text-gray-500 dark:text-gray-400">
              {{ t('web.billing.overview.no_entitlements') }}
            </div>
          </div>
        </section>

        <!-- Default-org delete notice — owner-only (General tab) -->
        <div
          v-if="activeTab === 'general' && isOwner && organization?.is_default"
          data-testid="org-default-delete-notice"
          class="rounded-lg border border-gray-200/60 bg-white/60 p-6 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="flex items-start gap-3">
            <OIcon
              collection="heroicons"
              name="information-circle"
              class="mt-0.5 size-5 flex-shrink-0 text-gray-400 dark:text-gray-500"
              aria-hidden="true" />
            <div class="text-sm text-gray-700 dark:text-gray-300">
              <h3 class="font-medium text-gray-900 dark:text-white">
                {{ t('web.organizations.default_org_delete_notice_title') }}
              </h3>
              <i18n-t
                keypath="web.organizations.default_org_delete_notice"
                tag="p"
                scope="global"
                class="mt-1">
                <template #contact>
                  <a
                    v-if="contactUrl"
                    :href="contactUrl"
                    :target="contactUrlIsExternal ? '_blank' : undefined"
                    :rel="contactUrlIsExternal ? 'noopener noreferrer' : undefined"
                    data-testid="org-default-delete-contact-link"
                    class="font-medium text-brand-600 hover:text-brand-500 dark:text-brand-400 dark:hover:text-brand-300">
                    {{ t('web.organizations.default_org_delete_notice_contact') }}
                  </a>
                  <template v-else>{{
                    t('web.organizations.default_org_delete_notice_contact')
                  }}</template>
                </template>
              </i18n-t>
            </div>
          </div>
        </div>

        <!-- Caution Zone — owner-only, non-default orgs (General tab) -->
        <template v-if="activeTab === 'general' && isOwner && !organization?.is_default">
          <hr class="my-10 border-gray-200 dark:border-gray-700/50" />
          <div>
            <h2 class="mb-4 text-sm font-medium text-red-600 dark:text-red-400">
              {{ t('web.COMMON.caution_zone') }}
            </h2>
            <div
              class="rounded-lg border border-red-200 bg-red-50/50 dark:border-red-900/50 dark:bg-red-950/20">
              <div class="flex items-center justify-between gap-4 px-5 py-4">
                <div class="flex min-w-0 items-center gap-4">
                  <div
                    class="flex size-10 shrink-0 items-center justify-center rounded-lg bg-red-100 dark:bg-red-900/30">
                    <OIcon
                      collection="heroicons"
                      name="trash"
                      class="size-5 text-red-600 dark:text-red-400"
                      aria-hidden="true" />
                  </div>
                  <div class="min-w-0">
                    <h3 class="font-brand text-sm font-semibold text-gray-900 dark:text-white">
                      {{ t('web.organizations.delete_organization') }}
                    </h3>
                    <p class="mt-0.5 text-xs text-gray-500 dark:text-gray-400">
                      {{ t('web.organizations.delete_organization_warning') }}
                    </p>
                    <p
                      v-if="hasDomains"
                      class="mt-1 text-xs text-red-600 dark:text-red-400">
                      {{ t('web.organizations.delete_organization_remove_domains_first') }}
                    </p>
                    <p
                      v-if="hasActiveSubscription"
                      data-testid="org-delete-active-subscription-notice"
                      class="mt-1 text-xs text-red-600 dark:text-red-400">
                      {{ t('web.organizations.delete_organization_cancel_subscription_first') }}
                    </p>
                  </div>
                </div>
                <button
                  type="button"
                  data-testid="org-delete-button"
                  :disabled="deleteBlocked"
                  class="shrink-0 rounded-md border border-red-300 bg-white px-3 py-1.5 text-sm font-medium text-red-600 transition-colors hover:border-red-600 hover:bg-red-600 hover:text-white focus:ring-2 focus:ring-red-500 focus:ring-offset-2 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:border-red-700 dark:bg-transparent dark:text-red-400 dark:hover:border-red-600 dark:hover:bg-red-600 dark:hover:text-white dark:focus:ring-offset-gray-900"
                  @click="handleDeleteOrganization">
                  {{ t('web.COMMON.remove') }}
                </button>
              </div>
            </div>
          </div>
        </template>

        <!-- Member removal rejects self-removal. Help admins find the owner. -->
        <template v-if="activeTab === 'general' && organization?.current_user_role === 'admin'">
          <hr class="my-10 border-gray-200 dark:border-gray-700/50" />
          <div>
            <div
              class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
              <div class="flex flex-wrap items-center justify-between gap-4 px-5 py-4">
                <div class="flex min-w-0 flex-1 basis-64 items-center gap-4">
                  <div
                    class="flex size-10 shrink-0 items-center justify-center rounded-lg bg-gray-100 dark:bg-gray-700">
                    <OIcon
                      collection="heroicons"
                      name="arrow-right-start-on-rectangle"
                      class="size-5 text-gray-500 dark:text-gray-400"
                      aria-hidden="true" />
                  </div>
                  <div class="min-w-0">
                    <h3 class="font-brand text-sm font-semibold text-gray-900 dark:text-white">
                      {{ t('web.organizations.leave_organization') }}
                    </h3>
                    <p class="mt-0.5 text-xs text-gray-500 dark:text-gray-400">
                      {{
                        t('web.organizations.leave_organization_ask_owner', {
                          role: t('web.organizations.members.roles.owner'),
                        })
                      }}
                    </p>
                  </div>
                </div>
                <button
                  type="button"
                  data-testid="org-view-members"
                  class="shrink-0 rounded-md border border-gray-300 bg-white px-3 py-1.5 text-sm font-medium text-gray-700 transition-colors hover:bg-gray-50 focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 focus:outline-none dark:border-gray-600 dark:bg-transparent dark:text-gray-300 dark:hover:bg-gray-700 dark:focus:ring-offset-gray-900"
                  @click="viewMembers">
                  {{ t('web.organizations.view_members') }}
                </button>
              </div>
            </div>
          </div>
        </template>

        <!-- Sharing Tab — the card is the tabpanel -->
        <SharingPolicyForm
          v-if="mountSharing && showSharingTab && organization?.sharing_policy"
          v-show="activeTab === 'sharing'"
          id="org-panel-sharing"
          ref="sharingForm"
          :key="organization.extid"
          role="tabpanel"
          aria-labelledby="org-tab-sharing"
          tabindex="0"
          data-testid="org-section-sharing"
          :extid="organization.extid"
          :policy="organization.sharing_policy"
          :invalid="organization.sharing_policy_invalid === true"
          @saved="syncSavedSettings" />

        <!-- Members Tab -->
        <section
          v-if="activeTab === 'members'"
          id="org-panel-members"
          role="tabpanel"
          aria-labelledby="org-tab-members"
          tabindex="0"
          data-testid="org-section-members"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="border-b border-gray-200 px-4 py-4 sm:px-6 dark:border-gray-700">
            <div class="flex flex-col items-start gap-3 sm:flex-row sm:items-center sm:justify-between">
              <div>
                <h3
                  ref="membersHeading"
                  tabindex="-1"
                  class="text-base font-semibold text-gray-900 dark:text-white">
                  {{ t('web.organizations.tabs.members') }}
                </h3>
                <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                  <template v-if="canUseOrgSettings && membersReady">
                    {{ membersStore.memberCount }}
                    {{
                      membersStore.memberCount === 1
                        ? t('web.organizations.members.member_singular')
                        : t('web.organizations.members.member_plural')
                    }}
                  </template>
                  <span v-if="canManageInvitations && pendingInvitationCount > 0"
                    >&nbsp;{{
                      t('web.organizations.members.pending_suffix', {
                        count: pendingInvitationCount,
                      })
                    }}</span
                  >
                </p>
              </div>
              <div v-if="canManageInvitations && !showInviteForm">
                <button
                  type="button"
                  ref="inviteButton"
                  @click="setInviteFormOpen(true)"
                  class="inline-flex cursor-pointer items-center gap-1.5 rounded-md bg-brand-600 px-3 py-1.5 font-brand text-sm font-medium text-white shadow-sm transition-colors hover:bg-brand-500 focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 focus:outline-none dark:bg-brand-500 dark:hover:bg-brand-400">
                  <OIcon
                    collection="heroicons"
                    name="user-plus"
                    class="mr-1.5 -ml-0.5 size-5"
                    aria-hidden="true" />
                  {{ t('web.organizations.invitations.invite_member') }}
                </button>
              </div>
            </div>
            <p
              v-if="canManageInvitations === false"
              class="mt-4 text-sm text-gray-600 dark:text-gray-400">
              {{ t('web.organizations.invitations.permission_required') }}
            </p>
            <p
              v-else-if="canManageInvitations === null"
              class="mt-4 text-sm text-gray-600 dark:text-gray-400">
              {{ t('web.organizations.access_unconfirmed_notice') }}
            </p>
          </div>

          <div class="p-4 sm:p-6">
            <BasicFormAlerts
              v-if="inviteGeneralError || error"
              :error="inviteGeneralError || error" />
            <BasicFormAlerts
              v-if="success"
              :success="success" />

            <div
              v-if="showInviteForm && canManageInvitations"
              class="mb-6 rounded-lg border border-gray-200 bg-gray-50 p-4 dark:border-gray-700 dark:bg-gray-700/50">
              <BasicFormAlerts
                v-if="inviteSubmitError"
                id="invite-error"
                role="alert"
                :error="inviteSubmitError" />
              <div role="status">
                <p
                  v-if="inviteDraftNotice"
                  class="mb-4 text-sm wrap-anywhere text-gray-800 dark:text-gray-100">
                  {{ inviteDraftNotice }}
                </p>
              </div>
              <form
                @submit.prevent="handleInviteMember"
                class="space-y-4">
                <div class="flex flex-col gap-4 sm:flex-row sm:items-end">
                  <div class="flex-1">
                    <label
                      for="invite-email"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                      {{ t('web.organizations.invitations.email_address') }}
                    </label>
                    <input
                      id="invite-email"
                      ref="inviteEmail"
                      :aria-describedby="inviteSubmitError ? 'invite-error' : undefined"
                      v-model="inviteFormData.email"
                      type="email"
                      required
                      :placeholder="t('web.organizations.invitations.email_placeholder')"
                      :class="[
                        'mt-1 block w-full rounded-md shadow-sm sm:text-sm',
                        'focus:border-brand-500 focus:ring-brand-500',
                        'dark:border-gray-600 dark:bg-gray-700 dark:text-white dark:placeholder:text-gray-400',
                        inviteErrors.email
                          ? 'border-red-300 text-red-900 placeholder:text-red-300 focus:border-red-500 focus:ring-red-500'
                          : 'border-gray-300 dark:border-gray-600',
                      ]" />
                  </div>
                  <div class="w-full sm:w-32">
                    <label
                      for="invite-role"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300">
                      {{ t('web.organizations.invitations.role') }}
                    </label>
                    <select
                      id="invite-role"
                      v-model="inviteFormData.role"
                      class="mt-1 block w-full rounded-md border-gray-300 shadow-sm focus:border-brand-500 focus:ring-brand-500 sm:text-sm dark:border-gray-600 dark:bg-gray-700 dark:text-white">
                      <option
                        v-for="role in assignableRoles"
                        :key="role"
                        :value="role">
                        {{ t(`web.organizations.invitations.roles.${role}`) }}
                      </option>
                    </select>
                  </div>
                  <div class="flex gap-2">
                    <button
                      type="button"
                      @click="setInviteFormOpen(false)"
                      :disabled="isInviting"
                      class="rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-700 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 disabled:opacity-50 dark:bg-gray-700 dark:text-gray-200 dark:ring-gray-600 dark:hover:bg-gray-600">
                      {{ t('web.COMMON.word_cancel') }}
                    </button>
                    <button
                      type="submit"
                      :disabled="isInviting || !inviteFormData.email"
                      class="rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 disabled:opacity-50 dark:bg-brand-500 dark:hover:bg-brand-400">
                      {{
                        isInviting
                          ? t('web.COMMON.processing')
                          : t('web.organizations.invitations.send_invite')
                      }}
                    </button>
                  </div>
                </div>
              </form>
            </div>

            <!-- A verification read clears the rows while the action is pending.
                 Keep its table instance until the result arrives for this workspace. -->
            <MembersTable
              v-if="canUseOrgSettings && membersMatch && !membersStore.loadFailed"
              v-show="membersReady && membersStore.members.length > 0"
              :key="orgId"
              :members="membersStore.members"
              :org-extid="orgId"
              :is-loading="membersStore.loading"
              :assignable-roles="assignableRoles"
              compact />

            <div
              v-if="canUseOrgSettings && membersMatch && membersStore.loadFailed"
              class="space-y-3 p-6 text-center">
              <p
                role="alert"
                aria-labelledby="org-tab-members"
                class="text-sm text-gray-700 dark:text-gray-200">
                {{ t('web.dashboard.fetch_error_description') }}
              </p>
              <button
                ref="membersRetry"
                type="button"
                class="btn-secondary"
                @click="retryMembers">
                {{ t('web.organizations.audit.retry') }}
              </button>
            </div>

            <div
              v-else-if="canUseOrgSettings && membersReady && membersStore.members.length === 0"
              class="py-8 text-center">
              <OIcon
                collection="heroicons"
                name="users"
                class="mx-auto size-12 text-gray-400"
                aria-hidden="true" />
              <p class="mt-2 text-sm text-gray-500 dark:text-gray-400">
                {{ t('web.organizations.members.no_members_description') }}
              </p>
            </div>

            <TableSkeleton v-else-if="canUseOrgSettings && !membersReady" />

            <div
              v-if="canManageInvitations && invitations.length > 0"
              class="mt-6 border-t border-gray-200 pt-6 dark:border-gray-700">
              <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                {{ t('web.organizations.invitations.pending_invitations') }}
              </h4>
              <div class="mt-3 space-y-2">
                <div
                  v-for="{
                    invitation,
                    statusLabel,
                    statusBadgeClass,
                    timeRemaining,
                    resendResult,
                    updating,
                  } in decoratedInvitations"
                  :key="invitation.id"
                  data-testid="org-invitation-row"
                  :aria-busy="updating"
                  class="flex flex-col gap-2 rounded-md bg-gray-50 px-4 py-3
                         sm:flex-row sm:items-center dark:bg-gray-700/50">
                  <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 sm:flex-1">
                    <span class="text-sm font-medium wrap-anywhere text-gray-900 dark:text-white">{{
                      invitation.email
                    }}</span>
                    <div class="order-last flex flex-wrap items-center gap-2 sm:order-0">
                      <span
                        :class="statusBadgeClass"
                        class="inline-flex items-center rounded-full px-2 py-0.5
                               text-xs font-medium">
                        {{ statusLabel }}
                      </span>
                      <span class="text-xs text-gray-500 dark:text-gray-400">
                        {{ t('web.organizations.invitations.invited_at') }}
                        {{ formatDisplayDateTime(new Date(invitation.invited_at * 1000)) }}
                      </span>
                      <span class="text-xs text-gray-500 dark:text-gray-400">·</span>
                      <span class="text-xs text-gray-500 dark:text-gray-400">
                        {{ timeRemaining }}
                      </span>
                    </div>
                    <div
                      role="status"
                      class="basis-full text-sm wrap-anywhere empty:sr-only">
                      <p
                        v-if="resendResult === 'success'"
                        class="text-green-700 dark:text-green-300">
                        <span class="sr-only">{{ invitation.email }} </span>
                        {{ t('web.organizations.invitations.resend_success') }}
                      </p>
                    </div>
                    <p
                      v-if="resendResult === 'error'"
                      role="alert"
                      class="basis-full text-sm wrap-anywhere text-red-700 dark:text-red-300">
                      <span class="sr-only">{{ invitation.email }} </span>
                      {{ t('web.organizations.invitations.resend_error') }}
                    </p>
                  </div>
                  <div
                    v-if="invitation.status === 'pending'"
                    class="flex shrink-0 gap-2">
                    <button
                      type="button"
                      :aria-disabled="updating"
                      @click="updateInvitation('resend', invitation.id)"
                      class="cursor-pointer rounded px-2 py-1 text-xs font-medium text-gray-600 transition-colors hover:bg-gray-200 hover:text-gray-900 focus:ring-2 focus:ring-brand-500 focus:ring-offset-1 focus:outline-none aria-disabled:cursor-wait aria-disabled:opacity-50 dark:text-gray-400 dark:hover:bg-gray-600 dark:hover:text-gray-100 dark:focus:ring-offset-gray-800">
                      {{ t('web.organizations.invitations.resend') }}
                    </button>
                    <button
                      type="button"
                      :aria-disabled="updating"
                      @click="updateInvitation('revoke', invitation.id)"
                      class="cursor-pointer rounded px-2 py-1 text-xs font-medium text-red-600 transition-colors hover:bg-red-100 hover:text-red-800 focus:ring-2 focus:ring-red-500 focus:ring-offset-1 focus:outline-none aria-disabled:cursor-wait aria-disabled:opacity-50 dark:text-red-400 dark:hover:bg-red-900/30 dark:hover:text-red-300 dark:focus:ring-offset-gray-800">
                      {{ t('web.organizations.invitations.revoke') }}
                    </button>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </section>

        <!-- Domains Tab -->
        <section
          v-if="activeTab === 'domains'"
          id="org-panel-domains"
          role="tabpanel"
          aria-labelledby="org-tab-domains"
          tabindex="0"
          data-testid="org-section-domains"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <div class="flex items-center justify-between">
              <div>
                <h3 class="text-base font-semibold text-gray-900 dark:text-white">
                  {{ t('web.domains.domains') }}
                </h3>
                <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                  {{ t('web.domains.manage_and_configure_your_verified_custom_domains') }}
                </p>
              </div>
              <router-link
                v-if="canCreateDomain && domainCount > 0"
                :to="`/org/${orgId}/domains/add`"
                data-testid="org-domains-add-cta"
                class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-brand-600 dark:bg-brand-500 dark:hover:bg-brand-400">
                <OIcon
                  collection="heroicons"
                  name="plus"
                  class="size-4"
                  aria-hidden="true" />
                {{ t('web.domains.add_domain') }}
              </router-link>
            </div>
          </div>

          <div class="p-6">
            <!-- Loading State -->
            <TableSkeleton v-if="isLoadingDomains" />

            <!-- Error State -->
            <BasicFormAlerts
              v-else-if="domainsError"
              :error="domainsError.message" />

            <!-- Domains Table -->
            <DomainsTable
              v-else-if="domainCount > 0 && domainRecords"
              :domains="domainRecords"
              :sso-domain-ids="ssoDomainIds"
              :incoming-domain-ids="incomingDomainIds"
              :is-loading="isLoadingDomains"
              :orgid="orgId"
              compact />

            <!-- Empty State — only owners/admins see the add action -->
            <EmptyState
              v-else
              :show-action="canCreateDomain"
              :action-route="`/org/${orgId}/domains/add`"
              :action-text="t('web.domains.add_domain')">
              <template #title>
                {{ t('web.domains.no_domains_found') }}
              </template>
              <template #description>
                {{ t('web.domains.get_started_by_adding_a_custom_domain') }}
              </template>
            </EmptyState>
          </div>
        </section>

        <!-- Subscription view. No tab stands for it (the tab left the tab bar
             in #2929; /org/:extid/subscription and the header plan chip open
             it), so it is not a tabpanel: a region named by its heading. -->
        <section
          v-if="activeTab === 'subscription'"
          id="org-panel-subscription"
          aria-labelledby="org-subscription-heading"
          data-testid="org-section-subscription"
          class="space-y-6">
          <!-- Billing Disabled Notice -->
          <div
            v-if="!billingEnabled"
            class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
            <div class="p-6">
              <div
                class="rounded-lg border-2 border-dashed border-gray-300 p-12 text-center dark:border-gray-600">
                <OIcon
                  collection="heroicons"
                  name="credit-card"
                  class="mx-auto size-12 text-gray-400"
                  aria-hidden="true" />
                <h3
                  id="org-subscription-heading"
                  class="mt-2 text-sm font-semibold text-gray-900 dark:text-white">
                  {{ t('web.organizations.billing_coming_soon') }}
                </h3>
                <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                  {{ t('web.organizations.billing_coming_soon_description') }}
                </p>
              </div>
            </div>
          </div>

          <!-- Billing Enabled -->
          <template v-else>
            <!-- Subscription Overview -->
            <div
              class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
              <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
                <h3
                  id="org-subscription-heading"
                  class="text-base font-semibold text-gray-900 dark:text-white">
                  {{ t('web.billing.subscription.status') }}
                </h3>
              </div>

              <div class="p-6">
                <SettingsSkeleton
                  v-if="isLoadingBilling"
                  :heading="false" />

                <div
                  v-else-if="subscription"
                  class="space-y-4">
                  <!-- Plan Info -->
                  <div class="flex items-start justify-between">
                    <div>
                      <p class="text-sm font-medium text-gray-500 dark:text-gray-400">
                        {{ t('web.billing.subscription.catalog_name') }}
                      </p>
                      <p class="mt-1 text-lg font-semibold text-gray-900 dark:text-white">
                        {{ planName || getPlanLabel(subscription.plan_type) }}
                      </p>
                    </div>
                    <span
                      :class="[
                        'inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-medium',
                        subscription.status === 'active'
                          ? 'bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400'
                          : 'bg-red-100 text-red-800 dark:bg-red-900/30 dark:text-red-400',
                      ]">
                      {{ getSubscriptionStatusLabel(subscription.status, t) }}
                    </span>
                  </div>

                  <!-- Team Usage - only shown for plans with team features -->
                  <div v-if="subscription.teams_limit > 0">
                    <p class="text-sm font-medium text-gray-500 dark:text-gray-400">
                      {{ t('web.billing.subscription.team_usage') }}
                    </p>
                    <p class="mt-1 text-sm text-gray-900 dark:text-white">
                      {{
                        t('web.billing.subscription.teams_used', {
                          used: subscription.teams_used,
                          limit: subscription.teams_limit,
                        })
                      }}
                    </p>
                    <div
                      class="mt-2 h-2 w-full overflow-hidden rounded-full bg-gray-200 dark:bg-gray-700">
                      <div
                        :class="[
                          'h-full transition-all',
                          subscription.teams_used >= subscription.teams_limit
                            ? 'bg-red-500'
                            : 'bg-brand-500',
                        ]"
                        :style="{
                          width: `${Math.min((subscription.teams_used / subscription.teams_limit) * 100, 100)}%`,
                        }"></div>
                    </div>
                  </div>

                  <!-- Plan Features -->
                  <div class="border-t border-gray-200 pt-4 dark:border-gray-700">
                    <p class="mb-3 text-sm font-medium text-gray-500 dark:text-gray-400">
                      {{ t('web.billing.overview.plan_features') }}
                    </p>

                    <!-- Features from billing overview (i18n locale keys) -->
                    <div
                      v-if="planFeatures.length > 0"
                      class="grid grid-cols-1 gap-2 sm:grid-cols-2">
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

                    <!-- Fallback to org entitlements if no plan features -->
                    <div
                      v-else-if="entitlements.length > 0"
                      class="grid grid-cols-1 gap-2 sm:grid-cols-2">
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

                    <!-- Loading skeleton -->
                    <div
                      v-else-if="isLoadingBilling"
                      class="grid grid-cols-1 gap-2 sm:grid-cols-2">
                      <div
                        v-for="i in 4"
                        :key="i"
                        class="flex animate-pulse items-center gap-2 motion-reduce:animate-none">
                        <div class="size-5 rounded-full bg-gray-200 dark:bg-gray-700"></div>
                        <div class="h-4 w-32 rounded bg-gray-200 dark:bg-gray-700"></div>
                      </div>
                    </div>

                    <!-- No features available -->
                    <div
                      v-else
                      class="text-sm text-gray-500 dark:text-gray-400">
                      {{ t('web.billing.overview.no_entitlements') }}
                    </div>
                  </div>

                  <!-- Action Buttons -->
                  <div class="flex flex-wrap gap-3 pt-4">
                    <!-- Hide upgrade button for legacy customers - they're already valued supporters -->
                    <router-link
                      v-if="!isLegacyCustomer"
                      :to="`/billing/${orgId}/plans`"
                      class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 dark:bg-brand-500 dark:hover:bg-brand-400">
                      <OIcon
                        collection="heroicons"
                        name="arrow-up-circle"
                        class="size-4"
                        aria-hidden="true" />
                      {{ t('web.billing.overview.change_plan') }}
                    </router-link>
                    <router-link
                      :to="`/billing/${orgId}/overview`"
                      class="inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-100 dark:ring-gray-600 dark:hover:bg-gray-600">
                      <OIcon
                        collection="heroicons"
                        name="cog-6-tooth-solid"
                        class="size-4"
                        aria-hidden="true" />
                      {{ t('web.billing.overview.manage_billing') }}
                    </router-link>
                    <router-link
                      :to="`/billing/${orgId}/invoices`"
                      class="inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-100 dark:ring-gray-600 dark:hover:bg-gray-600">
                      <OIcon
                        collection="heroicons"
                        name="document-text"
                        class="size-4"
                        aria-hidden="true" />
                      {{ t('web.billing.overview.view_invoices') }}
                    </router-link>
                  </div>
                </div>

                <!-- Legacy Plan (Early Supporter) - no modern subscription record but has planid -->
                <div
                  v-else-if="isLegacyCustomer"
                  class="space-y-4">
                  <div class="flex items-start justify-between">
                    <div>
                      <p class="text-sm font-medium text-gray-500 dark:text-gray-400">
                        {{ t('web.billing.subscription.catalog_name') }}
                      </p>
                      <p class="mt-1 text-lg font-semibold text-gray-900 dark:text-white">
                        {{ t('web.billing.plans.early_supporter_plan') }}
                      </p>
                    </div>
                    <span
                      class="inline-flex items-center rounded-full bg-amber-100 px-2.5 py-0.5 text-xs font-medium text-amber-800 dark:bg-amber-900/30 dark:text-amber-400">
                      {{ t('web.organizations.early_supporter_badge') }}
                    </span>
                  </div>
                  <p class="text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.billing.plans.legacy_plan_info') }}
                  </p>
                  <div class="flex flex-wrap gap-3 pt-4">
                    <router-link
                      :to="`/billing/${orgId}/overview`"
                      class="inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 dark:bg-brand-500 dark:hover:bg-brand-400">
                      <OIcon
                        collection="heroicons"
                        name="cog-6-tooth"
                        class="size-4"
                        aria-hidden="true" />
                      {{ t('web.billing.overview.manage_subscription') }}
                    </router-link>
                    <router-link
                      :to="`/billing/${orgId}/invoices`"
                      class="inline-flex items-center gap-2 rounded-md bg-white px-3 py-2 text-sm font-semibold text-gray-900 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-100 dark:ring-gray-600 dark:hover:bg-gray-600">
                      <OIcon
                        collection="heroicons"
                        name="document-text"
                        class="size-4"
                        aria-hidden="true" />
                      {{ t('web.billing.overview.view_invoices') }}
                    </router-link>
                  </div>
                </div>

                <!-- No Subscription (Free Plan) -->
                <div
                  v-else
                  class="text-center">
                  <OIcon
                    collection="tabler"
                    name="square-letter-s"
                    class="mx-auto size-12 text-gray-400"
                    aria-hidden="true" />
                  <h3 class="mt-2 text-sm font-semibold text-gray-900 dark:text-white">
                    {{ t('web.billing.plans.free_plan') }}
                  </h3>
                  <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.COMMON.upgrade_description') }}
                  </p>
                  <router-link
                    :to="`/billing/${orgId}/plans`"
                    class="mt-4 inline-flex items-center gap-2 rounded-md bg-brand-600 px-3 py-2 font-brand text-sm font-semibold text-white shadow-sm hover:bg-brand-500 dark:bg-brand-500 dark:hover:bg-brand-400">
                    <OIcon
                      collection="heroicons"
                      name="arrow-up-circle"
                      class="size-4"
                      aria-hidden="true" />
                    {{ t('web.billing.overview.upgrade_plan') }}
                  </router-link>
                </div>
              </div>
            </div>
          </template>
        </section>

        <!-- Tenant SSO configuration for permitted domains -->
        <section
          v-if="activeTab === 'sso' && showSsoTab"
          id="org-panel-sso"
          role="tabpanel"
          aria-labelledby="org-tab-sso"
          tabindex="0"
          data-testid="org-section-sso"
          class="space-y-6">
          <!-- Domain SSO Configuration -->
          <div
            class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
            <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
              <div class="flex items-center gap-3">
                <div
                  class="flex size-10 items-center justify-center rounded-lg bg-brand-100 dark:bg-brand-900/30">
                  <OIcon
                    collection="heroicons"
                    name="shield-check"
                    class="size-5 text-brand-600 dark:text-brand-400"
                    aria-hidden="true" />
                </div>
                <div>
                  <h3 class="text-base font-semibold text-gray-900 dark:text-white">
                    {{ t('web.organizations.sso.domain_sso_title') }}
                  </h3>
                  <p class="mt-0.5 text-sm text-gray-500 dark:text-gray-400">
                    {{ t('web.organizations.sso.domain_sso_description') }}
                  </p>
                </div>
              </div>
            </div>

            <div class="p-6">
              <!-- Loading state -->
              <ListSkeleton
                v-if="checkingDomainPermissions"
                icon
                icon-size="w-5" />

              <p v-else-if="!ssoDomains.length && ssoAccessUnconfirmed">
                {{ t('web.organizations.access_unconfirmed_notice') }}
              </p>
              <p v-else-if="!ssoDomains.length && targetPermissions?.domains.length">
                {{ t('web.domains.sso.permission_required') }}
              </p>

              <!-- Empty state -->
              <EmptyState
                v-else-if="!ssoDomains.length"
                :show-action="canUseOrgSettings && canCreateDomain"
                :action-route="`/org/${orgId}/domains/add`"
                :action-text="t('web.domains.add_domain')">
                <template #title>
                  {{ t('web.organizations.sso.no_domains') }}
                </template>
                <template #description>
                  {{ t('web.organizations.sso.no_domains_description') }}
                </template>
              </EmptyState>

              <!-- Domain list -->
              <div
                v-else
                class="space-y-3">
                <div
                  v-for="domain in ssoDomains"
                  :key="domain.extid"
                  class="flex items-center justify-between rounded-lg border border-gray-200 bg-gray-50 px-4 py-3 dark:border-gray-600 dark:bg-gray-700/50">
                  <div class="flex items-center gap-3">
                    <OIcon
                      collection="heroicons"
                      name="globe-alt"
                      class="size-5 text-gray-400"
                      aria-hidden="true" />
                    <div>
                      <p class="font-medium text-gray-900 dark:text-white">
                        {{ domain.display_domain }}
                      </p>
                      <router-link
                        v-if="domain.verified === false && canUseOrgSettings && domain.permissions.can_view"
                        :to="`/org/${orgId}/domains/${domain.extid}/verify`"
                        class="text-xs text-yellow-700 hover:underline dark:text-yellow-400">
                        {{ t('web.domains.pending_verification') }}
                      </router-link>
                      <p v-else-if="domain.verified !== undefined" class="text-xs text-gray-500 dark:text-gray-400">
                        {{ t(domain.verified ? 'web.domains.verified' : 'web.domains.pending_verification') }}
                      </p>
                    </div>
                  </div>
                  <div class="flex items-center gap-3">
                    <!-- SSO Status Badge (driven by domainSsoStatus map) -->
                    <span
                      v-if="domainSsoStatus[domain.extid]?.enabled"
                      class="inline-flex items-center rounded-full bg-green-100 px-2 py-0.5 text-xs font-medium text-green-800 dark:bg-green-900/30 dark:text-green-300">
                      {{ t('web.organizations.sso.status_enabled') }}
                    </span>
                    <span
                      v-else-if="domainSsoStatus[domain.extid]?.configured"
                      class="inline-flex items-center rounded-full bg-gray-100 px-2 py-0.5 text-xs font-medium text-gray-600 dark:bg-gray-600 dark:text-gray-300">
                      {{ t('web.organizations.sso.status_configured') }}
                    </span>
                    <span
                      v-else-if="domainSsoStatus[domain.extid]"
                      class="inline-flex items-center rounded-full bg-yellow-50 px-2 py-0.5 text-xs font-medium text-yellow-700 dark:bg-yellow-900/20 dark:text-yellow-400">
                      {{ t('web.organizations.sso.status_not_configured') }}
                    </span>
                    <!-- Configure SSO link -->
                    <router-link
                      :to="`/org/${orgId}/domains/${domain.extid}/signin/sso`"
                      class="inline-flex items-center gap-1 rounded-md bg-white px-2.5 py-1.5 text-sm font-medium text-gray-700 shadow-sm ring-1 ring-gray-300 ring-inset hover:bg-gray-50 dark:bg-gray-600 dark:text-gray-200 dark:ring-gray-500 dark:hover:bg-gray-500">
                      <OIcon
                        collection="heroicons"
                        name="cog-6-tooth"
                        class="size-4"
                        aria-hidden="true" />
                      {{ t('web.COMMON.configure') }}
                    </router-link>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </section>

        <!-- Activity Tab (Secret Activity audit trail) — absent when the
             instance flag is off; when on, the panel always renders and only
             its CONTENT gates on the audit_logs entitlement -->
        <section
          v-if="orgAuditLogsFeatureEnabled && activeTab === 'activity'"
          id="org-panel-activity"
          role="tabpanel"
          aria-labelledby="org-tab-activity"
          tabindex="0"
          data-testid="org-section-activity"
          class="rounded-lg border border-gray-200/60 bg-white/60 shadow-sm backdrop-blur-sm dark:border-gray-700/60 dark:bg-gray-800/60">
          <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-700">
            <h3 class="text-base font-semibold text-gray-900 dark:text-white">
              {{ t('web.organizations.audit.title') }}
            </h3>
            <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
              {{ t('web.organizations.audit.description') }}
            </p>
            <!-- Access notice for non-admin members: their role is the blocker
                 (backend 403s regardless of plan), so no upgrade upsell -->
            <div
              v-if="!isAuditRoleAllowed"
              role="status"
              data-testid="org-audit-role-notice"
              class="mt-4 flex items-center gap-3 rounded-md bg-gray-50 px-4 py-3 dark:bg-gray-700/40">
              <OIcon
                collection="heroicons"
                name="lock-closed"
                class="size-5 flex-shrink-0 text-gray-400 dark:text-gray-500"
                aria-hidden="true" />
              <p class="flex-1 text-sm text-gray-600 dark:text-gray-300">
                {{ t('web.organizations.audit.role_required') }}
              </p>
            </div>
            <div
              v-else-if="!canViewAuditLogs"
              role="status"
              class="mt-4 flex items-center gap-3 rounded-md bg-amber-50 px-4 py-3 dark:bg-amber-900/20">
              <OIcon
                collection="heroicons"
                name="information-circle"
                class="size-5 flex-shrink-0 text-amber-500 dark:text-amber-400"
                aria-hidden="true" />
              <p class="flex-1 text-sm text-amber-700 dark:text-amber-300">
                {{ t('web.organizations.audit.upgrade_prompt') }}
              </p>
              <router-link
                :to="`/billing/${orgId}/plans`"
                class="inline-flex items-center gap-1 text-sm font-medium text-amber-700 hover:text-amber-800 dark:text-amber-300 dark:hover:text-amber-200">
                {{ t('web.billing.overview.view_plans_action') }}
                <OIcon
                  collection="heroicons"
                  name="arrow-right"
                  class="size-4"
                  aria-hidden="true" />
              </router-link>
            </div>
          </div>

          <div
            v-if="canViewAuditLogs"
            class="p-6">
            <SecretActivityTable :org-extid="orgId" />
          </div>
        </section>
      </div>
    </div>

    <ConfirmDialog
      v-if="isDeleteRevealed"
      :title="t('web.organizations.delete_organization_confirm_title')"
      :message="
        t('web.organizations.delete_organization_confirm_message', {
          name: organization?.display_name,
        })
      "
      type="danger"
      @confirm="confirmDelete"
      @cancel="cancelDelete" />
  </div>
</template>

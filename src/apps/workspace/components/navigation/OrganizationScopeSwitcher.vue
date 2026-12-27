<!-- src/apps/workspace/components/navigation/OrganizationScopeSwitcher.vue -->

<!--
  Organization Scope Switcher Component

  Allows users to switch between their organizations in the workspace header.
  Shows for any authenticated user with organizations (including default).

  A thin adapter over the shared <ScopeSwitcher> engine: it maps the available
  organizations into ScopeSwitcherItem[], supplies the org-specific visuals via
  slots, and translates the engine's `select` / `open-settings` events into
  route-aware navigation. The dropdown open/close behaviour — including the gear
  icon's close — lives entirely in ScopeSwitcher.

  Key behaviors:
  - Shows current organization with visual indicator
  - Dropdown menu with all available organizations
  - Links to organization management pages
  - Compact header-friendly design
-->

<script setup lang="ts">
import { useWorkspaceLabels } from '@/apps/workspace/composables/useWorkspaceLabels';
import OIcon from '@/shared/components/icons/OIcon.vue';
import type { ScopeSwitcherItem } from '@/shared/components/navigation/scopeSwitcher';
import ScopeSwitcher from '@/shared/components/navigation/ScopeSwitcher.vue';
import { useOrganizationStore } from '@/shared/stores/organizationStore';
import type { Organization } from '@/types/organization';
import type { ScopesAvailable } from '@/types/router';
import { MenuItem } from '@headlessui/vue';
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';
import {
  isNavigationFailure,
  NavigationFailureType,
  useRoute,
  useRouter,
  type RouteLocationRaw,
} from 'vue-router';

/**
 * Props for controlling switcher behavior from parent
 */
interface Props {
  /** When true, switcher shows current org but dropdown is disabled */
  locked?: boolean;
}

const props = withDefaults(defineProps<Props>(), {
  locked: false,
});

const { t } = useI18n();
const route = useRoute();
const router = useRouter();
const organizationStore = useOrganizationStore();

/**
 * Get the onOrgSwitch navigation target from route meta
 */
const onOrgSwitch = computed<string | undefined>(() => {
  const scopesAvailable = route.meta?.scopesAvailable as ScopesAvailable | undefined;
  return scopesAvailable?.onOrgSwitch;
});

// Note: Organizations are fetched by OrganizationContextBar parent component

/**
 * All organizations available for display (including default)
 */
const visibleOrganizations = computed<Organization[]>(() => organizationStore.organizations);

/**
 * Current selected organization (selected one, or first available)
 */
const currentOrganization = computed<Organization | null>(() => {
  if (organizationStore.currentOrganization) {
    return organizationStore.currentOrganization;
  }
  return visibleOrganizations.value[0] || null;
});

/**
 * Should component be visible - when user has any organizations
 */
const shouldShow = computed(() => organizationStore.hasOrganizations);

/**
 * Check if an organization is this user's default. Not `is_default`: that
 * marks the OWNER's auto-created workspace, so it is also true on someone
 * else's default workspace the user was invited into.
 */
const isDefaultOrg = (org: Organization | null): boolean => org?.is_current_user_default ?? false;

/**
 * Check if current organization is the default
 */
const isCurrentOrgDefault = computed(() => isDefaultOrg(currentOrganization.value));

/**
 * Check if an organization has a paid plan
 * Paid = planid exists and doesn't start with "free"
 */
const hasPaidPlan = (org: Organization): boolean => {
  if (!org.planid) return false;
  return !org.planid.toLowerCase().startsWith('free');
};

/**
 * Get initials for organization avatar (first letter)
 */
const getOrganizationInitial = (org: Organization): string =>
  (org.display_name || org.objid || 'O').charAt(0).toUpperCase();

const { workspaceCode, workspaceLabel } = useWorkspaceLabels(visibleOrganizations);
const getOrganizationDisplayName = (org: Organization): string =>
  workspaceLabel(org) || org.objid || t('web.organizations.organization');

const currentLabel = computed(() =>
  currentOrganization.value ? getOrganizationDisplayName(currentOrganization.value) : undefined
);
const currentCode = computed(() =>
  currentOrganization.value ? workspaceCode(currentOrganization.value) : undefined
);
const triggerLabel = computed(() => {
  const action = t('web.organizations.select_organization');
  return currentCode.value ? `${action} – ${currentLabel.value}` : action;
});

/**
 * Check if an organization is the currently selected one
 */
const isCurrentOrganization = (org: Organization): boolean =>
  currentOrganization.value?.objid === org.objid;

/**
 * Stable id for an org row: its extid, falling back to objid for orgs that have
 * no extid (which also means no settings/gear).
 */
const idForOrg = (org: Organization): string => org.extid ?? org.objid;

/** id → org lookup, used by the row slots to recover the source object. */
const orgById = computed<Record<string, Organization>>(() => {
  const map: Record<string, Organization> = {};
  for (const org of visibleOrganizations.value) map[idForOrg(org)] = org;
  return map;
});

/** Resolve a row id back to its organization. */
const orgForId = (id: string): Organization | undefined => orgById.value[id];

/**
 * Whether the settings route (/org/:extid, requiresOrgRole: 'admin') will let
 * this user in: the org has an extid to navigate to and the user is its owner
 * or an admin. An unknown role gets no gear.
 */
const canOpenSettings = (org: Organization): boolean =>
  !!org.extid && (org.current_user_role === 'owner' || org.current_user_role === 'admin');

/**
 * The normalized rows handed to the engine. The engine never sees a raw org.
 */
const organizationItems = computed<ScopeSwitcherItem[]>(() =>
  visibleOrganizations.value.map((org) => ({
    id: idForOrg(org),
    label: getOrganizationDisplayName(org),
    isCurrent: isCurrentOrganization(org),
    // Gear (settings) shows only on rows whose settings page would open.
    hasSettings: canOpenSettings(org),
  }))
);

/**
 * The route a switch to `org` navigates to, from the route's onOrgSwitch meta.
 * null when the route configures no navigation or the target cannot be built.
 */
const switchTargetFor = (org: Organization): RouteLocationRaw | null => {
  const switchTarget = onOrgSwitch.value;
  if (!switchTarget) {
    // No navigation configured, just update store (current behavior)
    return null;
  }

  if (switchTarget === 'same') {
    if (!org.extid) {
      console.warn('[OrganizationScopeSwitcher] Cannot navigate: org missing extid', org.objid);
      return null;
    }
    if (!route.name) {
      // Anonymous route: a name-based push is impossible. Warn (consistent with
      // the missing-extid branches) rather than failing silently.
      console.warn('[OrganizationScopeSwitcher] Cannot navigate: current route has no name');
      return null;
    }
    return { name: route.name, params: { ...route.params, extid: org.extid } };
  }

  if (switchTarget.includes(':extid')) {
    if (!org.extid) {
      console.warn('[OrganizationScopeSwitcher] Cannot navigate: org missing extid', org.objid);
      return null;
    }
    return switchTarget.replaceAll(':extid', org.extid);
  }

  // Path without :extid - navigate directly
  return switchTarget;
};

/**
 * Handle organization selection with optional route-aware navigation.
 * The engine has already dismissed the dropdown before emitting `select`.
 *
 * selectOrganization switches in-app at once and records the choice in the
 * server session (fire-and-forget) so it survives a page load.
 *
 * When the switch navigates, the organization changes only once the page has
 * let the navigation through. The page can refuse it (an unsaved-changes guard
 * the user cancels), and the page then still shows the previous organization;
 * switching first would leave this switcher, the domain switcher's list and
 * the API's organization header all naming an organization the page does not
 * show. The switch is made from a one-shot beforeResolve hook: that runs after
 * the page's leave and update guards and before the destination renders, so
 * the destination mounts, and fetches, under the organization it was opened
 * for. A refused navigation never reaches the hook. A duplicated navigation
 * (the page is already where the switch goes) runs no guards, so it switches
 * directly.
 *
 * The hook is global, and it stays registered until the switch's push
 * settles. A navigation that another one replaced settles only once its
 * pending guard returns (a route chunk still loading, say), and meanwhile the
 * replacing navigation runs the hook too. So the hook acts only on a
 * navigation to where the switch goes (or one a guard redirected from there),
 * and only for the latest switch: a switch that a later one replaced does
 * nothing.
 */
let latestSwitch = 0;

const onSelect = async (id: string): Promise<void> => {
  const org = orgForId(id);
  if (!org) return;

  const target = switchTargetFor(org);
  if (!target) {
    void organizationStore.selectOrganization(org);
    return;
  }

  const switchId = ++latestSwitch;
  const switchPath = router.resolve(target).fullPath;
  const removeHook = router.beforeResolve((to) => {
    if ((to.redirectedFrom ?? to).fullPath !== switchPath) return;
    removeHook();
    if (switchId === latestSwitch) void organizationStore.selectOrganization(org);
  });
  let failure;
  try {
    failure = await router.push(target);
  } finally {
    removeHook();
  }
  if (isNavigationFailure(failure, NavigationFailureType.duplicated)) {
    void organizationStore.selectOrganization(org);
  }
};

/**
 * Navigate to organization management page (requires extid).
 * The engine has already dismissed the dropdown.
 */
const onOpenSettings = (id: string): void => {
  const org = orgForId(id);
  if (!org?.extid) {
    // Cannot navigate without extid - gear icon should be hidden for these orgs
    console.warn('[OrganizationScopeSwitcher] Cannot navigate: org missing extid', org?.objid);
    return;
  }
  router.push(`/org/${org.extid}`);
};

/**
 * Whether /orgs will let this user in, so the footer link is not a dead end.
 * Mirrors the route's guard, anyOrgMeetsRole(store, 'owner') in
 * src/router/guards.routes.ts: met when the user owns any org in the list.
 */
const canOpenOrganizationsList = computed(() =>
  visibleOrganizations.value.some((org) => org.current_user_role === 'owner')
);

/**
 * Navigate to manage organizations page
 */
const navigateToManageOrganizations = (close?: () => void): void => {
  close?.();
  router.push('/orgs');
};
</script>

<template>
  <ScopeSwitcher
    v-if="shouldShow"
    :items="organizationItems"
    :header="t('web.organizations.my_organizations')"
    :locked="props.locked"
    :can-manage="canOpenOrganizationsList"
    :trigger-aria-label="triggerLabel"
    :trigger-title="currentLabel"
    :locked-title="t('web.organizations.switcher_locked')"
    :settings-label="t('web.organizations.organization_settings')"
    testid="org-scope-switcher"
    item-testid="org-menu-item"
    @select="onSelect"
    @open-settings="onOpenSettings">
    <!-- Trigger: org avatar + current org name -->
    <template #trigger>
      <!-- The compact header normally shows only an initial. -->
      <span
        v-if="currentCode"
        class="font-mono text-xs lg:hidden"
        aria-hidden="true">
        {{ currentCode }}
      </span>
      <span
        v-else-if="currentOrganization"
        class="flex size-5 items-center justify-center rounded text-xs font-bold"
        :class="
          isCurrentOrgDefault
            ? 'bg-gray-200 dark:bg-gray-700'
            : 'bg-brand-500 text-white dark:bg-brand-500'
        "
        aria-hidden="true">
        <OIcon
          v-if="isCurrentOrgDefault"
          collection="heroicons"
          name="building-office"
          class="size-3.5 text-gray-600 dark:text-gray-300" />
        <template v-else>{{ getOrganizationInitial(currentOrganization) }}</template>
      </span>
      <span
        class="hidden max-w-[80px] truncate lg:inline lg:max-w-[120px]"
        :title="currentLabel">
        {{ currentLabel ?? t('web.organizations.select_organization') }}
      </span>
    </template>

    <!-- Row leading avatar -->
    <template #item-visual="{ item }">
      <span
        class="flex size-5 items-center justify-center rounded text-xs font-bold"
        :class="[
          orgForId(item.id) && isDefaultOrg(orgForId(item.id)!)
            ? 'bg-gray-200 dark:bg-gray-700'
            : item.isCurrent
              ? 'bg-gray-600 text-white dark:bg-brand-500'
              : 'bg-gray-300 text-gray-700 dark:bg-gray-600 dark:text-gray-200',
        ]"
        aria-hidden="true">
        <OIcon
          v-if="orgForId(item.id) && isDefaultOrg(orgForId(item.id)!)"
          collection="heroicons"
          name="building-office"
          class="size-3.5 text-gray-600 dark:text-gray-300" />
        <template v-else-if="orgForId(item.id)">
          {{ getOrganizationInitial(orgForId(item.id)!) }}
        </template>
      </span>
    </template>

    <!-- Paid plan badge -->
    <template #item-badge="{ item }">
      <span
        v-if="orgForId(item.id) && hasPaidPlan(orgForId(item.id)!)"
        class="ml-1.5 inline-flex items-center rounded bg-brand-100 px-1.5 py-0.5 text-[10px] font-semibold tracking-wide text-brand-700 uppercase dark:bg-brand-900/50 dark:text-brand-300">
        {{ t('web.organizations.paid_badge') }}
      </span>
    </template>

    <!-- Manage Organizations link -->
    <template #footer="{ close }">
      <MenuItem v-slot="{ active }" @click="navigateToManageOrganizations(close)">
        <button
          type="button"
          class="mx-2 w-[calc(100%-1rem)] cursor-pointer rounded-md px-2 py-2 text-left transition-colors duration-150 select-none"
          :class="active ? 'bg-gray-100 dark:bg-gray-700' : ''"
          data-testid="org-scope-manage-link">
          <span class="flex items-center gap-2">
            <OIcon
              collection="heroicons"
              name="cog-6-tooth"
              class="size-4 text-gray-500 dark:text-gray-400"
              aria-hidden="true" />
            <span class="text-sm text-gray-700 dark:text-gray-300">
              {{ t('web.organizations.manage_organizations') }}
            </span>
          </span>
        </button>
      </MenuItem>
    </template>
  </ScopeSwitcher>
</template>

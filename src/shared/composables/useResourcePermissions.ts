// src/shared/composables/useResourcePermissions.ts

/**
 * Resource-scoped permission checks via the permissions API.
 *
 * Unlike useOrgPermissions (which derives permissions from the context bar's
 * current org), this composable fetches authoritative permissions from the
 * backend for a specific resource. Use this for:
 *
 * - Route guards that validate deep links (e.g. /org/:id/domains/:domainId)
 * - UI controls that need permissions for a resource other than the active org
 * - Any case where the context bar's org doesn't match the resource's org
 *
 * @see apps/api/account/logic/account/get_permissions.rb
 */

import { computed, onScopeDispose, ref, shallowRef, watch, type Ref } from 'vue';
import { useApi } from '@/shared/composables/useApi';
import {
  bulkPermissionsResponseSchema,
  singleResourcePermissionsResponseSchema,
  type BulkPermissionsResponse,
  type SingleResourcePermissionsResponse,
  type OrganizationPermissions,
  type DomainPermissions,
} from '@/schemas/api/account/responses/permissions';

export type ResourceType = 'domain' | 'organization';

const PERMISSIONS = '/api/account/permissions';

export interface FetchPermissionsOptions {
  /**
   * Set by a caller no person asked, such as a status poll on a timer. The
   * request is sent with `X-Session-Activity: passive` so it does not count
   * as session activity.
   */
  passive?: boolean;
}

export interface UseResourcePermissionsReturn {
  isLoading: Ref<boolean>;
  error: Ref<string | null>;
  fetchAllPermissions: (
    options?: FetchPermissionsOptions
  ) => Promise<BulkPermissionsResponse | null>;
  fetchResourcePermissions: (
    resourceType: ResourceType,
    resourceId: string
  ) => Promise<SingleResourcePermissionsResponse | null>;
  allPermissions: Ref<BulkPermissionsResponse | null>;
  getOrgPermissions: (orgExtid: string) => OrganizationPermissions | null;
  getDomainPermissions: (domainExtid: string) => DomainPermissions | null;
  canAccess: (resourceType: ResourceType, resourceId: string) => Promise<boolean>;
  canEdit: (resourceType: ResourceType, resourceId: string) => Promise<boolean>;
}

function handleFetchError(
  err: unknown,
  errorRef: Ref<string | null>
): void {
  const axiosErr = err as { response?: { status?: number; data?: { error?: string } } };
  if (axiosErr?.response?.status === 403) {
    errorRef.value = 'Access denied';
  } else if (axiosErr?.response?.status === 404) {
    errorRef.value = 'Resource not found';
  } else {
    errorRef.value = axiosErr?.response?.data?.error || 'Failed to load permissions';
  }
}

function findOrgPermissions(
  allPermissions: BulkPermissionsResponse | null,
  orgExtid: string
): OrganizationPermissions | null {
  if (!allPermissions) return null;
  return allPermissions.organizations.find(org => org.extid === orgExtid) ?? null;
}

function findDomainPermissions(
  allPermissions: BulkPermissionsResponse | null,
  domainExtid: string
): DomainPermissions | null {
  if (!allPermissions) return null;
  for (const org of allPermissions.organizations) {
    const domain = org.domains.find(d => d.extid === domainExtid);
    if (domain) return domain;
  }
  return null;
}

export function useResourcePermissions(): UseResourcePermissionsReturn {
  const $api = useApi();
  const isLoading = ref(false);
  const error = ref<string | null>(null);
  const allPermissions = ref<BulkPermissionsResponse | null>(null);

  async function fetchAllPermissions(
    options: FetchPermissionsOptions = {}
  ): Promise<BulkPermissionsResponse | null> {
    isLoading.value = true;
    error.value = null;
    try {
      // `passive` is a per-request option; it is never set as a default.
      const passive = options.passive === true;
      const request = passive ? $api.get(PERMISSIONS, { passive }) : $api.get(PERMISSIONS);
      const response = await request;
      const validated = bulkPermissionsResponseSchema.parse(response.data);
      allPermissions.value = validated;
      return validated;
    } catch (err: unknown) {
      handleFetchError(err, error);
      return null;
    } finally {
      isLoading.value = false;
    }
  }

  async function fetchResourcePermissions(
    resourceType: ResourceType,
    resourceId: string
  ): Promise<SingleResourcePermissionsResponse | null> {
    isLoading.value = true;
    error.value = null;
    try {
      const response = await $api.get('/api/account/permissions', {
        params: { resource_type: resourceType, resource_id: resourceId },
      });
      return singleResourcePermissionsResponseSchema.parse(response.data);
    } catch (err: unknown) {
      handleFetchError(err, error);
      return null;
    } finally {
      isLoading.value = false;
    }
  }

  const getOrgPermissions = (extid: string) => findOrgPermissions(allPermissions.value, extid);
  const getDomainPermissions = (extid: string) =>
    findDomainPermissions(allPermissions.value, extid);

  async function canAccess(resourceType: ResourceType, resourceId: string): Promise<boolean> {
    if (allPermissions.value) {
      const perms = resourceType === 'organization'
        ? getOrgPermissions(resourceId)?.permissions
        : getDomainPermissions(resourceId)?.permissions;
      return perms?.can_view ?? false;
    }
    const result = await fetchResourcePermissions(resourceType, resourceId);
    return result?.permissions.can_view ?? false;
  }

  async function canEdit(resourceType: ResourceType, resourceId: string): Promise<boolean> {
    if (allPermissions.value) {
      const perms = resourceType === 'organization'
        ? getOrgPermissions(resourceId)?.permissions
        : getDomainPermissions(resourceId)?.permissions;
      return perms?.can_edit ?? false;
    }
    const result = await fetchResourcePermissions(resourceType, resourceId);
    return result?.permissions.can_edit ?? false;
  }

  return {
    isLoading, error, fetchAllPermissions, fetchResourcePermissions,
    allPermissions, getOrgPermissions, getDomainPermissions, canAccess, canEdit,
  };
}

/** Only return permissions for the organization named by the caller. */
export function useOrganizationPermissionLookup() {
  const { fetchResourcePermissions } = useResourcePermissions();
  return async (orgExtid: string) => {
    const record = await fetchResourcePermissions('organization', orgExtid);
    if (record?.resource_type !== 'organization' || record.resource_id !== orgExtid) return null;
    return record.organization.extid === orgExtid ? record : null;
  };
}

/** Check both IDs so a permission cannot be reused under another organization. */
export function useDomainPermissionLookup() {
  const { fetchResourcePermissions } = useResourcePermissions();
  return async (orgId: string, domainId: string) => {
    const record = await fetchResourcePermissions('domain', domainId);
    if (record?.resource_type !== 'domain' || record.resource_id !== domainId ||
        record.organization.extid !== orgId) return undefined;
    return record;
  };
}

export function useDomainSsoPermissionLookup() {
  const lookup = useDomainPermissionLookup();
  return async (orgId: string, domainId: string) => {
    const record = await lookup(orgId, domainId);
    return record && { allowed: record.permissions.can_manage_sso, role: record.membership.role };
  };
}

export function useTargetDomainPermissions(orgId: () => string, domainId: () => string) {
  const lookup = useDomainPermissionLookup();
  const permission = shallowRef<Awaited<ReturnType<typeof lookup>>>();
  const isLoading = ref(false);
  let request = 0;
  async function refresh() {
    const current = ++request;
    permission.value = undefined;
    isLoading.value = true;
    const record = orgId() && domainId() ? await lookup(orgId(), domainId()) : undefined;
    if (request === current) {
      permission.value = record;
      isLoading.value = false;
    }
  }
  watch([orgId, domainId], refresh, { immediate: true, flush: 'sync' });
  onScopeDispose(() => { request++; });
  return { permission, isLoading, refresh };
}

export function useTenantSsoPermissions(orgId: () => string, domainId: () => string) {
  const { permission, isLoading, refresh } = useTargetDomainPermissions(orgId, domainId);
  const canManageSso = computed(() => permission.value?.permissions.can_manage_sso);
  const canViewDomain = computed(() => permission.value?.permissions.can_view === true);
  const domain = computed(() => canManageSso.value ? permission.value?.domain : undefined);
  return { canManageSso, canViewDomain, domain, isLoading, refresh };
}

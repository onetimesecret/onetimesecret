// src/shared/stores/membersStore.ts

/**
 * Pinia store for managing organization members
 * Handles fetching, updating roles, and removing members
 */

import {
  memberDeleteResponseSchema,
  memberResponseSchema,
  membersResponseSchema,
} from '@/schemas/api/organizations';
import { useApi } from '@/shared/composables/useApi';
import { readCoordinatorDisposition } from '@/shared/stores/authStore';
import type {
  OrganizationMember,
  OrganizationRole,
  UpdateMemberRolePayload,
} from '@/types/organization';
import { updateMemberRolePayloadSchema } from '@/types/organization';
import { gracefulParse } from '@/utils/schemaValidation';
import { isAxiosError, isCancel } from 'axios';
import { defineStore } from 'pinia';
import { computed, ref, shallowReactive } from 'vue';

function memberChangeOutcomeUnknown(error: unknown): boolean {
  if (!isAxiosError(error) || isCancel(error) || readCoordinatorDisposition(error)) return false;
  const status = error.response?.status;
  return status === undefined || status === 408 || status >= 500;
}

/* eslint-disable max-lines-per-function */
export const useMembersStore = defineStore('members', () => {
  const $api = useApi();

  // State
  const members = ref<OrganizationMember[]>([]);
  const currentOrgExtid = ref<string | null>(null);
  const _initialized = ref(false);
  const reading = ref(false);
  const pendingChanges = shallowReactive(new Set<{ orgExtid: string }>());
  const loadFailed = ref(false);
  let abortController: AbortController | null = null;

  // Getters
  // A verification read finishes before the change has checked its result.
  // Keep this workspace busy until that check can use the returned rows.
  const loading = computed(() =>
    reading.value || [...pendingChanges].some(change => change.orgExtid === currentOrgExtid.value)
  );
  const memberCount = computed(() => members.value.length);

  const isInitialized = computed(() => _initialized.value);

  const getMemberById = computed(
    () =>
      (extid: string): OrganizationMember | undefined =>
        members.value.find((m) => m.extid === extid)
  );

  const getMembersByRole = computed(
    () =>
      (role: OrganizationRole): OrganizationMember[] =>
        members.value.filter((m) => m.role === role)
  );

  const owners = computed(() => getMembersByRole.value('owner'));
  const admins = computed(() => getMembersByRole.value('admin'));

  // Actions

  /**
   * Abort ongoing requests
   */
  function abort() {
    if (abortController) {
      abortController.abort();
      abortController = null;
      reading.value = false;
    }
  }

  /**
   * Fetch all members for an organization
   */
  async function fetchMembers(orgExtid: string): Promise<OrganizationMember[]> {
    // Drop the previous rows and their actions before the new request can fail.
    $reset();
    abortController = new AbortController();
    const { signal } = abortController;
    currentOrgExtid.value = orgExtid;
    reading.value = true;

    try {
      const response = await $api.get(`/api/organizations/${orgExtid}/members`, { signal });
      if (signal.aborted) return [];

      const result = gracefulParse(membersResponseSchema, response.data, 'MembersResponse');
      if (
        !result.ok ||
        result.data.count !== result.data.records.length ||
        (response.data.organization_id !== undefined && response.data.organization_id !== orgExtid)
      ) {
        loadFailed.value = true;
        return [];
      }

      members.value = result.data.records;
      _initialized.value = true;
      return members.value;
    } catch (error) {
      if (signal.aborted) return [];
      loadFailed.value = true;
      throw error;
    } finally {
      if (!signal.aborted) {
        abortController = null;
        reading.value = false;
      }
    }
  }

  async function refreshCurrentRoster(orgExtid: string) {
    if (currentOrgExtid.value !== orgExtid) return;
    try {
      return await fetchMembers(orgExtid);
    } catch {
      // Keep the write's outcome. The Members panel offers a retry for the read.
    }
  }

  async function changeMember<T>(
    orgExtid: string,
    change: (roster: OrganizationMember[]) => Promise<T>
  ): Promise<T> {
    const roster = members.value;
    const pending = { orgExtid };
    pendingChanges.add(pending);

    try {
      return await change(roster);
    } catch (error) {
      // Another admin may have removed this member. Only a fresh list can
      // tell us which rows are still valid. Never replay the write.
      if (isAxiosError(error) && error.response?.status === 404) {
        await refreshCurrentRoster(orgExtid);
      }
      throw error;
    } finally {
      pendingChanges.delete(pending);
    }
  }

  // The user may have left and returned while the change was in flight.
  // A read started on that visit can still contain the pre-change rows.
  async function applyMemberChange(
    orgExtid: string,
    roster: OrganizationMember[],
    memberExtid: string,
    updated?: OrganizationMember
  ) {
    if (members.value !== roster) {
      return refreshCurrentRoster(orgExtid);
    }

    const index = roster.findIndex((m) => m.extid === memberExtid);
    if (index === -1) return;
    if (updated) roster[index] = updated;
    else roster.splice(index, 1);
  }

  /**
   * Update a member's role
   */
  async function updateMemberRole(
    orgExtid: string,
    memberExtid: string,
    payload: UpdateMemberRolePayload
  ): Promise<OrganizationMember> {
    return changeMember(orgExtid, async (roster) => {
      const payloadResult = gracefulParse(updateMemberRolePayloadSchema, payload, 'UpdateMemberRolePayload');
      if (!payloadResult.ok) {
        throw new Error('Invalid member role update data.');
      }

      const { role } = payloadResult.data;

      // Only the list returned by this check can confirm the role. Another
      // workspace or a newer request may have replaced it during the read.
      const verifyRoleChange = async (error: unknown) => {
        const refreshed = await refreshCurrentRoster(orgExtid);
        if (refreshed === members.value) {
          const member = refreshed.find((row) => row.extid === memberExtid);
          if (member?.role === role) return member;
        }
        throw error;
      };

      let response;
      try {
        response = await $api.patch(
          `/api/organizations/${orgExtid}/members/${memberExtid}/role`,
          payloadResult.data
        );
      } catch (error) {
        if (!memberChangeOutcomeUnknown(error)) throw error;
        return verifyRoleChange(error);
      }

      const memberResult = gracefulParse(memberResponseSchema, response.data, 'MemberResponse');
      if (
        !memberResult.ok ||
        memberResult.data.record.extid !== memberExtid ||
        memberResult.data.record.role !== role ||
        (response.data.organization_id !== undefined && response.data.organization_id !== orgExtid)
      ) {
        return verifyRoleChange(new Error('Unable to confirm member role.'));
      }

      await applyMemberChange(orgExtid, roster, memberExtid, memberResult.data.record);

      return memberResult.data.record;
    });
  }

  // A lost reply does not tell us whether the removal took effect. Only
  // accept absence on the list this request loaded, never a reset or a
  // different workspace's list. A failed read leaves the panel retryable.
  async function verifyRemoval(orgExtid: string, memberExtid: string, error: unknown) {
    const refreshed = await refreshCurrentRoster(orgExtid);
    if (refreshed !== members.value || refreshed.some((member) => member.extid === memberExtid)) {
      throw error;
    }
  }

  /**
   * Remove a member from the organization
   */
  async function removeMember(orgExtid: string, memberExtid: string): Promise<void> {
    return changeMember(orgExtid, async (roster) => {
      let response;
      try {
        response = await $api.delete(`/api/organizations/${orgExtid}/members/${memberExtid}`);
      } catch (error) {
        if (!memberChangeOutcomeUnknown(error)) throw error;
        return verifyRemoval(orgExtid, memberExtid, error);
      }

      const result = gracefulParse(memberDeleteResponseSchema, response.data, 'MemberDeleteResponse');
      if (!result.ok || !result.data.deleted || result.data.member_extid !== memberExtid) {
        return verifyRemoval(orgExtid, memberExtid, new Error('Unable to confirm member removal.'));
      }

      await applyMemberChange(orgExtid, roster, memberExtid);
    });
  }

  /**
   * Reset the store
   */
  function $reset() {
    abort();
    members.value = [];
    currentOrgExtid.value = null;
    loadFailed.value = false;
    _initialized.value = false;
    reading.value = false;
  }

  return {
    // State
    members,
    currentOrgExtid,
    loadFailed,
    _initialized,

    // Getters
    loading,
    memberCount,
    isInitialized,
    getMemberById,
    getMembersByRole,
    owners,
    admins,

    // Actions
    fetchMembers,
    updateMemberRole,
    removeMember,
    abort,
    $reset,
  };
});

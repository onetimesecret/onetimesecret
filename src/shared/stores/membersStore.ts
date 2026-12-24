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
import type {
  OrganizationMember,
  OrganizationRole,
  UpdateMemberRolePayload,
} from '@/types/organization';
import { updateMemberRolePayloadSchema } from '@/types/organization';
import { gracefulParse } from '@/utils/schemaValidation';
import { useApi } from '@/shared/composables/useApi';
import { defineStore } from 'pinia';
import { computed, ref } from 'vue';

/* eslint-disable max-lines-per-function */
export const useMembersStore = defineStore('members', () => {
  const $api = useApi();

  // State
  const members = ref<OrganizationMember[]>([]);
  const currentOrgExtid = ref<string | null>(null);
  const _initialized = ref(false);
  const loading = ref(false);
  const loadFailed = ref(false);
  let abortController: AbortController | null = null;

  // Getters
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
      loading.value = false;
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
    loading.value = true;

    try {
      const response = await $api.get(`/api/organizations/${orgExtid}/members`, { signal });
      if (signal.aborted) return [];

      const result = gracefulParse(membersResponseSchema, response.data, 'MembersResponse');
      if (!result.ok) {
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
        loading.value = false;
      }
    }
  }

  /**
   * Update a member's role
   */
  async function updateMemberRole(
    orgExtid: string,
    memberExtid: string,
    payload: UpdateMemberRolePayload
  ): Promise<OrganizationMember> {
    const roster = members.value;
    loading.value = true;

    try {
      const payloadResult = gracefulParse(updateMemberRolePayloadSchema, payload, 'UpdateMemberRolePayload');
      if (!payloadResult.ok) {
        throw new Error('Invalid member role update data.');
      }

      const response = await $api.patch(
        `/api/organizations/${orgExtid}/members/${memberExtid}/role`,
        payloadResult.data
      );

      const memberResult = gracefulParse(memberResponseSchema, response.data, 'MemberResponse');
      if (!memberResult.ok) {
        throw new Error('Unable to update member role. Please try again.');
      }

      // A later fetch replaces the array, even if both workspaces share a member.
      const index = roster.findIndex((m) => m.extid === memberExtid);
      if (index !== -1 && members.value === roster) {
        roster[index] = memberResult.data.record;
      }

      return memberResult.data.record;
    } finally {
      if (members.value === roster) loading.value = false;
    }
  }

  /**
   * Remove a member from the organization
   */
  async function removeMember(orgExtid: string, memberExtid: string): Promise<void> {
    const roster = members.value;
    loading.value = true;

    try {
      const response = await $api.delete(
        `/api/organizations/${orgExtid}/members/${memberExtid}`
      );

      const deleteResult = gracefulParse(memberDeleteResponseSchema, response.data, 'MemberDeleteResponse');
      if (!deleteResult.ok) {
        throw new Error('Unable to remove member. Please try again.');
      }

      const index = roster.findIndex((m) => m.extid === memberExtid);
      if (index !== -1 && members.value === roster) roster.splice(index, 1);
    } finally {
      if (members.value === roster) loading.value = false;
    }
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
    loading.value = false;
  }

  return {
    // State
    members,
    currentOrgExtid,
    loadFailed,
    loading,
    _initialized,

    // Getters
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

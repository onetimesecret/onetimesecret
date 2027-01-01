<!-- src/apps/workspace/components/members/MembersTable.vue -->

<script setup lang="ts">
import MemberRoleSelector from '@/apps/workspace/components/members/MemberRoleSelector.vue';
import OIcon from '@/shared/components/icons/OIcon.vue';
import ConfirmDialog from '@/shared/components/modals/ConfirmDialog.vue';
import { useMembersManager } from '@/shared/composables/useMembersManager';
import { useDomainsStore } from '@/shared/stores';
import type { OrganizationMember, OrganizationRole } from '@/types/organization';
import { formatDisplayDate } from '@/utils/format';
import { useConfirmDialog } from '@vueuse/core';
import { ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';

const domainsStore = useDomainsStore();

const getDomainName = (domainScopeId: string | null | undefined): string | null => {
  if (!domainScopeId) return null;
  const domain = domainsStore.records?.find(d => d.domainid === domainScopeId);
  return domain?.display_domain ?? null;
};

const { t } = useI18n();

const props = withDefaults(defineProps<{
  members: OrganizationMember[];
  orgExtid: string;
  isLoading: boolean;
  /** Compact mode hides the header and reduces padding */
  compact?: boolean;
  /** API-provided assignable roles; falls back to useMembersManager when absent */
  assignableRoles?: OrganizationRole[];
}>(), {
  compact: false,
});

const emit = defineEmits<{
  (e: 'member-updated', member: OrganizationMember): void;
  (e: 'member-removed', memberExtid: string): void;
}>();

const {
  canModifyMember,
  canChangeRole,
  getAssignableRoles,
  updateMemberRole,
  removeMember,
  getRoleLabel,
} = useMembersManager();

const { isRevealed, reveal, confirm, cancel } = useConfirmDialog();

const memberToRemove = ref<OrganizationMember | null>(null);
const feedback = ref<{ email: string; message: string; success: boolean } | null>(null);

// A row action can leave the result above the visible area.
const notice = ref<HTMLElement | null>(null);
watch(notice, (element) => {
  if (!element) return;
  const { left, right } = element.getBoundingClientRect();
  if (!feedback.value?.success || left < 0 || right > window.innerWidth) {
    element.scrollIntoView?.({ block: 'nearest', inline: 'nearest' });
  }
}, { flush: 'post' });

const handleRoleChange = async (member: OrganizationMember, newRole: OrganizationRole) => {
  if (newRole === member.role) return;

  feedback.value = null;
  const result = await updateMemberRole(props.orgExtid, member.extid, newRole);
  feedback.value = {
    email: member.email,
    success: !!result,
    message: result
      ? t('web.organizations.members.role_updated')
      : t('web.organizations.members.role_update_error'),
  };
  if (result) {
    emit('member-updated', result);
  }
};

const handleRemoveClick = async (member: OrganizationMember) => {
  memberToRemove.value = member;
  const { isCanceled } = await reveal();

  if (!isCanceled) {
    feedback.value = null;
    const success = await removeMember(props.orgExtid, member.extid);
    feedback.value = {
      email: member.email,
      success: !!success,
      message: success
        ? t('web.organizations.members.member_removed')
        : t('web.organizations.members.member_remove_error'),
    };
    if (success) {
      emit('member-removed', member.extid);
    }
  }

  memberToRemove.value = null;
};

const formatDate = (timestamp: number): string => formatDisplayDate(new Date(timestamp * 1000));

const getRoleBadgeClasses = (role: OrganizationRole): string => {
  const baseClasses =
    'inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-medium';

  switch (role) {
    case 'owner':
      return `${baseClasses} bg-amber-100 text-amber-800 dark:bg-amber-900/30 dark:text-amber-400`;
    case 'admin':
      return `${baseClasses} bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-400`;
    case 'member':
    default:
      return `${baseClasses} bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-300`;
  }
};
</script>

<template>
  <div>
    <section
      :class="[
        compact ? '' : 'rounded-lg bg-white/60 p-4 shadow-sm backdrop-blur-sm dark:bg-gray-900/60 sm:p-6 lg:p-8'
      ]"
      :aria-labelledby="compact ? undefined : 'members-heading'">
      <!-- Header Section (hidden in compact mode) -->
      <div
        v-if="!compact"
        class="mb-4 flex flex-col gap-4 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h1
            id="members-heading"
            class="text-xl font-medium tracking-tight text-gray-900 dark:text-white">
            {{ t('web.organizations.members.title') }}
          </h1>
          <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
            {{ t('web.organizations.members.description') }}
          </p>
        </div>
      </div>

      <div
        v-if="feedback"
        ref="notice"
        class="mb-4 flex scroll-my-20 items-start justify-between gap-3 rounded-md p-4 text-sm"
        :class="feedback.success
          ? 'bg-green-50 text-green-800 dark:bg-green-900 dark:text-green-100'
          : 'bg-red-50 text-red-800 dark:bg-red-900 dark:text-red-100'">
        <p :role="feedback.success ? 'status' : 'alert'">
          <bdi class="block font-medium wrap-anywhere">{{ feedback.email }}</bdi>
          {{ feedback.message }}
        </p>
        <button
          type="button"
          class="shrink-0 underline"
          @click="feedback = null">
          {{ t('web.LABELS.dismiss') }}
        </button>
      </div>

      <!-- Members Table -->
      <div :class="compact ? '' : 'relative rounded-lg border border-gray-200 dark:border-gray-700'">
        <table role="table" class="block w-full divide-y divide-gray-200 lg:table dark:divide-gray-700">
          <thead role="rowgroup" class="bg-gray-50 font-brand max-lg:sr-only dark:bg-gray-800">
            <tr role="row">
              <th
                role="columnheader"
                scope="col"
                class="px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500 dark:text-gray-400">
                {{ t('web.organizations.members.member') }}
              </th>
              <th
                role="columnheader"
                scope="col"
                class="px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500 dark:text-gray-400">
                {{ t('web.organizations.members.role') }}
              </th>
              <th
                role="columnheader"
                scope="col"
                class="px-4 py-3 text-left text-xs font-medium uppercase tracking-wider text-gray-500 dark:text-gray-400">
                {{ t('web.organizations.members.joined') }}
              </th>
              <th
                role="columnheader"
                scope="col"
                class="px-4 py-3 text-right text-xs font-medium uppercase tracking-wider text-gray-500 dark:text-gray-400">
                {{ t('web.organizations.members.actions') }}
              </th>
            </tr>
          </thead>

          <tbody role="rowgroup" class="block divide-y divide-gray-200 bg-white lg:table-row-group dark:divide-gray-700 dark:bg-gray-900">
            <tr
              v-for="member in members"
              :key="member.extid"
              role="row"
              class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-2 px-3 py-4 transition-colors duration-150 hover:bg-gray-50 lg:table-row dark:hover:bg-gray-800">
              <!-- Member Info -->
              <td role="cell" class="col-span-2 min-w-0 lg:w-full lg:px-4 lg:py-4">
                <div class="flex items-center gap-3">
                  <div
                    class="flex size-10 shrink-0 items-center justify-center rounded-full bg-gray-200 dark:bg-gray-700">
                    <OIcon
                      collection="heroicons"
                      name="user"
                      class="size-5 text-gray-500 dark:text-gray-400"
                      aria-hidden="true" />
                  </div>
                  <div class="min-w-0 wrap-anywhere">
                    <bdi class="block font-medium text-gray-900 dark:text-white">{{ member.email }}</bdi>
                    <div
                      v-if="member.provisioning_source || getDomainName(member.domain_scope_id)"
                      class="mt-0.5 text-xs text-gray-500 dark:text-gray-400">
                      <span v-if="member.provisioning_source">{{ member.provisioning_source }}</span>
                      <span v-if="member.provisioning_source && getDomainName(member.domain_scope_id)"> · </span>
                      <span v-if="getDomainName(member.domain_scope_id)">{{ getDomainName(member.domain_scope_id) }}</span>
                    </div>
                  </div>
                </div>
              </td>

              <!-- Role -->
              <td role="cell" class="min-w-0 lg:px-4 lg:py-4 lg:whitespace-nowrap">
                <MemberRoleSelector
                  v-if="canChangeRole(member)"
                  :model-value="member.role"
                  :available-roles="props.assignableRoles ?? getAssignableRoles()"
                  :disabled="isLoading"
                  @update:model-value="(role) => handleRoleChange(member, role)" />
                <span
                  v-else
                  :class="getRoleBadgeClasses(member.role)">
                  {{ getRoleLabel(member.role) }}
                </span>
              </td>

              <!-- Joined Date -->
              <td role="cell" class="col-span-2 text-sm text-gray-500 lg:px-4 lg:py-4 lg:whitespace-nowrap dark:text-gray-400">
                <span aria-hidden="true" class="lg:hidden">{{ t('web.organizations.members.joined') }} </span>
                {{ formatDate(member.joined_at) }}
              </td>

              <!-- Actions -->
              <td role="cell" class="col-start-2 row-start-2 text-right text-sm font-medium lg:px-4 lg:py-4 lg:whitespace-nowrap">
                <button
                  v-if="canModifyMember(member) && !member.is_current_user"
                  type="button"
                  :disabled="isLoading"
                  class="inline-flex min-h-10 min-w-10 items-center justify-center text-red-600 hover:text-red-900 disabled:cursor-not-allowed disabled:opacity-50 lg:min-h-0 lg:min-w-0 dark:text-red-400 dark:hover:text-red-300"
                  :aria-label="t('web.organizations.members.remove_member_title')"
                  @click="handleRemoveClick(member)">
                  <OIcon
                    collection="heroicons"
                    name="trash"
                    class="size-5" />
                </button>
                <span
                  v-else
                  class="hidden text-gray-400 lg:inline dark:text-gray-600">
                  --
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </section>

    <!-- Confirm Remove Dialog -->
    <ConfirmDialog
      v-if="isRevealed && memberToRemove"
      :title="t('web.organizations.members.remove_member_title')"
      :message="t('web.organizations.members.remove_member_confirm', { name: memberToRemove.email })"
      type="danger"
      @confirm="confirm"
      @cancel="cancel" />
  </div>
</template>

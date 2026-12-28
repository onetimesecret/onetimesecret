// src/tests/composables/useMembersManager.spec.ts

import { beforeEach, describe, expect, it, vi } from 'vitest';
import { effectScope, reactive, ref } from 'vue';

import { wrapError } from '@/schemas/errors';

import { useMembersManager } from '@/shared/composables/useMembersManager';
import { lenientExtIdSchema } from '@/types/identifiers';
import type { OrganizationMember, OrganizationRole } from '@/types/organization';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({ t: (key: string) => key }),
}));

const push = vi.fn();
vi.mock('vue-router', () => ({
  useRouter: () => ({ push }),
}));

const mockRemoveMember = vi.fn();
const mockMembers = ref<OrganizationMember[]>([]);
const mockMembersStore = reactive({
  members: mockMembers,
  loading: ref(false),
  memberCount: 0,
  getMemberById: (id: string) => mockMembers.value.find((m) => m.extid === id),
  removeMember: mockRemoveMember,
  updateMemberRole: vi.fn(),
  fetchMembers: vi.fn(),
});
const mockShow = vi.fn();
vi.mock('@/shared/stores', () => ({
  useMembersStore: () => mockMembersStore,
  useNotificationsStore: () => ({ show: mockShow }),
}));

const mockCurrentOrganization = ref<{ current_user_role?: OrganizationRole } | null>(null);
const mockOrgStore = reactive({ currentOrganization: mockCurrentOrganization });
vi.mock('@/shared/stores/organizationStore', () => ({
  useOrganizationStore: () => mockOrgStore,
}));

const member = (role: OrganizationRole, id = `mem_${role}`): OrganizationMember => ({
  extid: lenientExtIdSchema.parse(id),
  email: `${role}@example.com`,
  role,
  joined_at: 1704067200,
  is_owner: role === 'owner',
  is_current_user: false,
});

describe('useMembersManager', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockMembers.value = [];
    mockCurrentOrganization.value = null;
  });

  // The removal rules mirror OrganizationAPI RemoveMember#validate_removal!
  describe('canModifyMember', () => {
    it.each<[OrganizationRole, OrganizationRole, boolean]>([
      ['owner', 'admin', true],
      ['owner', 'member', true],
      ['owner', 'owner', false],
      ['admin', 'member', true],
      ['admin', 'admin', false],
      ['admin', 'owner', false],
      ['member', 'member', false],
      ['member', 'admin', false],
    ])('%s viewing a %s row → %s', (viewer, target, expected) => {
      mockCurrentOrganization.value = { current_user_role: viewer };
      const { canModifyMember } = useMembersManager();

      expect(canModifyMember(member(target))).toBe(expected);
    });

    it('is false without an organization role', () => {
      const { canModifyMember } = useMembersManager();

      expect(canModifyMember(member('member'))).toBe(false);
    });
  });

  describe('canChangeRole', () => {
    it.each<[OrganizationRole, OrganizationRole, boolean]>([
      ['owner', 'admin', true],
      ['owner', 'member', true],
      ['owner', 'owner', false],
      ['admin', 'member', false],
      ['admin', 'admin', false],
    ])('%s changing a %s → %s', (viewer, target, expected) => {
      mockCurrentOrganization.value = { current_user_role: viewer };
      const { canChangeRole } = useMembersManager();

      expect(canChangeRole(member(target))).toBe(expected);
    });
  });

  it.each(['removeMember', 'updateMemberRole', 'fetchMembers'] as const)(
    'does not navigate away from a new page when a late %s returns 404',
    async (action) => {
      mockCurrentOrganization.value = { current_user_role: 'owner' };
      const target = member('member');
      mockMembers.value = [target];
      const scope = effectScope();
      const manager = scope.run(useMembersManager)!;
      const missing = wrapError('Member unavailable', 'human', 'error', null, 404);
      const calls = {
        removeMember: () => manager.removeMember('first', target.extid),
        updateMemberRole: () => manager.updateMemberRole('first', target.extid, 'admin'),
        fetchMembers: () => manager.fetchMembers('first'),
      };
      mockMembersStore[action].mockRejectedValueOnce(missing);
      const pending = calls[action]();
      // Leave Members before the rejection reaches the async handler.
      scope.stop();

      expect(await pending).toBeUndefined();
      expect(push).not.toHaveBeenCalled();
      expect(mockShow).not.toHaveBeenCalled();
      expect(manager.error.value?.code).toBe(404);
      expect(manager.isLoading.value).toBe(false);
    }
  );

  it('dismisses its notice on leaving Members', async () => {
    mockCurrentOrganization.value = { current_user_role: 'owner' };
    const target = member('member');
    mockMembers.value = [target];
    const scope = effectScope();
    const manager = scope.run(useMembersManager)!;
    const dismiss = vi.fn();
    mockShow.mockReturnValueOnce(dismiss);

    await manager.removeMember('first', target.extid);
    expect(dismiss).not.toHaveBeenCalled();
    scope.stop();
    expect(dismiss).toHaveBeenCalledOnce();
  });

  it('dismisses the previous member notice when another change starts', async () => {
    mockCurrentOrganization.value = { current_user_role: 'owner' };
    const first = member('member');
    const second = member('admin');
    mockMembers.value = [first, second];
    const manager = useMembersManager();
    const dismissSuccess = vi.fn();
    const dismissError = vi.fn();
    mockShow.mockReturnValueOnce(dismissSuccess).mockReturnValueOnce(dismissError);
    mockMembersStore.updateMemberRole.mockRejectedValueOnce(
      wrapError('Request refused', 'human', 'error', null, 422)
    );

    await manager.removeMember('first', first.extid);
    expect(dismissSuccess).not.toHaveBeenCalled();
    const change = manager.updateMemberRole('first', second.extid, 'member');
    expect(dismissSuccess).toHaveBeenCalledOnce();
    await change;
    expect(dismissError).not.toHaveBeenCalled();

    await manager.removeMember('first', second.extid);
    expect(dismissError).toHaveBeenCalledOnce();
  });

  describe('removeMember', () => {
    it('refuses an admin removing another admin without calling the API', async () => {
      mockCurrentOrganization.value = { current_user_role: 'admin' };
      const target = member('admin');
      mockMembers.value = [target];
      const { removeMember } = useMembersManager();

      const result = await removeMember('on1abc123', target.extid);

      expect(result).toBeUndefined();
      expect(mockRemoveMember).not.toHaveBeenCalled();
      expect(mockShow).toHaveBeenCalledWith(
        'web.organizations.members.insufficient_permissions',
        'error',
        'top'
      );
    });

    it('lets an admin remove a member', async () => {
      mockCurrentOrganization.value = { current_user_role: 'admin' };
      const target = member('member');
      mockMembers.value = [target];
      mockRemoveMember.mockResolvedValue(undefined);
      const { removeMember } = useMembersManager();

      const result = await removeMember('on1abc123', target.extid);

      expect(result).toBe(true);
      expect(mockRemoveMember).toHaveBeenCalledWith('on1abc123', target.extid);
    });
  });
});

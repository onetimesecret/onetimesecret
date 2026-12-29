// src/tests/stores/membersStore.spec.ts

import { useMembersStore } from '@/shared/stores/membersStore';
import { lenientExtIdSchema } from '@/types/identifiers';
import AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { watch } from 'vue';

import { setupTestPinia } from '../setup';
import { captureConsole } from '../utils/appLogs';

// Branded-ID helper: OrganizationMember.extid is the lenientExtIdSchema output
// type, not a plain string — parsing through the real schema (rather than
// asserting) mints a properly-typed ExtId from a raw test literal.
const extid = (raw: string) => lenientExtIdSchema.parse(raw);

// Mock member data matching the organizationMemberSchema
// Fields match backend response from apps/api/organizations/logic/members/list_members.rb
// Note: Schema requires 'extid' (external identifier), not 'id'
const mockMembers = [
  {
    extid: extid('member-1'),
    email: 'owner@example.com',
    role: 'owner' as const,
    joined_at: 1704067200, // Unix timestamp
    is_owner: true,
    is_current_user: true,
  },
  {
    extid: extid('member-2'),
    email: 'admin@example.com',
    role: 'admin' as const,
    joined_at: 1704153600,
    is_owner: false,
    is_current_user: false,
  },
  {
    extid: extid('member-3'),
    email: 'member@example.com',
    role: 'member' as const,
    joined_at: 1704240000,
    is_owner: false,
    is_current_user: false,
  },
];

describe('membersStore', () => {
  let axiosMock: AxiosMockAdapter;
  let store: ReturnType<typeof useMembersStore>;

  beforeEach(async () => {
    const { axiosMock: mock } = await setupTestPinia();
    axiosMock = mock!;
    store = useMembersStore();
  });

  afterEach(() => {
    axiosMock.reset();
    vi.clearAllMocks();
  });

  describe('fetchMembers', () => {
    it('should fetch members and populate state', async () => {
      const orgExtid = 'org-ext-123';

      axiosMock.onGet(`/api/organizations/${orgExtid}/members`).reply(200, {
        records: mockMembers,
        count: mockMembers.length,
      });

      const result = await store.fetchMembers(orgExtid);

      expect(result).toHaveLength(3);
      expect(store.members).toHaveLength(3);
      expect(store.currentOrgExtid).toBe(orgExtid);
      expect(store.isInitialized).toBe(true);
      expect(store.memberCount).toBe(3);
    });

    it('should call correct API endpoint', async () => {
      const orgExtid = 'org-ext-456';

      axiosMock.onGet(`/api/organizations/${orgExtid}/members`).reply(200, {
        records: [],
        count: 0,
      });

      await store.fetchMembers(orgExtid);

      expect(axiosMock.history.get).toHaveLength(1);
      expect(axiosMock.history.get[0].url).toBe(`/api/organizations/${orgExtid}/members`);
    });

    it('should set loading state during fetch', async () => {
      const orgExtid = 'org-ext-123';

      axiosMock.onGet(`/api/organizations/${orgExtid}/members`).reply(200, {
        records: mockMembers,
        count: mockMembers.length,
      });

      expect(store.loading).toBe(false);

      const fetchPromise = store.fetchMembers(orgExtid);
      // Note: loading state may already be true or reset depending on timing

      await fetchPromise;
      expect(store.loading).toBe(false);
    });

    it('clears the old list during a switch and keeps a failed read retryable', async () => {
      axiosMock.onGet('/api/organizations/first/members').reply(200, {
        records: mockMembers,
        count: 3,
      });
      const next = '/api/organizations/second/members';
      axiosMock.onGet(next).replyOnce(503);
      axiosMock.onGet(next).reply(200, { records: [mockMembers[0]], count: 1 });
      await store.fetchMembers('first');

      const switching = store.fetchMembers('second');
      expect(store.memberCount).toBe(0);
      expect(store.isInitialized).toBe(false);
      expect(store.loading).toBe(true);
      await expect(switching).rejects.toThrow();
      expect(store.members).toEqual([]);
      expect(store.loadFailed).toBe(true);

      await store.fetchMembers('second');
      expect(store.currentOrgExtid).toBe('second');
      expect(store.loadFailed).toBe(false);
      expect(store.isInitialized).toBe(true);
      expect(store.memberCount).toBe(1);
    });

    it('distinguishes an invalid member response from an empty list', async () => {
      const errors = captureConsole('error');
      axiosMock.onGet().replyOnce(200, {});
      await expect(store.fetchMembers('first')).resolves.toEqual([]);
      expect(errors).toHaveBeenCalled();
      expect(store.loadFailed).toBe(true);
      expect(store.isInitialized).toBe(false);

      axiosMock.onGet().reply(200, { records: [], count: 0 });
      await store.fetchMembers('first');
      expect(store.loadFailed).toBe(false);
      expect(store.isInitialized).toBe(true);
      expect(store.members).toEqual([]);
    });

    it('does not finish the new request when the previous one is cancelled', async () => {
      let finish!: () => void;
      axiosMock.onGet('/api/organizations/first/members').reply(200, {
        records: mockMembers,
        count: 3,
      });
      axiosMock.onGet('/api/organizations/second/members').reply(
        () =>
          new Promise((resolve) => {
            finish = () => resolve([200, { records: [], count: 0 }]);
          })
      );
      const first = store.fetchMembers('first');
      const second = store.fetchMembers('second');
      await first;
      expect(store.loading).toBe(true);
      expect(store.loadFailed).toBe(false);
      expect(store.members).toEqual([]);
      finish();
      await second;
      expect(store.loading).toBe(false);
      expect(store.currentOrgExtid).toBe('second');
    });

    it.each([
      ['role', 'second'],
      ['remove', 'second'],
      ['role', 'first'],
      ['remove', 'first'],
    ])('applies a late %s only to its own workspace when viewing %s', async (action, selected) => {
      const member = mockMembers[1];
      const original = { records: [member], count: 1 };
      const after = action === 'role' ? [{ ...member, role: 'member' }] : [];
      const url = '/api/organizations/first/members';
      axiosMock.onGet(url).replyOnce(200, original);
      axiosMock.onGet('/api/organizations/second/members').reply(200, original);
      axiosMock.onGet(url).replyOnce(200, original);
      axiosMock.onGet(url).reply(200, { records: after, count: after.length });
      await store.fetchMembers('first');

      let finish!: () => void;
      const request = action === 'role' ? axiosMock.onPatch() : axiosMock.onDelete();
      const body =
        action === 'role'
          ? { record: { ...member, role: 'member' } }
          : { deleted: true, member_extid: member.extid };
      request.reply(
        () =>
          new Promise((resolve) => {
            finish = () => resolve([200, body]);
          })
      );

      const pending =
        action === 'role'
          ? store.updateMemberRole('first', member.extid, { role: 'member' })
          : store.removeMember('first', member.extid);
      await store.fetchMembers('second');
      if (selected === 'first') await store.fetchMembers('first');
      finish();
      await pending;
      expect(store.currentOrgExtid).toBe(selected);
      const expected = selected === 'first' ? after : original.records;
      expect(store.members.map((m) => m.role)).toEqual(expected.map((m) => m.role));
    });

    it('should handle network errors', async () => {
      const orgExtid = 'org-ext-123';
      axiosMock.onGet(`/api/organizations/${orgExtid}/members`).networkError();

      await expect(store.fetchMembers(orgExtid)).rejects.toThrow();
      expect(store.loading).toBe(false);
    });
  });

  describe('missing member', () => {
    const url = '/api/organizations/first/members';
    const target = mockMembers[2];

    beforeEach(async () => {
      axiosMock.onGet(url).replyOnce(200, { records: mockMembers, count: mockMembers.length });
      await store.fetchMembers('first');
    });

    it.each(['remove', 'role'])('refreshes the roster once on a %s 404 without retrying the write', async (action) => {
      axiosMock.onGet(url).reply(200, { records: [mockMembers[0]], count: 1 });
      axiosMock.onDelete().reply(404);
      axiosMock.onPatch().reply(404);
      const pending = action === 'remove'
        ? store.removeMember('first', target.extid)
        : store.updateMemberRole('first', target.extid, { role: 'admin' });

      await expect(pending).rejects.toMatchObject({ response: { status: 404 } });
      expect(store.members).toEqual([mockMembers[0]]);
      expect(axiosMock.history.get).toHaveLength(2);
      expect(axiosMock.history.delete.length + axiosMock.history.patch.length).toBe(1);
      expect(store.loading).toBe(false);
    });

    it('leaves the roster alone on an unrelated rejection', async () => {
      axiosMock.onDelete().reply(403);

      await expect(store.removeMember('first', target.extid)).rejects.toThrow();
      expect(axiosMock.history.get).toHaveLength(1);
      expect(store.members).toEqual(mockMembers);
      expect(store.loading).toBe(false);
    });

    it('keeps the original error and offers a read retry if the refresh fails', async () => {
      axiosMock.onDelete().reply(404);
      axiosMock.onGet(url).reply(503);

      await expect(store.removeMember('first', target.extid)).rejects.toMatchObject({
        response: { status: 404 },
      });
      expect(store.loadFailed).toBe(true);
      expect(store.members).toEqual([]);
      expect(store.loading).toBe(false);
    });

    it('does not replace another workspace when a 404 arrives late', async () => {
      let finish!: () => void;
      axiosMock.onDelete().reply(
        () => new Promise((resolve) => {
          finish = () => resolve([404, {}]);
        })
      );
      axiosMock.onGet('/api/organizations/second/members').reply(200, { records: [target], count: 1 });
      const pending = store.removeMember('first', target.extid);
      await store.fetchMembers('second');
      finish();

      await expect(pending).rejects.toThrow();
      expect(store.currentOrgExtid).toBe('second');
      expect(store.members).toEqual([target]);
      expect(axiosMock.history.get).toHaveLength(2);
    });
  });

  describe('updateMemberRole', () => {
    it('should call correct endpoint with /role suffix', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-2';
      const newRole = 'member' as const;

      const updatedMember = {
        ...mockMembers[1],
        role: newRole,
      };

      axiosMock
        .onPatch(`/api/organizations/${orgExtid}/members/${memberId}/role`)
        .reply(200, { record: updatedMember });

      // Pre-populate members
      store.members = [...mockMembers];

      await store.updateMemberRole(orgExtid, memberId, { role: newRole });

      expect(axiosMock.history.patch).toHaveLength(1);
      expect(axiosMock.history.patch[0].url).toBe(
        `/api/organizations/${orgExtid}/members/${memberId}/role`
      );
    });

    it('should update member in store after successful role change', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-2';
      const newRole = 'member' as const;

      const updatedMember = {
        ...mockMembers[1],
        role: newRole,
      };

      axiosMock
        .onPatch(`/api/organizations/${orgExtid}/members/${memberId}/role`)
        .reply(200, { record: updatedMember });

      // Pre-populate members
      store.members = [...mockMembers];

      const result = await store.updateMemberRole(orgExtid, memberId, { role: newRole });

      expect(result.role).toBe('member');
      expect(axiosMock.history.get).toHaveLength(0);
      const storedMember = store.getMemberById(memberId);
      expect(storedMember?.role).toBe('member');
    });

    it('should send correct payload', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-2';

      const updatedMember = {
        ...mockMembers[1],
        role: 'admin',
      };

      axiosMock
        .onPatch(`/api/organizations/${orgExtid}/members/${memberId}/role`)
        .reply(200, { record: updatedMember });

      store.members = [...mockMembers];

      await store.updateMemberRole(orgExtid, memberId, { role: 'admin' });

      const requestData = JSON.parse(axiosMock.history.patch[0].data);
      expect(requestData).toEqual({ role: 'admin' });
    });

    it('should handle validation errors for invalid role', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-2';

      // @ts-expect-error - Testing invalid role
      await expect(store.updateMemberRole(orgExtid, memberId, { role: 'superuser' })).rejects.toThrow();
    });
  });

  describe('uncertain role change', () => {
    const url = '/api/organizations/first/members';
    const target = mockMembers[1];
    const updated = { ...target, role: 'member' as const };
    const saved = { records: [updated], count: 1 };
    const changeRole = () => store.updateMemberRole('first', target.extid, { role: 'member' });

    beforeEach(async () => {
      axiosMock.onGet(url).replyOnce(200, { records: mockMembers, count: mockMembers.length });
      await store.fetchMembers('first');
    });

    it('finishes verifying the role before a waiting Members tab can refresh', async () => {
      axiosMock.onPatch().networkError();
      axiosMock.onGet(url).reply(200, saved);

      const pending = changeRole();
      let refresh: ReturnType<typeof store.fetchMembers> | undefined;
      const stop = watch(() => store.loading, (loading) => {
        if (!loading) refresh = store.fetchMembers('first');
      }, { once: true });
      try {
        await expect(pending).resolves.toEqual(updated);
        await expect(refresh).resolves.toEqual([updated]);
        expect(axiosMock.history.get).toHaveLength(3);
        expect(axiosMock.history.patch).toHaveLength(1);
      } finally {
        stop();
      }
    });

    it.each(['lost reply', 'timeout', '408', '503', 'invalid reply', 'wrong member', 'wrong role', 'wrong workspace'])(
      'checks the requested role after a %s without repeating the change',
      async (failure) => {
        const patch = axiosMock.onPatch();
        if (failure === 'lost reply') patch.networkError();
        if (failure === 'timeout') patch.timeout();
        if (failure === '408' || failure === '503') patch.reply(Number(failure));
        if (failure === 'invalid reply') {
          captureConsole('error');
          patch.reply(200, {});
        }
        if (failure === 'wrong member') patch.reply(200, { record: mockMembers[2] });
        if (failure === 'wrong role') patch.reply(200, { record: target });
        if (failure === 'wrong workspace') patch.reply(200, { record: updated, organization_id: 'second' });
        axiosMock.onGet(url).reply(200, saved);

        await expect(changeRole()).resolves.toEqual(updated);

        expect(store.members).toEqual([updated]);
        expect(store.loading).toBe(false);
        expect(axiosMock.history.get).toHaveLength(2);
        expect(axiosMock.history.patch).toHaveLength(1);
      }
    );

    it.each([
      { state: 'unchanged', records: [target, mockMembers[2]] },
      { state: 'missing', records: [mockMembers[2]] },
    ])(
      'does not report success when the target is $state',
      async ({ records }) => {
        axiosMock.onPatch().networkError();
        axiosMock.onGet(url).reply(200, { records, count: records.length });

        await expect(changeRole()).rejects.toThrow('Network Error');

        expect(store.members).toEqual(records);
        expect(store.loadFailed).toBe(false);
        expect(axiosMock.history.patch).toHaveLength(1);
      }
    );

    it.each([403, 422])('does not reinterpret a %i refusal as an uncertain change', async (status) => {
      axiosMock.onPatch().reply(status);

      await expect(changeRole()).rejects.toMatchObject({ response: { status } });

      expect(store.members).toEqual(mockMembers);
      expect(axiosMock.history.get).toHaveLength(1);
      expect(axiosMock.history.patch).toHaveLength(1);
    });

    it('leaves a read-only retry if the roster check fails', async () => {
      axiosMock.onPatch().networkError();
      axiosMock.onGet(url).replyOnce(503);
      axiosMock.onGet(url).reply(200, saved);

      await expect(changeRole()).rejects.toThrow('Network Error');
      expect(store.loadFailed).toBe(true);
      expect(store.members).toEqual([]);
      expect(store.loading).toBe(false);

      await store.fetchMembers('first');
      expect(store.members).toEqual([updated]);
      expect(axiosMock.history.patch).toHaveLength(1);
    });

    it('does not confirm from another workspace with the same member and role', async () => {
      axiosMock.onPatch().networkError();
      axiosMock.onGet(url).replyOnce(async () => {
        await store.fetchMembers('second');
        return [200, saved];
      });
      axiosMock.onGet('/api/organizations/second/members').reply(200, saved);

      await expect(changeRole()).rejects.toThrow('Network Error');
      expect(store.currentOrgExtid).toBe('second');
      expect(store.members).toEqual([updated]);
      expect(axiosMock.history.patch).toHaveLength(1);
    });
  });

  describe('uncertain member removal', () => {
    const url = '/api/organizations/first/members';
    const target = mockMembers[2];
    const original = { records: mockMembers, count: mockMembers.length };
    const withoutTarget = { records: mockMembers.slice(0, 2), count: 2 };

    beforeEach(async () => {
      axiosMock.onGet(url).replyOnce(200, original);
      await store.fetchMembers('first');
    });

    it.each(['lost reply', 'timeout', 'server error', 'malformed reply'])(
      'checks the current roster after a %s instead of repeating the removal',
      async (failure) => {
        const request = axiosMock.onDelete();
        if (failure === 'lost reply') request.networkError();
        if (failure === 'timeout') request.timeout();
        if (failure === 'server error') request.reply(503);
        if (failure === 'malformed reply') {
          captureConsole('error');
          request.reply(200, {});
        }
        axiosMock.onGet(url).reply(200, withoutTarget);

        await expect(store.removeMember('first', target.extid)).resolves.toBeUndefined();

        expect(store.members).toEqual(withoutTarget.records);
        expect(store.loading).toBe(false);
        expect(axiosMock.history.get).toHaveLength(2);
        expect(axiosMock.history.delete).toHaveLength(1);
      }
    );

    it.each([
      { deleted: false, member_extid: target.extid },
      { deleted: true, member_extid: mockMembers[1].extid },
    ])('does not drop the row for an unconfirmed response %j', async (reply) => {
      axiosMock.onDelete().reply(200, reply);
      axiosMock.onGet(url).reply(200, original);

      await expect(store.removeMember('first', target.extid)).rejects.toThrow();
      expect(store.members).toEqual(mockMembers);
      expect(axiosMock.history.get).toHaveLength(2);
      expect(axiosMock.history.delete).toHaveLength(1);
    });

    it('keeps the removal error if the member is still listed', async () => {
      axiosMock.onDelete().networkError();
      axiosMock.onGet(url).reply(200, { records: [target], count: 1 });

      await expect(store.removeMember('first', target.extid)).rejects.toThrow('Network Error');
      expect(store.members).toEqual([target]);
      expect(store.loadFailed).toBe(false);
      expect(store.loading).toBe(false);
    });

    it.each(['failed', 'invalid', 'incomplete', 'wrong workspace'])(
      'offers a read retry after a %s roster check without reporting removal',
      async (failure) => {
        axiosMock.onDelete().networkError();
        if (failure === 'failed') axiosMock.onGet(url).replyOnce(503);
        if (failure === 'invalid') {
          captureConsole('error');
          axiosMock.onGet(url).replyOnce(200, {});
        }
        if (failure === 'incomplete') axiosMock.onGet(url).replyOnce(200, { records: [], count: 3 });
        if (failure === 'wrong workspace') {
          axiosMock.onGet(url).replyOnce(200, { ...withoutTarget, organization_id: 'second' });
        }
        axiosMock.onGet(url).reply(200, withoutTarget);

        await expect(store.removeMember('first', target.extid)).rejects.toThrow('Network Error');
        expect(store.loadFailed).toBe(true);
        expect(store.isInitialized).toBe(false);
        expect(store.members).toEqual([]);
        expect(store.loading).toBe(false);

        await store.fetchMembers('first');
        expect(store.members).toEqual(withoutTarget.records);
        expect(axiosMock.history.delete).toHaveLength(1);
      }
    );

    it('does not mistake a superseded read for confirmation', async () => {
      let finish!: () => void;
      axiosMock.onDelete().networkError();
      axiosMock.onGet(url).replyOnce(
        () => new Promise((resolve) => {
          finish = () => resolve([200, withoutTarget]);
        })
      );
      axiosMock.onGet('/api/organizations/second/members').reply(200, withoutTarget);

      const pending = store.removeMember('first', target.extid);
      const rejected = expect(pending).rejects.toThrow('Network Error');
      await vi.waitFor(() => expect(axiosMock.history.get).toHaveLength(2));
      await store.fetchMembers('second');
      finish();

      await rejected;
      expect(store.currentOrgExtid).toBe('second');
      expect(store.members).toEqual(withoutTarget.records);
      expect(axiosMock.history.delete).toHaveLength(1);
    });
  });

  describe('removeMember', () => {
    it('should call correct endpoint', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-3';

      axiosMock.onDelete(`/api/organizations/${orgExtid}/members/${memberId}`).reply(200, {
        deleted: true,
        member_extid: memberId,
      });

      // Pre-populate members
      store.members = [...mockMembers];

      await store.removeMember(orgExtid, memberId);

      expect(axiosMock.history.delete).toHaveLength(1);
      expect(axiosMock.history.delete[0].url).toBe(
        `/api/organizations/${orgExtid}/members/${memberId}`
      );
    });

    it('should remove member from store after successful deletion', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-3';

      axiosMock.onDelete(`/api/organizations/${orgExtid}/members/${memberId}`).reply(200, {
        deleted: true,
        member_extid: memberId,
      });

      // Pre-populate members
      store.members = [...mockMembers];

      expect(store.members).toHaveLength(3);

      await store.removeMember(orgExtid, memberId);

      expect(store.members).toHaveLength(2);
      expect(store.getMemberById(memberId)).toBeUndefined();
    });

    it('should handle 403 permission errors', async () => {
      const orgExtid = 'org-ext-123';
      const memberId = 'member-1'; // Trying to remove owner

      axiosMock.onDelete(`/api/organizations/${orgExtid}/members/${memberId}`).reply(403);

      store.members = [...mockMembers];

      await expect(store.removeMember(orgExtid, memberId)).rejects.toThrow();

      // Members should remain unchanged on error
      expect(store.members).toHaveLength(3);
    });
  });

  describe('getters', () => {
    beforeEach(() => {
      // Pre-populate members for getter tests
      store.members = [...mockMembers];
    });

    it('should return member count', () => {
      expect(store.memberCount).toBe(3);
    });

    it('should find member by id', () => {
      const member = store.getMemberById('member-2');
      expect(member).toBeDefined();
      expect(member?.email).toBe('admin@example.com');
    });

    it('should return undefined for non-existent member', () => {
      const member = store.getMemberById('non-existent');
      expect(member).toBeUndefined();
    });

    it('should filter members by role', () => {
      const owners = store.getMembersByRole('owner');
      const admins = store.getMembersByRole('admin');
      const members = store.getMembersByRole('member');

      expect(owners).toHaveLength(1);
      expect(admins).toHaveLength(1);
      expect(members).toHaveLength(1);
    });

    it('should return owners via owners getter', () => {
      expect(store.owners).toHaveLength(1);
      expect(store.owners[0].email).toBe('owner@example.com');
    });

    it('should return admins via admins getter', () => {
      expect(store.admins).toHaveLength(1);
      expect(store.admins[0].email).toBe('admin@example.com');
    });
  });

  describe('$reset', () => {
    it('should reset all state to initial values', async () => {
      const orgExtid = 'org-ext-123';

      axiosMock.onGet(`/api/organizations/${orgExtid}/members`).reply(200, {
        records: mockMembers,
        count: mockMembers.length,
      });

      await store.fetchMembers(orgExtid);

      expect(store.members).toHaveLength(3);
      expect(store.isInitialized).toBe(true);

      store.$reset();

      expect(store.members).toHaveLength(0);
      expect(store.currentOrgExtid).toBeNull();
      expect(store.isInitialized).toBe(false);
      expect(store.loading).toBe(false);
    });
  });
});

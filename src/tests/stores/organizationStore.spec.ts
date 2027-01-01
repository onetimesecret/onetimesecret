// src/tests/stores/organizationStore.spec.ts

import { setupTestPinia } from '../setup';
import { setupBootstrapMock } from '../setup-bootstrap';
import { baseBootstrap } from '@/tests/fixtures/bootstrap.fixture';

import { useSharingControls } from '@/shared/composables/useSharingControls';
import { useAuthStore } from '@/shared/stores/authStore';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import {
  PENDING_ORG_SELECTION_KEY,
  PENDING_ORG_SELECTION_MAX_AGE_MS,
  useOrganizationStore,
} from '@/shared/stores/organizationStore';
import type { Organization } from '@/types/organization';
import { lenientExtIdSchema, lenientObjIdSchema } from '@/types/identifiers';
import { flushPromises } from '@vue/test-utils';
import { type AxiosRequestConfig, CanceledError } from 'axios';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { nextTick } from 'vue';

// Branded-ID helpers: OrganizationInvitation.id/invited_by and
// .organization_id are lenientObjIdSchema/lenientExtIdSchema output
// (see contracts/organization.ts) — plain strings/toObjId/toExtId are a
// structurally-identical but nominally distinct brand and won't assign.
const objId = (raw: string) => lenientObjIdSchema.parse(raw);
const extId = (raw: string) => lenientExtIdSchema.parse(raw);

describe('Organization Store', () => {
  let axiosMock: AxiosMockAdapter | null;
  let store: ReturnType<typeof useOrganizationStore>;

  // Raw API response format (Unix timestamps)
  const mockOrganizationRaw = {
    objid: 'org-123',
    extid: 'on123abc',
    display_name: 'Test Organization',
    description: 'A test organization',
    owner_id: 'cust-456',
    contact_email: 'admin@test.com',
    planid: 'free_v1',
    is_default: false,
    created: Math.floor(new Date('2024-01-01T00:00:00Z').getTime() / 1000),
    updated: Math.floor(new Date('2024-01-01T00:00:00Z').getTime() / 1000),
  };

  // Transformed format (Date objects) for expectations
  const mockOrganization: Organization = {
    objid: 'org-123',
    extid: 'on123abc',
    display_name: 'Test Organization',
    description: 'A test organization',
    owner_id: 'cust-456',
    contact_email: 'admin@test.com',
    planid: 'free_v1',
    is_default: false,
    // Absent on the wire above; the schema normalizes it to false so a payload
    // without the flag never reads as "delete blocked" in the UI.
    active_subscription: false,
    // Absent on the wire above too; normalized to false like is_default.
    is_current_user_default: false,
    created: new Date('2024-01-01T00:00:00Z'),
    updated: new Date('2024-01-01T00:00:00Z'),
  };

  beforeEach(async () => {
    sessionStorage.clear();
    const setup = await setupTestPinia();
    axiosMock = setup.axiosMock;

    // Setup bootstrap state with modern fixture
    setupBootstrapMock({ initialState: baseBootstrap });
    store = useOrganizationStore();
  });

  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
    if (axiosMock) axiosMock?.reset();
  });

  describe('Initialization', () => {
    it('initializes with empty state', () => {
      store.init();

      expect(store.organizations).toEqual([]);
      expect(store.currentOrganization).toBeNull();
      expect(store.isInitialized).toBe(true);
    });

    it('prevents double initialization', () => {
      const result1 = store.init();
      const result2 = store.init();

      expect(result1).toStrictEqual(result2);
      expect(store.isInitialized).toBe(true);
    });
  });

  /** Hold each list reply until its release() is called. */
  const gatedListReplies = (
    fields: Partial<Pick<Organization, 'sharing_policy' | 'planid' | 'limits'>> = {}
  ) => {
    const releases: Array<() => void> = [];
    const record = { ...mockOrganizationRaw, ...fields };
    axiosMock?.onGet('/api/organizations').reply(
      () =>
        new Promise((resolve) => {
          releases.push(() => resolve([200, { records: [record], count: 1 }]));
        })
    );
    return releases;
  };

  describe('Refreshing the selected workspace plan', () => {
    const day = 86400;
    const paid = { planid: 'identity_plus_v1', limits: { secret_lifetime: 30 * day } };
    const free = { planid: 'free_v1', limits: { secret_lifetime: 14 * day } };

    it.each([
      { limit: 14 * day, ceiling: 14 * day, initial: 7 * day },
      { limit: day, ceiling: day, initial: day },
      { limit: -1, ceiling: null, initial: 7 * day },
    ])('applies a listed lifetime of $limit without reopening settings', async ({ limit, ceiling, initial }) => {
      const bootstrap = useBootstrapStore();
      bootstrap.authenticated = true;
      bootstrap.secret_options = { default_ttl: 7 * day, ttl_options: [day, 7 * day, 14 * day, 30 * day] };
      store.setCurrentOrganization({
        ...mockOrganization, ...paid, description: 'Detail', limits: { ...paid.limits, teams: 2 },
      });
      const controls = useSharingControls();
      expect(controls.ttlCeiling.value).toBe(30 * day);
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [{ ...mockOrganizationRaw, limits: { secret_lifetime: limit } }], count: 1,
      });

      await store.refreshDirectory();

      expect(controls.ttlCeiling.value).toBe(ceiling);
      expect(controls.defaultTtl.value).toBe(initial);
      expect(store.currentOrganization).toMatchObject({
        planid: free.planid, description: 'Detail', limits: { secret_lifetime: limit, teams: 2 },
      });
      expect(axiosMock?.history.post).toHaveLength(0);
    });

    it('refreshes the lifetime even when the plan and name stay the same', async () => {
      store.setCurrentOrganization({ ...mockOrganization, ...free });
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [{ ...mockOrganizationRaw, limits: { secret_lifetime: day } }], count: 1,
      });

      await store.fetchOrganizations();

      expect(store.currentOrganization?.limits?.secret_lifetime).toBe(day);
    });

    it('keeps a known lifetime when the list omits it', async () => {
      store.setCurrentOrganization({ ...mockOrganization, ...free });
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [{ ...mockOrganizationRaw, display_name: 'Renamed', limits: { teams: 2 } }], count: 1,
      });

      await store.fetchOrganizations();

      expect(store.currentOrganization).toMatchObject({ ...free, display_name: 'Renamed' });
    });

    it.each([0, 1])('compares the plan in a concurrent rename with the list (offset %i)', async (offset) => {
      store.setCurrentOrganization({ ...mockOrganization, ...paid });
      const releases = gatedListReplies(paid);
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));

      const change = { display_name: 'Renamed' };
      axiosMock?.onPut('/api/organizations/on123abc').reply(200, {
        record: { ...mockOrganizationRaw, ...free, ...change, updated: mockOrganizationRaw.updated + offset },
      });
      await store.updateOrganization('on123abc', change);
      expect(store.currentOrganization).toMatchObject(free);
      releases[0]();
      await fetching;

      const expected = { ...change, ...(offset > 0 ? free : paid) };
      expect(store.currentOrganization).toMatchObject(expected);
      expect(store.organizations[0]).toMatchObject(expected);
    });

    it('takes a newer listed plan even if a detail read began during the refresh', async () => {
      const releases = gatedListReplies(free);
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      axiosMock?.onGet('/api/organizations/on123abc').reply(200, {
        record: { ...mockOrganizationRaw, ...paid, updated: mockOrganizationRaw.updated - 1 },
      });
      await store.fetchOrganization('on123abc');
      releases[0]();
      await fetching;

      expect(store.currentOrganization).toMatchObject(free);
      expect(store.organizations[0]).toMatchObject(free);
    });

    it.each([false, true])('keeps newer plan details ahead of a late list (rename: %s)', async (rename) => {
      const releases = gatedListReplies(paid);
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      axiosMock?.onGet('/api/organizations/on123abc').reply(200, {
        record: { ...mockOrganizationRaw, ...free },
      });
      await store.fetchOrganization('on123abc');
      const latest = rename ? { ...free, limits: { secret_lifetime: day } } : free;
      if (rename) {
        const change = { display_name: 'Renamed' };
        axiosMock?.onPut('/api/organizations/on123abc').reply(200, {
          record: { ...mockOrganizationRaw, ...change, ...latest },
        });
        await store.updateOrganization('on123abc', change);
      }
      releases[0]();
      await fetching;

      expect(store.currentOrganization).toMatchObject(latest);
      expect(store.organizations[0]).toMatchObject(latest);
    });
  });

  describe('Refreshing the selected workspace sharing policy', () => {
    const hour = {
      recipient_email_mode: 'unrestricted' as const,
      recipient_email_domains: [],
      passphrase_required: false,
      max_ttl: 3600,
    };
    const shorter = { ...hour, max_ttl: 600 };

    it('sends the original sharing settings alongside the edited policy', async () => {
      const path = '/api/organizations/on123abc/sharing-policy';
      axiosMock?.onPut(path).reply(200, { record: { ...mockOrganizationRaw, sharing_policy: shorter } });
      await store.updateSharingPolicy('on123abc', shorter, hour);
      expect(JSON.parse(axiosMock!.history.put[0].data)).toEqual({
        sharing_policy: shorter,
        base_sharing_policy: hour,
      });
    });

    function delaySave(path: string, record: typeof mockOrganizationRaw) {
      let release!: () => void;
      const pending = new Promise<void>((resolve) => { release = resolve; });
      axiosMock?.onPut(path).reply(async () => {
        await pending;
        return [200, { record }];
      });
      return release;
    }

    it.each(['rename', 'billing'])('keeps refreshed limits when the %s save finishes last', async (kind) => {
      const change = kind === 'rename'
        ? { display_name: 'Renamed' }
        : { billing_email: 'billing@example.test' };
      const path = '/api/organizations/on123abc';
      const refreshed = {
        sharing_policy: { ...shorter, recipient_email_mode: 'disabled' },
        sharing_policy_invalid: true,
        limits: { secret_lifetime: 300 },
      };
      const stale = {
        ...mockOrganizationRaw, ...change, sharing_policy: hour, sharing_policy_invalid: false,
        limits: { secret_lifetime: 86400, teams: 2 },
      };
      store.setCurrentOrganization(mockOrganization);
      const release = delaySave(path, stale);
      const save = store.updateOrganization('on123abc', change);
      await vi.waitFor(() => expect(axiosMock?.history.put).toHaveLength(1));
      const record = { ...mockOrganizationRaw, ...refreshed };
      if (kind === 'rename') {
        axiosMock?.onGet('/api/organizations').reply(200, { records: [record], count: 1 });
        await store.refreshDirectory();
        // A second list can omit both fields without changing the selected limits.
        axiosMock?.onGet('/api/organizations').reply(200, {
          records: [mockOrganizationRaw], count: 1,
        });
        await store.refreshDirectory();
        expect(store.currentOrganization).toMatchObject(refreshed);
      } else {
        axiosMock?.onGet(path).reply(200, { record });
        await store.fetchOrganization('on123abc');
      }
      release();

      const expected = { ...change, ...refreshed, limits: { ...refreshed.limits, teams: 2 } };
      expect(await save).toMatchObject(expected);
      expect(store.currentOrganization).toMatchObject(expected);
      expect(store.organizations[0]).toMatchObject(expected);
      if (kind === 'rename') expect(store.lastSettingsSave).toMatchObject(expected);
    });

    it('does not carry an earlier read into a rename', async () => {
      const releases = gatedListReplies({ sharing_policy: hour });
      const read = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      const renamed = { ...mockOrganizationRaw, display_name: 'Renamed', sharing_policy: shorter };
      const release = delaySave('/api/organizations/on123abc', renamed);
      const save = store.updateOrganization('on123abc', { display_name: renamed.display_name });
      releases[0]();
      await read;
      release();
      await save;

      expect(store.organizations[0].sharing_policy).toEqual(shorter);
    });

    it('applies an explicit sharing edit even if the list still showed the old policy', async () => {
      store.setCurrentOrganization(mockOrganization);
      const record = { ...mockOrganizationRaw, sharing_policy: shorter };
      const release = delaySave('/api/organizations/on123abc/sharing-policy', record);
      const save = store.updateSharingPolicy('on123abc', shorter);
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [{ ...mockOrganizationRaw, sharing_policy: hour }], count: 1,
      });
      await store.fetchOrganizations();
      release();
      await save;

      expect(store.currentOrganization?.sharing_policy).toEqual(shorter);
      expect(store.organizations[0].sharing_policy).toEqual(shorter);
    });

    it('keeps an explicit sharing save ahead of an older detail and a late rename', async () => {
      const path = '/api/organizations/on123abc';
      const original = { ...mockOrganizationRaw, sharing_policy: hour };
      const renamed = { ...original, display_name: 'Renamed' };
      const releaseRename = delaySave(path, renamed);
      const rename = store.updateOrganization('on123abc', { display_name: renamed.display_name });
      const sharingReply = { ...original, sharing_policy: shorter };
      const releaseSharing = delaySave(path + '/sharing-policy', sharingReply);
      const sharing = store.updateSharingPolicy('on123abc', shorter);
      let releaseDetail!: () => void;
      const pending = new Promise<void>((resolve) => { releaseDetail = resolve; });
      axiosMock?.onGet(path).reply(async () => {
        await pending;
        return [200, { record: original }];
      });
      const detail = store.fetchOrganization('on123abc');
      await vi.waitFor(() => expect(axiosMock?.history.get).toHaveLength(1));

      releaseSharing();
      await sharing;
      releaseDetail();
      const read = await detail;
      releaseRename();
      const saved = await rename;

      expect(saved.sharing_policy).toEqual(shorter);
      expect(store.lastSettingsSave?.sharing_policy).toEqual(shorter);
      expect(store.currentOrganization?.sharing_policy).toEqual(shorter);
      expect(read.sharing_policy).toEqual(shorter);

      // A fresh request can confirm another change after the save.
      await store.fetchOrganization('on123abc');
      expect(store.currentOrganization?.sharing_policy).toEqual(hour);
    });

    it('keeps the detail plan timestamp when an older list finishes before the rename', async () => {
      const path = '/api/organizations/on123abc';
      const limits = { secret_lifetime: 300 };
      const renamed = {
        ...mockOrganizationRaw, limits, display_name: 'Renamed', updated: mockOrganizationRaw.updated + 1,
      };
      const releaseRename = delaySave(path, renamed);
      const save = store.updateOrganization('on123abc', { display_name: renamed.display_name });
      const releases = gatedListReplies({ limits });
      const list = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));

      const latest = { secret_lifetime: 3600 };
      axiosMock?.onGet(path).reply(200, {
        record: { ...renamed, limits: latest, updated: mockOrganizationRaw.updated + 2 },
      });
      await store.fetchOrganization('on123abc');
      releases[0]();
      await list;
      expect(store.currentOrganization?.limits).toEqual(latest);
      releaseRename();

      expect((await save).limits).toEqual(latest);
      expect(store.currentOrganization?.limits).toEqual(latest);
      expect(store.organizations[0].limits).toEqual(latest);
    });

    it('uses the refreshed sharing limit for the selected workspace without a rename', async () => {
      const selected = { ...mockOrganization, sharing_policy: hour, description: 'Detail' };
      store.setCurrentOrganization(selected);
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [
          { ...mockOrganizationRaw, objid: 'org-2', extid: 'on2', sharing_policy: hour },
          { ...mockOrganizationRaw, sharing_policy: shorter, sharing_policy_invalid: false },
        ],
        count: 2,
      });

      await store.refreshDirectory();

      expect(store.currentOrganization).toEqual({
        ...selected, sharing_policy: shorter, sharing_policy_invalid: false,
      });
      expect(axiosMock?.history.post).toHaveLength(0);
    });

    it('keeps the selected policy when a list only supplies a new name', async () => {
      const selected = { ...mockOrganization, sharing_policy: shorter };
      store.setCurrentOrganization(selected);
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [{ ...mockOrganizationRaw, display_name: 'New name' }], count: 1,
      });

      await store.refreshDirectory();

      expect(store.currentOrganization).toEqual({ ...selected, display_name: 'New name' });
    });

    it('takes the listed plan limit independently of a concurrent sharing save', async () => {
      store.setCurrentOrganization({ ...mockOrganization, sharing_policy: hour });
      const releases = gatedListReplies({ sharing_policy: hour, limits: { secret_lifetime: 86400 } });
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      axiosMock?.onPut('/api/organizations/on123abc/sharing-policy').reply(200, {
        record: { ...mockOrganizationRaw, sharing_policy: shorter, limits: { secret_lifetime: 604800 } },
      });
      await store.updateSharingPolicy('on123abc', shorter);
      releases[0]();
      await fetching;

      const expected = { sharing_policy: shorter, limits: { secret_lifetime: 86400 } };
      expect(store.currentOrganization).toMatchObject(expected);
      expect(store.organizations[0]).toMatchObject(expected);
    });

    it.each(['sharing', 'detail'])('keeps a %s confirmation ahead of a late list', async (source) => {
      store.setCurrentOrganization({ ...mockOrganization, sharing_policy: hour });
      const releases = gatedListReplies({ sharing_policy: hour });
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      const path = '/api/organizations/on123abc';
      const record = { ...mockOrganizationRaw, sharing_policy: shorter };
      if (source === 'sharing') {
        axiosMock?.onPut(path + '/sharing-policy').reply(200, { record });
        await store.updateSharingPolicy('on123abc', shorter);
      } else {
        axiosMock?.onGet(path).reply(200, { record });
        await store.fetchOrganization('on123abc');
      }
      releases[0]();
      await fetching;

      expect(store.currentOrganization?.sharing_policy).toEqual(shorter);
      expect(store.organizations[0].sharing_policy).toEqual(shorter);
    });

    it('does not replay an older detail over the limit returned by a rename and the list', async () => {
      const releases = gatedListReplies({ sharing_policy: shorter });
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      const path = '/api/organizations/on123abc';
      axiosMock?.onGet(path).reply(200, {
        record: { ...mockOrganizationRaw, sharing_policy: hour },
      });
      await store.fetchOrganization('on123abc');

      const rename = { display_name: 'Renamed' };
      axiosMock?.onPut(path).reply(200, {
        record: {
          ...mockOrganizationRaw, ...rename, updated: mockOrganizationRaw.updated + 1,
          sharing_policy: shorter,
        },
      });
      await store.updateOrganization('on123abc', rename);
      expect(store.currentOrganization?.sharing_policy).toEqual(shorter);
      releases[0]();
      await fetching;

      const expected = { ...rename, sharing_policy: shorter };
      expect(store.currentOrganization).toMatchObject(expected);
      expect(store.organizations[0]).toMatchObject(expected);
    });

    it('accepts the listed limit even when a concurrent rename wins on the same second', async () => {
      store.setCurrentOrganization({ ...mockOrganization, sharing_policy: hour });
      const releases = gatedListReplies({ sharing_policy: shorter });
      const fetching = store.fetchOrganizations();
      await vi.waitFor(() => expect(releases).toHaveLength(1));
      const rename = { display_name: 'Renamed' };
      axiosMock?.onPut('/api/organizations/on123abc').reply(200, {
        record: { ...mockOrganizationRaw, ...rename, sharing_policy: hour },
      });
      await store.updateOrganization('on123abc', rename);
      releases[0]();
      await fetching;

      const expected = { ...rename, sharing_policy: shorter };
      expect(store.currentOrganization).toMatchObject(expected);
      expect(store.organizations[0]).toMatchObject(expected);
    });
  });

  describe('Fetching organizations', () => {
    it('fetches all organizations successfully', async () => {
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [mockOrganizationRaw],
        count: 1,
      });

      await store.fetchOrganizations();

      expect(store.organizations).toHaveLength(1);
      expect(store.organizations[0]).toEqual(mockOrganization);
      expect(store.hasOrganizations).toBe(true);
    });

    it('refreshes the selected name by ID when another workspace takes its old name', async () => {
      const selected = { ...mockOrganization, display_name: 'Beta', description: 'Detail' };
      store.setCurrentOrganization(selected);
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [
          { ...mockOrganizationRaw, objid: 'org-2', extid: 'on2', display_name: 'Beta' },
          { ...mockOrganizationRaw, display_name: 'Delta' },
        ],
        count: 2,
      });

      await store.fetchOrganizations();

      expect(store.currentOrganization).toEqual({ ...selected, display_name: 'Delta' });
      expect(store.currentOrganization?.display_name).toBe(store.organizations[1].display_name);
      expect(axiosMock?.history.post).toHaveLength(0);
    });

    it('leaves the selection alone when only the name matches', async () => {
      store.setCurrentOrganization(mockOrganization);
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [{ ...mockOrganizationRaw, objid: 'org-2', extid: 'on2' }],
        count: 1,
      });

      await store.fetchOrganizations();

      expect(store.currentOrganization).toEqual(mockOrganization);
    });

    it('handles empty organizations response', async () => {
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [],
        count: 0,
      });

      await store.fetchOrganizations();

      expect(store.organizations).toEqual([]);
      expect(store.hasOrganizations).toBe(false);
    });

    // Route guards that fail closed (handleOrgRoleRequirement) treat a thrown
    // fetch as "access unconfirmed" but a returned empty list as a confirmed
    // "owns no org" refusal. A malformed body must take the thrown path and
    // leave the store as a network rejection would.
    it('rejects on a malformed response and leaves the store untouched', async () => {
      axiosMock?.onGet('/api/organizations').reply(200, {
        records: [mockOrganizationRaw],
        count: 1,
      });
      await store.fetchOrganizations();
      expect(store.organizations).toHaveLength(1);

      axiosMock?.reset();
      axiosMock?.onGet('/api/organizations').reply(200, { records: 'not-an-array' });

      await expect(store.fetchOrganizations()).rejects.toThrow(
        'Unable to load organizations. Please try again.'
      );
      expect(store.organizations).toHaveLength(1);
      expect(store.organizations[0]).toEqual(mockOrganization);
      expect(store.loading).toBe(false);
    });

    it('does not mark the list as fetched when the response is malformed', async () => {
      axiosMock?.onGet('/api/organizations').reply(200, { nope: true });

      await expect(store.fetchOrganizations()).rejects.toThrow();

      expect(store.isListFetched).toBe(false);
      expect(store.organizations).toEqual([]);
    });

    // isListLoading tells a caller whether fetchOrganizations() would cancel
    // a list fetch; `loading` is shared by every action and can't.
    describe('isListLoading', () => {
      it.each(['save', 'detail'])('keeps a newer name from a %s during refresh', async (source) => {
        store.setCurrentOrganization(mockOrganization);
        const releases = gatedListReplies();
        const fetching = store.fetchOrganizations();
        await vi.waitFor(() => expect(releases).toHaveLength(1));

        const rename = { display_name: 'Latest' };
        const path = '/api/organizations/on123abc';
        const record = { ...mockOrganizationRaw, ...rename };
        if (source === 'detail') record.updated += 1;
        if (source === 'save') {
          axiosMock?.onPut(path).reply(200, { record });
          await store.updateOrganization('on123abc', rename);
        } else {
          axiosMock?.onGet(path).reply(200, { record });
          await store.fetchOrganization('on123abc');
        }
        releases[0]();
        await fetching;

        expect(store.currentOrganization).toMatchObject(rename);
        expect(store.organizations[0]).toMatchObject(rename);
      });

      it.each([
        { offset: 1, expected: 'Detail' },
        { offset: 0, expected: mockOrganizationRaw.display_name },
      ])('uses $expected when detail starts before the list', async ({ offset, expected }) => {
        const record = {
          ...mockOrganizationRaw,
          display_name: 'Detail',
          limits: { secret_lifetime: 86400 },
          updated: mockOrganizationRaw.updated + offset,
        };
        let release!: () => void;
        const pending = new Promise<void>((resolve) => { release = resolve; });
        axiosMock?.onGet('/api/organizations/on123abc').reply(async () => {
          await pending;
          return [200, { record }];
        });
        const detail = store.fetchOrganization('on123abc');
        const releases = gatedListReplies({ limits: { secret_lifetime: 604800 } });
        const fetching = store.fetchOrganizations();
        await vi.waitFor(() => expect(releases).toHaveLength(1));
        release();
        await detail;
        expect(store.currentOrganization?.display_name).toBe('Detail');
        releases[0]();
        await fetching;

        expect(store.currentOrganization?.display_name).toBe(expected);
        expect(store.organizations[0].display_name).toBe(expected);
        const lifetime = offset > 0 ? 86400 : 604800;
        expect(store.currentOrganization?.limits?.secret_lifetime).toBe(lifetime);
        expect(store.organizations[0].limits?.secret_lifetime).toBe(lifetime);
      });

      it.each(['sharing', 'billing'])('keeps a newer name from a %s save', async (source) => {
        store.setCurrentOrganization(mockOrganization);
        const releases = gatedListReplies();
        const fetching = store.fetchOrganizations();
        await vi.waitFor(() => expect(releases).toHaveLength(1));
        const record = {
          ...mockOrganizationRaw,
          display_name: 'Renamed elsewhere',
          updated: mockOrganizationRaw.updated + 1,
        };
        const path = '/api/organizations/on123abc';
        if (source === 'sharing') {
          const policy = {
            recipient_email_mode: 'unrestricted' as const,
            recipient_email_domains: [],
            passphrase_required: false,
            max_ttl: 86400,
          };
          axiosMock?.onPut(path + '/sharing-policy').reply(200, {
            record: { ...record, sharing_policy: policy },
          });
          await store.updateSharingPolicy('on123abc', policy);
        } else {
          const billing = { billing_email: 'billing@example.test' };
          axiosMock?.onPut(path).reply(200, { record: { ...record, ...billing } });
          await store.updateOrganization('on123abc', billing);
        }
        expect(store.currentOrganization?.display_name).toBe(record.display_name);
        releases[0]();
        await fetching;

        expect(store.currentOrganization?.display_name).toBe(record.display_name);
        expect(store.organizations[0].display_name).toBe(record.display_name);
      });

      it('is set only while a list fetch is in flight', async () => {
        const releases = gatedListReplies();
        const fetching = store.fetchOrganizations();
        expect(store.isListLoading).toBe(true);

        await vi.waitFor(() => expect(releases).toHaveLength(1));
        releases[0]();
        await fetching;

        expect(store.isListLoading).toBe(false);
      });

      it('stays set when a superseded fetch settles before the one that replaced it', async () => {
        const releases = gatedListReplies();
        const first = store.fetchOrganizations().catch(() => undefined);
        const second = store.fetchOrganizations();

        await vi.waitFor(() => expect(releases).toHaveLength(2));
        releases[0]();
        await first;
        expect(store.isListLoading).toBe(true);

        releases[1]();
        await second;
        expect(store.isListLoading).toBe(false);
      });

      it('is cleared by $reset', async () => {
        const releases = gatedListReplies();
        const fetching = store.fetchOrganizations().catch(() => undefined);
        expect(store.isListLoading).toBe(true);

        store.$reset();
        expect(store.isListLoading).toBe(false);

        await vi.waitFor(() => expect(releases).toHaveLength(1));
        releases[0]();
        await fetching;
        expect(store.isListLoading).toBe(false);
      });

      it('is cleared by abort()', async () => {
        const releases = gatedListReplies();
        const fetching = store.fetchOrganizations().catch(() => undefined);

        store.abort();
        expect(store.isListLoading).toBe(false);

        await vi.waitFor(() => expect(releases.length).toBeLessThanOrEqual(1));
        releases[0]?.();
        await fetching;
        expect(store.isListLoading).toBe(false);
      });

      it('is not set by other store actions', async () => {
        axiosMock?.onGet('/api/organizations/on123abc').reply(200, { record: mockOrganizationRaw });
        const fetching = store.fetchOrganization('on123abc');
        expect(store.loading).toBe(true);
        expect(store.isListLoading).toBe(false);
        await fetching;
      });
    });

    it('fetches a single organization by ID', async () => {
      axiosMock?.onGet('/api/organizations/on123abc').reply(200, {
        record: mockOrganizationRaw,
      });

      const org = await store.fetchOrganization('on123abc');

      expect(org).toEqual(mockOrganization);
      expect(store.currentOrganization).toEqual(mockOrganization);
    });
  });

  // The server session is the one authority for which organization is current
  // across page loads (#4565): the bootstrap payload seeds it, and an explicit
  // choice is written back through update-organization-context. The tab keeps
  // no copy of the selection; sessionStorage holds only a note of a write the
  // server has not answered yet.
  describe('Current organization authority', () => {
    const SYNC_URL = '/api/account/update-organization-context';

    // The bootstrap payload's minimal organization record
    const bootstrapOrg = (over: { objid: string; extid: string; display_name: string }) => ({
      is_default: false,
      planid: 'free_v1',
      current_user_role: 'owner' as const,
      entitlements: null,
      limits: null,
      ...over,
    });
    const acme = bootstrapOrg({ objid: 'org-acme', extid: 'onacme', display_name: 'Acme' });
    const globex = bootstrapOrg({ objid: 'org-globex', extid: 'onglobex', display_name: 'Globex' });

    const other: Organization = {
      ...mockOrganization,
      objid: 'org-999',
      extid: 'on999xyz',
      display_name: 'Other Organization',
    };

    const syncPosts = () => (axiosMock?.history.post ?? []).filter((r) => r.url === SYNC_URL);

    // The objid the pending-selection note names, or null when there is no note
    const note = (): string | null => {
      const raw = sessionStorage.getItem(PENDING_ORG_SELECTION_KEY);
      return raw ? JSON.parse(raw).objid : null;
    };

    // The server sync is a protected action (ADR-046#authority-action-gating).
    // The account is named too: a pending selection is noted for one account.
    const CUSTID = 'ur-signed-in';
    const signIn = () => {
      useBootstrapStore().authStatus = 'authenticated';
      useBootstrapStore().custid = CUSTID;
    };
    // A note left by an earlier page load, `ageMs` ago, by `custid`
    const leaveNote = (objid: string, ageMs = 0, custid = CUSTID) =>
      sessionStorage.setItem(
        PENDING_ORG_SELECTION_KEY,
        JSON.stringify({ objid, at: Date.now() - ageMs, custid })
      );

    describe('seeding from the bootstrap payload', () => {
      it('seeds currentOrganization at store creation', () => {
        // A store created AFTER the payload is in place, as on a page load
        setupBootstrapMock({ initialState: baseBootstrap });
        useBootstrapStore().organization = acme;

        const seeded = useOrganizationStore();

        expect(seeded.currentOrganization).toMatchObject({
          objid: 'org-acme',
          extid: 'onacme',
          display_name: 'Acme',
          current_user_role: 'owner',
        });
      });

      it("carries the bootstrap org's is_current_user_default, false when absent", () => {
        setupBootstrapMock({ initialState: baseBootstrap });
        useBootstrapStore().organization = { ...acme, is_current_user_default: true };
        expect(useOrganizationStore().currentOrganization?.is_current_user_default).toBe(true);

        setupBootstrapMock({ initialState: baseBootstrap });
        useBootstrapStore().organization = acme;
        expect(useOrganizationStore().currentOrganization?.is_current_user_default).toBe(false);
      });

      it('does not replace an existing selection on a bootstrap refresh', async () => {
        store.setCurrentOrganization(other);

        useBootstrapStore().organization = acme;
        await nextTick();

        expect(store.currentOrganization?.objid).toBe('org-999');
      });

      it('re-seeds from the next snapshot after $reset', async () => {
        const bootstrap = useBootstrapStore();
        bootstrap.organization = acme;
        await nextTick();
        expect(store.currentOrganization?.objid).toBe('org-acme');

        // In-place account change: authStore clears account-scoped stores,
        // then applies the new account's snapshot.
        store.$reset();
        expect(store.currentOrganization).toBeNull();
        bootstrap.organization = globex;
        await nextTick();

        expect(store.currentOrganization?.objid).toBe('org-globex');
      });

      it('writes nothing to sessionStorage', async () => {
        useBootstrapStore().organization = acme;
        await nextTick();
        store.setCurrentOrganization(other);
        await nextTick();

        expect(sessionStorage.getItem('selectedOrganizationId')).toBeNull();
        expect(sessionStorage.getItem(PENDING_ORG_SELECTION_KEY)).toBeNull();
      });
    });

    describe('selectOrganization (explicit switch)', () => {
      it('sets the current organization and posts its objid to the server', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(200, { success: true });

        await store.selectOrganization(other);

        expect(store.currentOrganization).toEqual(other);
        expect(syncPosts()).toHaveLength(1);
        // Same identifier the request interceptor sends as O-Organization-ID
        expect(JSON.parse(syncPosts()[0].data)).toEqual({ organization_id: 'org-999' });
      });

      it('switches in-app before the server answers', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(200, { success: true });

        const pending = store.selectOrganization(other);

        expect(store.currentOrganization).toEqual(other);
        await pending;
      });

      it('keeps the in-app selection when the sync fails', async () => {
        signIn();
        const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(SYNC_URL).reply(500, { message: 'boom' });

        await expect(store.selectOrganization(other)).resolves.toBeUndefined();

        expect(store.currentOrganization).toEqual(other);
        expect(syncPosts()).toHaveLength(1);
        expect(warn).toHaveBeenCalledTimes(1);
      });

      it('withholds the server write when protected actions are unavailable', async () => {
        // authStatus is not 'authenticated' here
        await store.selectOrganization(other);

        expect(store.currentOrganization).toEqual(other);
        expect(syncPosts()).toHaveLength(0);
      });

      it('withholds the server write in stale-session mode', async () => {
        signIn();
        useAuthStore().staleSession = true;

        await store.selectOrganization(other);

        expect(store.currentOrganization).toEqual(other);
        expect(syncPosts()).toHaveLength(0);
      });

      // Two writes in flight at once can land on the server in either order,
      // and a reload shows whichever landed last. The store sends the next
      // selection only after the previous reply.
      it('sends a second selection only after the first reply arrives', async () => {
        signIn();
        const events: string[] = [];
        axiosMock?.onPost(SYNC_URL).reply(async (config) => {
          const { organization_id: id } = JSON.parse(config.data);
          events.push(`sent:${id}`);
          // The first reply is the slow one; the second would overtake it
          // if the writes were not serialized.
          await new Promise((resolve) => setTimeout(resolve, id === 'org-999' ? 30 : 0));
          events.push(`replied:${id}`);
          return [200, { success: true }];
        });

        const first = store.selectOrganization(other);
        const second = store.selectOrganization(mockOrganization);
        await Promise.all([first, second]);

        expect(store.currentOrganization).toEqual(mockOrganization);
        expect(events).toEqual([
          'sent:org-999',
          'replied:org-999',
          'sent:org-123',
          'replied:org-123',
        ]);
      });

      it('skips a selection the user moved on from before its turn', async () => {
        signIn();
        const third: Organization = { ...mockOrganization, objid: 'org-333', extid: 'on333abc' };
        axiosMock?.onPost(SYNC_URL).reply(async () => {
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [200, { success: true }];
        });

        await Promise.all([
          store.selectOrganization(other),
          store.selectOrganization(mockOrganization),
          store.selectOrganization(third),
        ]);

        expect(store.currentOrganization).toEqual(third);
        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual([
          'org-999',
          'org-333',
        ]);
      });

      it('keeps sending later selections after one fails', async () => {
        signIn();
        const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(SYNC_URL).reply((config) => {
          const { organization_id: id } = JSON.parse(config.data);
          return id === 'org-999' ? [500, { message: 'boom' }] : [200, { success: true }];
        });

        await Promise.all([
          store.selectOrganization(other),
          store.selectOrganization(mockOrganization),
        ]);

        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual([
          'org-999',
          'org-123',
        ]);
        expect(warn).toHaveBeenCalledTimes(1);
      });

      // A reset (logout, in-place account change) must not let a selection
      // queued under the old account go out under the new session.
      it('drops a queued selection when the store is reset', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(async () => {
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [200, { success: true }];
        });

        const first = store.selectOrganization(other);
        const second = store.selectOrganization(mockOrganization);
        store.$reset();
        await Promise.all([first, second]);

        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual(['org-999']);
      });

      it('sends a selection made after a reset without waiting on the old chain', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(async () => {
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [200, { success: true }];
        });

        const stale = store.selectOrganization(other);
        store.$reset();
        await store.selectOrganization(mockOrganization);

        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual(['org-999', 'org-123']);
        await stale;
      });

      it('does not send a queued selection once protected actions are unavailable', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(async () => {
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [200, { success: true }];
        });

        const first = store.selectOrganization(other);
        const second = store.selectOrganization(mockOrganization);
        useAuthStore().staleSession = true;
        await Promise.all([first, second]);

        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual(['org-999']);
      });

      // The withheld selection must not stay queued: a later chain would
      // send it after a newer selection and the server would end on it.
      it('does not send a withheld queued selection after a later one', async () => {
        signIn();
        const third: Organization = { ...mockOrganization, objid: 'org-333', extid: 'on333abc' };
        axiosMock?.onPost(SYNC_URL).reply(async () => {
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [200, { success: true }];
        });

        const first = store.selectOrganization(other);
        const second = store.selectOrganization(mockOrganization);
        useAuthStore().staleSession = true;
        await Promise.all([first, second]);

        useAuthStore().staleSession = false;
        await store.selectOrganization(third);

        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual([
          'org-999',
          'org-333',
        ]);
      });

      it('syncs a newly created organization, which becomes current', async () => {
        signIn();
        axiosMock?.onPost('/api/organizations').reply(200, { record: mockOrganizationRaw });
        axiosMock?.onPost(SYNC_URL).reply(200, { success: true });

        await store.createOrganization({ display_name: 'Test Organization' });

        expect(store.currentOrganization?.objid).toBe('org-123');
        expect(syncPosts()).toHaveLength(1);
        expect(JSON.parse(syncPosts()[0].data)).toEqual({ organization_id: 'org-123' });
      });
    });

    // A page load can overtake the write: the user reloads before the POST
    // lands, the load reads the old session, and the tab comes back on the
    // previous organization. The newest unanswered selection is noted in
    // sessionStorage so the next page load can send it again.
    describe('a write the server has not answered', () => {
      // When the noted selection was made (epoch ms), or null without a note
      const notedAt = (): number | null => {
        const raw = sessionStorage.getItem(PENDING_ORG_SELECTION_KEY);
        return raw ? JSON.parse(raw).at : null;
      };
      const syncBodies = () => syncPosts().map((r) => JSON.parse(r.data));
      const slowReply =
        (status = 200) =>
        async (): Promise<[number, { success: boolean }]> => {
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [status, { success: status === 200 }];
        };
      const loadList = async () => {
        axiosMock?.onGet('/api/organizations').reply(200, {
          records: [mockOrganizationRaw],
          count: 1,
        });
        await store.fetchOrganizations();
      };

      it('is noted while in flight and settled by the reply', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(slowReply());

        const pending = store.selectOrganization(other);
        expect(note()).toBe('org-999');

        await pending;
        expect(note()).toBeNull();
      });

      it('is sent without an age', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(200, { success: true });

        await store.selectOrganization(other);

        expect(syncBodies()).toEqual([{ organization_id: 'org-999' }]);
      });

      // Without an account to name, the note could be sent as someone else.
      it('is not noted when the account is not known', async () => {
        useBootstrapStore().authStatus = 'authenticated';
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(SYNC_URL).networkError();

        await store.selectOrganization(other);

        expect(syncPosts()).toHaveLength(1);
        expect(note()).toBeNull();
      });

      it('is settled by a refusal too', async () => {
        signIn();
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(SYNC_URL).reply(422, { message: 'Invalid organization' });

        await store.selectOrganization(other);

        expect(note()).toBeNull();
      });

      it('stays noted when the request gets no answer', async () => {
        signIn();
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(SYNC_URL).networkError();

        await store.selectOrganization(other);

        expect(store.currentOrganization).toEqual(other);
        expect(note()).toBe('org-999');
      });

      it('names the newest selection until that one is answered', async () => {
        signIn();
        const notesAtSend: (string | null)[] = [];
        axiosMock?.onPost(SYNC_URL).reply(async (config) => {
          // The second write goes out after the first reply was handled
          if (JSON.parse(config.data).organization_id === 'org-123') notesAtSend.push(note());
          await new Promise((resolve) => setTimeout(resolve, 10));
          return [200, { success: true }];
        });

        const first = store.selectOrganization(other);
        expect(note()).toBe('org-999');
        const second = store.selectOrganization(mockOrganization);
        expect(note()).toBe('org-123');
        await Promise.all([first, second]);

        // The reply to org-999 did not settle the note for org-123.
        expect(notesAtSend).toEqual(['org-123']);
        expect(note()).toBeNull();
      });

      it('is not noted when the write is withheld, and an older note is dropped', async () => {
        leaveNote('org-old');

        // authStatus is not 'authenticated' here
        await store.selectOrganization(other);

        expect(syncPosts()).toHaveLength(0);
        expect(note()).toBeNull();
      });

      it('is dropped when a queued selection is withheld', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(slowReply());

        const first = store.selectOrganization(other);
        const second = store.selectOrganization(mockOrganization);
        useAuthStore().staleSession = true;
        await Promise.all([first, second]);

        expect(note()).toBeNull();
      });

      // The mirror of the queued case above: the newest selection is the
      // withheld one, so the older one still waiting must not go out later.
      it('does not send a queued selection once a newer one was withheld', async () => {
        signIn();
        const third: Organization = { ...mockOrganization, objid: 'org-333', extid: 'on333abc' };
        axiosMock?.onPost(SYNC_URL).reply(slowReply());

        const first = store.selectOrganization(other);
        const second = store.selectOrganization(mockOrganization);
        useAuthStore().staleSession = true;
        await store.selectOrganization(third);
        useAuthStore().staleSession = false;
        await Promise.all([first, second]);

        expect(store.currentOrganization).toEqual(third);
        expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual(['org-999']);
        expect(note()).toBeNull();
      });

      it('goes out unnoted when sessionStorage is unavailable', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(200, { success: true });
        vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
          throw new Error('denied');
        });
        vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
          throw new Error('denied');
        });

        await expect(store.selectOrganization(other)).resolves.toBeUndefined();

        expect(store.currentOrganization).toEqual(other);
        expect(syncPosts()).toHaveLength(1);
      });

      it('is dropped when the store is reset', async () => {
        signIn();
        axiosMock?.onPost(SYNC_URL).reply(slowReply());

        const pending = store.selectOrganization(other);
        store.$reset();

        expect(note()).toBeNull();
        await pending;
        expect(note()).toBeNull();
      });

      // The first successful list fetch of a page load sends the note again.
      describe('after a page load', () => {
        it('is sent again when the list loads, and becomes current once accepted', async () => {
          signIn();
          leaveNote('org-123');
          axiosMock?.onPost(SYNC_URL).reply(slowReply());

          await loadList();

          // Not before the server has accepted it
          expect(store.currentOrganization).toBeNull();
          await vi.waitFor(() => expect(store.currentOrganization?.objid).toBe('org-123'));
          expect(note()).toBeNull();
          expect(syncBodies().map((body) => body.organization_id)).toEqual(['org-123']);
        });

        it('keeps a rename confirmed while an earlier selection is being retried', async () => {
          signIn();
          store.currentOrganization = mockOrganization;
          leaveNote(mockOrganization.objid);
          let accept!: () => void;
          const pending = new Promise<void>((resolve) => { accept = resolve; });
          axiosMock?.onPost(SYNC_URL).reply(async () => {
            await pending;
            return [200, { success: true }];
          });
          await loadList();
          await vi.waitFor(() => expect(syncPosts()).toHaveLength(1));

          const rename = { display_name: 'Latest' };
          axiosMock?.onPut('/api/organizations/on123abc').reply(200, {
            record: { ...mockOrganizationRaw, ...rename },
          });
          await store.updateOrganization('on123abc', rename);
          accept();
          await vi.waitFor(() => expect(note()).toBeNull());

          expect(store.currentOrganization).toMatchObject(rename);
          expect(store.organizations[0]).toMatchObject(rename);
        });

        // The server orders it against selections made since by its age.
        it('is sent with its age, counted from the selection', async () => {
          signIn();
          leaveNote('org-123', 5_000);
          axiosMock?.onPost(SYNC_URL).reply(200, { success: true });

          await loadList();
          await vi.waitFor(() => expect(note()).toBeNull());

          const [body] = syncBodies();
          expect(body.selection_age_ms).toBeGreaterThanOrEqual(5_000);
          expect(body.selection_age_ms).toBeLessThan(10_000);
        });

        it('does not become current when the server refuses it', async () => {
          signIn();
          vi.spyOn(console, 'warn').mockImplementation(() => {});
          leaveNote('org-123');
          axiosMock?.onPost(SYNC_URL).reply(422, { message: 'Selection superseded' });

          await loadList();
          await vi.waitFor(() => expect(note()).toBeNull());

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(1);
        });

        it('does not become current without an answer, and keeps its age', async () => {
          signIn();
          const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
          leaveNote('org-123', 5_000);
          const at = notedAt();
          axiosMock?.onPost(SYNC_URL).networkError();

          await loadList();
          await vi.waitFor(() => expect(warn).toHaveBeenCalledTimes(1));
          await new Promise((resolve) => setTimeout(resolve, 0));

          expect(store.currentOrganization).toBeNull();
          // Still counted from the selection, not from this attempt
          expect(notedAt()).toBe(at);
        });

        it('is dropped, not sent, when another account left it', async () => {
          signIn();
          leaveNote('org-123', 0, 'ur-someone-else');

          await loadList();

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(0);
          expect(note()).toBeNull();
        });

        it('is dropped when it names no account', async () => {
          signIn();
          sessionStorage.setItem(
            PENDING_ORG_SELECTION_KEY,
            JSON.stringify({ objid: 'org-123', at: Date.now() })
          );

          await loadList();

          expect(syncPosts()).toHaveLength(0);
          expect(sessionStorage.getItem(PENDING_ORG_SELECTION_KEY)).toBeNull();
        });

        it('gives way to a selection made while it is on its way', async () => {
          signIn();
          leaveNote('org-123');
          axiosMock?.onPost(SYNC_URL).reply(slowReply());

          await loadList();
          await store.selectOrganization(other);

          expect(store.currentOrganization).toEqual(other);
          expect(syncBodies().map((body) => body.organization_id)).toEqual(['org-123', 'org-999']);
          expect(note()).toBeNull();
        });

        it('does not move a tab the route moved while it was on its way', async () => {
          signIn();
          leaveNote('org-123');
          axiosMock?.onPost(SYNC_URL).reply(slowReply());

          await loadList();
          store.setCurrentOrganization(other);
          await vi.waitFor(() => expect(note()).toBeNull());

          expect(store.currentOrganization).toEqual(other);
        });

        it('is dropped, not sent, when it is too old', async () => {
          signIn();
          leaveNote('org-123', PENDING_ORG_SELECTION_MAX_AGE_MS + 1);

          await loadList();

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(0);
          expect(note()).toBeNull();
        });

        it('is dropped when it is dated in the future', async () => {
          signIn();
          leaveNote('org-123', -60_000);

          await loadList();

          expect(syncPosts()).toHaveLength(0);
          expect(note()).toBeNull();
        });

        it('is dropped when it is unreadable', async () => {
          signIn();
          sessionStorage.setItem(PENDING_ORG_SELECTION_KEY, 'org-123'); // not JSON

          await loadList();

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(0);
          expect(sessionStorage.getItem(PENDING_ORG_SELECTION_KEY)).toBeNull();
        });

        it('is dropped when it names an organization that is not in the list', async () => {
          signIn();
          leaveNote('org-gone');

          await loadList();

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(0);
          expect(note()).toBeNull();
        });

        it('changes nothing without a note', async () => {
          signIn();

          await loadList();

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(0);
        });

        // The tab must not move to a selection the server is not told about.
        it('changes nothing while protected actions are unavailable', async () => {
          signIn();
          useAuthStore().staleSession = true;
          leaveNote('org-123');

          await loadList();

          expect(store.currentOrganization).toBeNull();
          expect(syncPosts()).toHaveLength(0);
          expect(note()).toBe('org-123');
        });

        it('is not sent when the list fails to load', async () => {
          signIn();
          leaveNote('org-123');
          axiosMock?.onGet('/api/organizations').reply(500);

          await expect(store.fetchOrganizations()).rejects.toThrow();

          expect(syncPosts()).toHaveLength(0);
          expect(note()).toBe('org-123');
        });

        it('is sent once per page load', async () => {
          signIn();
          const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
          leaveNote('org-123');
          axiosMock?.onPost(SYNC_URL).networkError();

          await loadList();
          await vi.waitFor(() => expect(warn).toHaveBeenCalledTimes(1));
          // Let the chain finish. Unanswered again, so the note stays for
          // the next page load.
          await new Promise((resolve) => setTimeout(resolve, 0));
          expect(note()).toBe('org-123');

          // A later list fetch in the same page load must not move the tab back
          store.setCurrentOrganization(other);
          await loadList();

          expect(store.currentOrganization).toEqual(other);
          expect(syncPosts()).toHaveLength(1);
        });

        it('leaves a write made in this page load alone', async () => {
          signIn();
          axiosMock?.onPost(SYNC_URL).reply(slowReply());

          const pending = store.selectOrganization(mockOrganization);
          await loadList();
          await pending;

          expect(syncPosts()).toHaveLength(1);
        });
      });
    });

    describe('tab-local changes do not reach the server', () => {
      it('route-driven fetchOrganization does not sync', async () => {
        signIn();
        axiosMock?.onGet('/api/organizations/on123abc').reply(200, { record: mockOrganizationRaw });

        await store.fetchOrganization('on123abc');

        expect(store.currentOrganization?.objid).toBe('org-123');
        expect(syncPosts()).toHaveLength(0);
      });

      it('setCurrentOrganization does not sync', () => {
        signIn();

        store.setCurrentOrganization(other);

        expect(store.currentOrganization).toEqual(other);
        expect(syncPosts()).toHaveLength(0);
      });
    });

    describe('defaultOrganization', () => {
      it('is null with an empty list', () => {
        expect(store.defaultOrganization).toBeNull();
      });

      it("prefers this user's default org, then the first", () => {
        store.organizations = [other, { ...mockOrganization, is_current_user_default: true }];
        expect(store.defaultOrganization?.objid).toBe('org-123');

        store.organizations = [other, mockOrganization];
        expect(store.defaultOrganization?.objid).toBe('org-999');
      });

      // is_default marks the OWNER's auto-created workspace; a member of
      // someone else's default workspace sees it flagged too.
      it("ignores is_default on someone else's default workspace", () => {
        store.organizations = [
          { ...other, is_default: true },
          { ...mockOrganization, is_current_user_default: true },
        ];
        expect(store.defaultOrganization?.objid).toBe('org-123');
      });
    });

    describe('setDefaultOrganization', () => {
      const DEFAULT_URL = '/api/account/update-default-organization';
      const defaultPosts = () =>
        (axiosMock?.history.post ?? []).filter((r) => r.url === DEFAULT_URL);
      // The list as the server returns it once `org-999` is the default
      const listAfter = {
        records: [
          { ...mockOrganizationRaw, is_current_user_default: false },
          {
            ...mockOrganizationRaw,
            objid: 'org-999',
            extid: 'on999xyz',
            display_name: 'Other Organization',
            is_current_user_default: true,
          },
        ],
        count: 2,
      };

      beforeEach(() => {
        store.organizations = [{ ...mockOrganization, is_current_user_default: true }, other];
        store.setCurrentOrganization(store.organizations[0]);
      });

      it('posts the objid, refetches the list, and makes the org current', async () => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).reply(200, {
          organization_id: 'org-999',
          previous_default_organization_id: 'org-123',
        });
        axiosMock?.onGet('/api/organizations').reply(200, listAfter);

        const result = await store.setDefaultOrganization(other);

        expect(JSON.parse(defaultPosts()[0].data)).toEqual({ organization_id: 'org-999' });
        expect(result).toEqual({
          organization_id: 'org-999',
          previous_default_organization_id: 'org-123',
        });
        expect(store.defaultOrganization?.objid).toBe('org-999');
        expect(store.currentOrganization?.objid).toBe('org-999');
        expect(store.currentOrganization?.is_current_user_default).toBe(true);
        // The server selected it already; nothing is written back
        expect(syncPosts()).toHaveLength(0);
      });

      it('uses the refreshed personal default when the saved workspace disappears', async () => {
        signIn();
        const remaining = { ...mockOrganizationRaw, objid: 'org-333', extid: 'on333abc' };
        axiosMock?.onPost(DEFAULT_URL).reply(200, { organization_id: other.objid });
        axiosMock?.onGet('/api/organizations').reply(200, {
          records: [
            { ...remaining, is_default: true },
            { ...mockOrganizationRaw, is_current_user_default: true },
          ],
          count: 2,
        });

        const result = await store.setDefaultOrganization(other);

        expect(store.currentOrganization).toBe(store.organizations[1]);
        expect(result.unavailable).toBe(true);
        expect(defaultPosts()).toHaveLength(1);
        expect(syncPosts()).toHaveLength(0);
      });

      it('uses the first remaining workspace without marking it as the default', async () => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).reply(200, { organization_id: other.objid });
        axiosMock?.onGet('/api/organizations').reply(200, {
          records: [mockOrganizationRaw],
          count: 1,
        });

        await store.setDefaultOrganization(other);

        expect(store.currentOrganization).toBe(store.organizations[0]);
        expect(store.currentOrganization?.is_current_user_default).toBe(false);
      });

      it('clears the selection when no workspace remains after saving', async () => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).reply(200, { organization_id: other.objid });
        axiosMock?.onGet('/api/organizations').reply(200, { records: [], count: 0 });

        const result = await store.setDefaultOrganization(other);

        expect(store.currentOrganization).toBeNull();
        expect(result.unavailable).toBe(true);
      });

      it('keeps an accepted workspace even if uncached when the refresh fails', async () => {
        signIn();
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        store.organizations = [mockOrganization];
        axiosMock?.onPost(DEFAULT_URL).reply(200, { organization_id: other.objid });
        axiosMock?.onGet('/api/organizations').reply(503);

        const result = await store.setDefaultOrganization(other);

        expect(store.currentOrganization).toEqual({ ...other, is_current_user_default: true });
        expect(result.unavailable).toBeUndefined();
      });

      it('moves the default flag locally when the refetch fails', async () => {
        signIn();
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(DEFAULT_URL).reply(200, {
          organization_id: 'org-999',
          previous_default_organization_id: null,
        });
        axiosMock?.onGet('/api/organizations').reply(500);

        await store.setDefaultOrganization(other);

        expect(store.organizations.map((o) => o.is_current_user_default)).toEqual([false, true]);
        expect(store.currentOrganization?.objid).toBe('org-999');
      });

      it.each([
        [503, {}],
        [200, { success: true }],
        [200, { organization_id: 'org-123' }],
      ] as const)('checks the saved default after an inconclusive %i reply (%j)', async (status, body) => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).reply(status, body);
        axiosMock?.onGet('/api/organizations').reply(200, listAfter);

        const result = await store.setDefaultOrganization(other);

        expect(result.organization_id).toBe(other.objid);
        expect(store.currentOrganization).toBe(store.organizations[1]);
        expect(store.defaultOrganization?.objid).toBe(other.objid);
        expect(defaultPosts()).toHaveLength(1);
        expect(axiosMock?.history.get).toHaveLength(1);
        expect(syncPosts()).toHaveLength(0);
      });

      it('requires a personal default flag, even if the first workspace matches', async () => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).networkError();
        axiosMock?.onGet('/api/organizations').reply(200, {
          records: [{ ...listAfter.records[1], is_current_user_default: false }, listAfter.records[0]],
          count: 2,
        });

        await expect(store.setDefaultOrganization(other)).rejects.toBeTruthy();

        expect(axiosMock?.history.get).toHaveLength(1);
        expect(store.currentOrganization?.objid).toBe('org-123');
        expect(store.defaultUnconfirmed).toBe(false);
      });

      it.each([
        ['active', 'org-333'],
        ['other', 'org-123'],
        ['empty', undefined],
      ] as const)(
        'reconciles a missing workspace after a lost reply (%s)',
        async (selection, expected) => {
          signIn();
          const fallback = { ...mockOrganizationRaw, objid: 'org-333', extid: 'on333xyz' };
          const records = selection === 'empty' ? [] : [fallback, listAfter.records[0]];
          if (selection !== 'other') store.setCurrentOrganization(other);
          axiosMock?.onPost(DEFAULT_URL).reply(503);
          axiosMock?.onGet('/api/organizations').reply(200, { records, count: records.length });

          const result = await store.setDefaultOrganization(other);

          expect(result.unavailable).toBe(true);
          expect(store.currentOrganization?.objid).toBe(expected);
          expect(defaultPosts()).toHaveLength(1);
          expect(syncPosts()).toHaveLength(0);
        }
      );

      it('allows retry until a fresh list resolves an unanswered change', async () => {
        signIn();
        vi.spyOn(console, 'warn').mockImplementation(() => {});
        axiosMock?.onPost(DEFAULT_URL).networkError();
        axiosMock?.onGet('/api/organizations').replyOnce(503);
        axiosMock?.onGet('/api/organizations').reply(200, listAfter);

        await expect(store.setDefaultOrganization(other)).rejects.toBeTruthy();
        expect(store.defaultUnconfirmed).toBe(true);
        expect(store.currentOrganization?.objid).toBe('org-123');

        await store.fetchOrganizations();
        expect(store.defaultUnconfirmed).toBe(false);
        expect(store.defaultOrganization?.objid).toBe(other.objid);
        expect(defaultPosts()).toHaveLength(1);
      });

      it('throws and changes nothing when the server refuses', async () => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).reply(422, { message: 'Invalid organization' });

        await expect(store.setDefaultOrganization(other)).rejects.toBeTruthy();

        expect(store.defaultOrganization?.objid).toBe('org-123');
        expect(store.currentOrganization?.objid).toBe('org-123');
        expect(axiosMock?.history.get ?? []).toHaveLength(0);
      });

      it('throws on a response without the new default', async () => {
        signIn();
        axiosMock?.onPost(DEFAULT_URL).reply(200, { success: true });

        await expect(store.setDefaultOrganization(other)).rejects.toThrow(
          'Unable to update the default organization. Please try again.'
        );
        expect(store.currentOrganization?.objid).toBe('org-123');
      });

      // The server selects the org as well, so the default change and the
      // selection writes share one chain: whichever lands last is what a
      // reload shows, and that must be the user's last choice.
      describe('ordered with selections', () => {
        const third: Organization = {
          ...mockOrganization,
          objid: 'org-333',
          extid: 'on333abc',
          display_name: 'Third Organization',
        };
        const fourth: Organization = { ...third, objid: 'org-444', extid: 'on444abc' };
        const listBefore = {
          records: listAfter.records.map((org) => ({
            ...org, is_current_user_default: org.objid === mockOrganization.objid,
          })),
          count: 2,
        };
        const listAfterThird = {
          records: [
            ...listAfter.records.map((o) => ({ ...o, is_current_user_default: false })),
            {
              ...mockOrganizationRaw,
              objid: third.objid,
              extid: third.extid,
              is_current_user_default: true,
            },
          ],
          count: 3,
        };
        const delay = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
        // A promise that settles when `open()` is called, to hold a reply
        const gate = () => {
          let open!: () => void;
          const opened = new Promise<void>((resolve) => {
            open = resolve;
          });
          return { opened, open };
        };
        // Logs each selection write when sent and when answered, which is
        // once `held` settles (10ms without it)
        const logSelections = (events: string[], held?: Promise<void>) =>
          axiosMock?.onPost(SYNC_URL).reply(async (config: AxiosRequestConfig) => {
            const { organization_id: id } = JSON.parse(config.data);
            events.push(`sent:${id}`);
            await (held ?? delay(10));
            events.push(`replied:${id}`);
            return [200, { success: true }];
          });
        // The same for default changes, answered at once without `held`;
        // accepted, or refused with `status`
        const logDefaults = (events: string[], held?: Promise<void>, status = 200) =>
          axiosMock?.onPost(DEFAULT_URL).reply(async (config: AxiosRequestConfig) => {
            const { organization_id: id } = JSON.parse(config.data);
            events.push(`sent:default:${id}`);
            if (held) await held;
            events.push(`replied:default:${id}`);
            return status === 200
              ? [200, { organization_id: id, previous_default_organization_id: 'org-123' }]
              : [status, { message: 'Invalid organization' }];
          });
        const listLoads = () => axiosMock?.history.get ?? [];

        it('keeps a newer default saved elsewhere while waiting for a switch', async () => {
          signIn();
          const selection = gate();
          logSelections([], selection.opened);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listAfterThird);

          const switching = store.selectOrganization({ ...third, is_current_user_default: false });
          const saving = store.setDefaultOrganization(other);
          expect(listLoads()).toHaveLength(0);
          expect(defaultPosts()).toHaveLength(0);
          selection.open();
          await switching;
          const result = await saving;

          expect(defaultPosts()).toHaveLength(0);
          expect(result.changedElsewhere).toBe(true);
          expect(store.defaultOrganization?.objid).toBe(third.objid);
          expect(store.currentOrganization?.objid).toBe(third.objid);
          expect(store.currentOrganization?.is_current_user_default).toBe(true);

          // The same choice is allowed when the user submits it again.
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);
          await store.setDefaultOrganization(other);
          expect(defaultPosts()).toHaveLength(1);
          expect(store.defaultOrganization?.objid).toBe(other.objid);
        });

        it('distinguishes a newly saved first workspace from the fallback', async () => {
          signIn();
          store.organizations = [{ ...mockOrganization, is_current_user_default: false }, other];
          logSelections([]);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listBefore);

          const switching = store.selectOrganization(other);
          const result = await store.setDefaultOrganization(other);
          await switching;

          expect(defaultPosts()).toHaveLength(0);
          expect(result.changedElsewhere).toBe(true);
          expect(store.organizations[0].is_current_user_default).toBe(true);
          expect(store.currentOrganization?.objid).toBe(other.objid);
        });

        it('does not post after a reset during the check for a queued save', async () => {
          signIn();
          const check = gate();
          logSelections([]);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').reply(async () => {
            await check.opened;
            return [200, listBefore];
          });

          const switching = store.selectOrganization(third);
          const saving = store.setDefaultOrganization(other);
          await switching;
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          store.$reset();
          check.open();
          await expect(saving).rejects.toBeInstanceOf(CanceledError);
          expect(defaultPosts()).toHaveLength(0);
          expect(store.defaultUnconfirmed).toBe(false);
        });

        it('limits the wait for a replacement list without cancelling the other page', async () => {
          signIn();
          const check = gate();
          const replacement = gate();
          const events: string[] = [];
          logSelections(events, Promise.resolve());
          logDefaults(events);
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await check.opened;
            return [200, listBefore];
          });
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await replacement.opened;
            return [200, listAfterThird];
          });

          vi.useFakeTimers();
          try {
            const switching = store.selectOrganization(third);
            const saving = store.setDefaultOrganization(other).catch(() => 'failed');
            await switching;
            await vi.advanceTimersByTimeAsync(6_000);
            expect(listLoads()).toHaveLength(1);
            const loading = store.refreshDirectory();
            const next = store.selectOrganization(fourth);
            check.open();
            await vi.advanceTimersByTimeAsync(4_001);

            expect(events).toContain('sent:org-444');
            expect(await saving).toBe('failed');
            expect(store.defaultUnconfirmed).toBe(true);
            expect(store.isListLoading).toBe(true);
            replacement.open();
            await Promise.all([loading, next]);
            expect(defaultPosts()).toHaveLength(0);
            expect(store.defaultOrganization?.objid).toBe(third.objid);
            expect(store.currentOrganization?.objid).toBe(fourth.objid);
          } finally {
            replacement.open();
            vi.useRealTimers();
          }
        });

        it('sends a later switch even if a queued default cannot be checked', async () => {
          signIn();
          const selection = gate();
          logSelections([], selection.opened);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').networkError();

          const switching = store.selectOrganization(third);
          const saving = store.setDefaultOrganization(other);
          const next = store.selectOrganization(fourth);
          selection.open();
          await expect(saving).rejects.toThrow();
          await Promise.all([switching, next]);

          expect(defaultPosts()).toHaveLength(0);
          expect(listLoads()).toHaveLength(1);
          expect(store.defaultUnconfirmed).toBe(true);
          expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual([
            third.objid, fourth.objid,
          ]);
          expect(store.currentOrganization?.objid).toBe(fourth.objid);
        });

        it('is sent only after a selection already on its way is answered', async () => {
          signIn();
          const events: string[] = [];
          logSelections(events);
          logDefaults(events);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listBefore);
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          const switching = store.selectOrganization(third);
          await store.setDefaultOrganization(other);
          await switching;

          expect(events).toEqual([
            'sent:org-333',
            'replied:org-333',
            'sent:default:org-999',
            'replied:default:org-999',
          ]);
          expect(store.currentOrganization?.objid).toBe('org-999');
          expect(store.defaultOrganization?.objid).toBe('org-999');
        });

        // The earlier write is still in flight when the later selection is
        // made; it must not take that selection ahead of the default change.
        it('sends a selection made after it, after it', async () => {
          signIn();
          const events: string[] = [];
          logSelections(events);
          logDefaults(events);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listBefore);
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          const switching = store.selectOrganization(third);
          const defaulting = store.setDefaultOrganization(other);
          const switchingBack = store.selectOrganization(mockOrganization);
          await Promise.all([switching, defaulting, switchingBack]);

          expect(events).toEqual([
            'sent:org-333',
            'replied:org-333',
            'sent:default:org-999',
            'replied:default:org-999',
            'sent:org-123',
            'replied:org-123',
          ]);
          expect(store.currentOrganization?.objid).toBe('org-123');
        });

        it('keeps a selection made while it is on its way, and its note', async () => {
          signIn();
          const events: string[] = [];
          const defaultHeld = gate();
          const selectionHeld = gate();
          logSelections(events, selectionHeld.opened);
          logDefaults(events, defaultHeld.opened);
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          const defaulting = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(events).toEqual(['sent:default:org-999']));
          const switching = store.selectOrganization(third);
          defaultHeld.open();
          // The default reply has been handled once the list reloads
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));

          expect(events).toEqual([
            'sent:default:org-999',
            'replied:default:org-999',
            'sent:org-333',
          ]);
          expect(note()).toBe('org-333');

          selectionHeld.open();
          await Promise.all([defaulting, switching]);

          expect(store.currentOrganization).toEqual(third);
          expect(store.defaultOrganization?.objid).toBe('org-999');
          expect(note()).toBeNull();
        });

        it('drops the missing workspace even when selected again during the refresh', async () => {
          signIn();
          logDefaults([]);
          logSelections([]);
          const listHeld = gate();
          axiosMock?.onGet('/api/organizations').reply(async () => {
            await listHeld.opened;
            return [200, { records: [mockOrganizationRaw], count: 1 }];
          });

          const defaulting = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          await store.selectOrganization(other);
          expect(store.currentOrganization?.objid).toBe(other.objid);
          listHeld.open();
          const result = await defaulting;

          expect(store.currentOrganization).toBe(store.organizations[0]);
          expect(result.unavailable).toBe(true);
          expect(syncPosts()).toHaveLength(1);
        });

        it('uses the replacement list when another page cancels the refresh', async () => {
          signIn();
          logDefaults([]);
          const first = gate();
          const replacement = gate();
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await first.opened;
            return [200, listAfter];
          });
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await replacement.opened;
            return [200, { records: [mockOrganizationRaw], count: 1 }];
          });

          const defaulting = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          const loading = store.fetchOrganizations();
          first.open();
          // Let the canceled request settle before the replacement replies.
          await delay(0);
          replacement.open();
          const [result] = await Promise.all([defaulting, loading]);

          expect(store.currentOrganization).toBe(store.organizations[0]);
          expect(result.unavailable).toBe(true);
          expect(syncPosts()).toHaveLength(0);
        });

        it('keeps a selection made while the list reloads', async () => {
          signIn();
          const listHeld = gate();
          logSelections([]);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').reply(async () => {
            await listHeld.opened;
            return [200, listAfter];
          });

          const defaulting = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          await store.selectOrganization(third);
          listHeld.open();
          await defaulting;

          expect(store.currentOrganization).toEqual(third);
          expect(store.defaultOrganization?.objid).toBe('org-999');
        });

        // The refetch failing does not make the default change fall back to
        // moving the tab over a choice made meanwhile.
        it('keeps a selection made while the list reload fails', async () => {
          signIn();
          vi.spyOn(console, 'warn').mockImplementation(() => {});
          const listHeld = gate();
          logSelections([]);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').reply(async () => {
            await listHeld.opened;
            return [500];
          });

          const defaulting = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          await store.selectOrganization(third);
          listHeld.open();
          await defaulting;

          expect(store.currentOrganization).toEqual(third);
          expect(store.defaultOrganization?.objid).toBe('org-999');
          expect(store.organizations.map((o) => o.is_current_user_default)).toEqual([false, true]);
        });

        it('writes nothing once the store is reset while the list reloads', async () => {
          signIn();
          vi.spyOn(console, 'warn').mockImplementation(() => {});
          const listHeld = gate();
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').reply(async () => {
            await listHeld.opened;
            return [200, listAfter];
          });

          const defaulting = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          store.$reset();
          listHeld.open();
          await defaulting;

          expect(store.currentOrganization).toBeNull();
          expect(store.organizations).toEqual([]);
        });

        it('does not recheck a lost reply for a previous account', async () => {
          signIn();
          const reply = gate();
          logDefaults([], reply.opened, 503);

          const saving = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(defaultPosts()).toHaveLength(1));
          store.$reset();
          reply.open();

          await expect(saving).rejects.toBeInstanceOf(CanceledError);
          expect(listLoads()).toHaveLength(0);
          expect(store.defaultUnconfirmed).toBe(false);
        });

        it('is not sent when the store is reset while it waits its turn', async () => {
          signIn();
          const events: string[] = [];
          logSelections(events);
          logDefaults(events);

          const switching = store.selectOrganization(third);
          const defaulting = store.setDefaultOrganization(other);
          store.$reset();

          // Cancelled, as an aborted request is, rather than refused
          await expect(defaulting).rejects.toBeInstanceOf(CanceledError);
          await switching;
          expect(events).toEqual(['sent:org-333', 'replied:org-333']);
        });

        // Refused, it changes nothing: a selection queued before it still
        // goes out, after the one in flight, as if it had not been made.
        it('leaves a selection queued before it to go out when refused', async () => {
          signIn();
          const events: string[] = [];
          logSelections(events);
          logDefaults(events, undefined, 422);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listBefore);

          const first = store.selectOrganization(third);
          const queued = store.selectOrganization(fourth);
          await expect(store.setDefaultOrganization(other)).rejects.toBeTruthy();
          await Promise.all([first, queued]);

          expect(events).toEqual([
            'sent:org-333',
            'replied:org-333',
            'sent:org-444',
            'replied:org-444',
            'sent:default:org-999',
            'replied:default:org-999',
          ]);
          expect(store.currentOrganization).toEqual(fourth);
          expect(note()).toBeNull();
        });

        // Accepted, it is the newest choice: the queued selection goes out
        // before it, never after.
        it('goes out after a selection queued before it, and wins', async () => {
          signIn();
          const events: string[] = [];
          logSelections(events);
          logDefaults(events);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listBefore);
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          const first = store.selectOrganization(third);
          const queued = store.selectOrganization(fourth);
          await store.setDefaultOrganization(other);
          await Promise.all([first, queued]);

          expect(events).toEqual([
            'sent:org-333',
            'replied:org-333',
            'sent:org-444',
            'replied:org-444',
            'sent:default:org-999',
            'replied:default:org-999',
          ]);
          expect(store.currentOrganization?.objid).toBe('org-999');
        });

        // The note left by the last page load is sent again (and moves the
        // tab once accepted) before the default change goes out.
        it('lets a selection sent again before it move the tab when refused', async () => {
          signIn();
          leaveNote('org-999');
          logSelections([]);
          logDefaults([], undefined, 422);
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          await store.fetchOrganizations();
          await expect(store.setDefaultOrganization(third)).rejects.toBeTruthy();

          expect(store.currentOrganization?.objid).toBe('org-999');
          expect(note()).toBeNull();
        });

        it('becomes current after a selection sent again before it', async () => {
          signIn();
          leaveNote('org-999');
          logSelections([]);
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listAfter);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listAfter);
          axiosMock?.onGet('/api/organizations').reply(200, listAfterThird);

          await store.fetchOrganizations();
          await store.setDefaultOrganization(third);

          expect(store.currentOrganization?.objid).toBe('org-333');
        });

        it('keeps a newer selection while confirming a lost reply', async () => {
          signIn();
          const refresh = gate();
          logSelections([]);
          axiosMock?.onPost(DEFAULT_URL).networkError();
          axiosMock?.onGet('/api/organizations').reply(async () => {
            await refresh.opened;
            return [200, listAfter];
          });

          const save = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          await store.selectOrganization(third);
          refresh.open();
          await save;

          expect(store.currentOrganization?.objid).toBe(third.objid);
          expect(store.defaultOrganization?.objid).toBe(other.objid);
        });

        it('discards an unfinished check after a newer save', async () => {
          signIn();
          const refresh = gate();
          axiosMock?.onPost(DEFAULT_URL).replyOnce(503);
          axiosMock?.onPost(DEFAULT_URL).reply(200, { organization_id: third.objid });
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await refresh.opened;
            return [200, listAfter];
          });
          axiosMock?.onGet('/api/organizations').reply(200, listAfterThird);

          const first = store.setDefaultOrganization(other);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(1));
          await store.setDefaultOrganization(third);
          refresh.open();
          await expect(first).rejects.toBeInstanceOf(CanceledError);

          expect(store.currentOrganization?.objid).toBe(third.objid);
          expect(store.defaultOrganization?.objid).toBe(third.objid);
          expect(store.defaultUnconfirmed).toBe(false);
        });

        it('leaves the tab to the later of two default changes', async () => {
          signIn();
          vi.spyOn(console, 'warn').mockImplementation(() => {});
          const events: string[] = [];
          logDefaults(events);
          const loads = [gate(), gate()];
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await loads[0].opened;
            return [200, listAfter];
          });
          // The second save checks the first change before posting.
          axiosMock?.onGet('/api/organizations').replyOnce(200, listAfter);
          axiosMock?.onGet('/api/organizations').replyOnce(async () => {
            await loads[1].opened;
            return [200, listAfterThird];
          });

          const first = store.setDefaultOrganization(other);
          const second = store.setDefaultOrganization(third);
          await vi.waitFor(() => expect(listLoads()).toHaveLength(3));
          // The first reload, cut short by the second, ends first
          loads[0].open();
          await first;
          loads[1].open();
          await second;

          expect(events).toEqual([
            'sent:default:org-999',
            'replied:default:org-999',
            'sent:default:org-333',
            'replied:default:org-333',
          ]);
          expect(store.currentOrganization?.objid).toBe('org-333');
        });

        it('becomes current when a later default change is refused', async () => {
          signIn();
          vi.spyOn(console, 'warn').mockImplementation(() => {});
          axiosMock?.onPost(DEFAULT_URL).reply((config: AxiosRequestConfig) => {
            const { organization_id: id } = JSON.parse(config.data);
            return id === 'org-333'
              ? [422, { message: 'Invalid organization' }]
              : [200, { organization_id: id, previous_default_organization_id: 'org-123' }];
          });
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          const first = store.setDefaultOrganization(other);
          const second = store.setDefaultOrganization(third);
          await expect(second).rejects.toBeTruthy();
          await first;

          expect(store.currentOrganization?.objid).toBe('org-999');
        });

        // A fault in one write, not a reply, must not stall those behind it.
        it('sends the writes behind one that throws', async () => {
          signIn();
          vi.spyOn(console, 'warn')
            .mockImplementationOnce(() => {
              throw new Error('broken');
            })
            .mockImplementation(() => {});
          axiosMock?.onPost(SYNC_URL).reply(500, { message: 'boom' });
          logDefaults([]);
          axiosMock?.onGet('/api/organizations').replyOnce(200, listBefore);
          axiosMock?.onGet('/api/organizations').reply(200, listAfter);

          const switching = store.selectOrganization(third);
          const defaulting = store.setDefaultOrganization(other);

          await expect(switching).resolves.toBeUndefined();
          await defaulting;
          expect(defaultPosts()).toHaveLength(1);
          expect(store.currentOrganization?.objid).toBe('org-999');

          await store.selectOrganization(fourth);
          expect(syncPosts()).toHaveLength(2);
        });

        it('still sends a selection queued behind it when the server refuses', async () => {
          signIn();
          logSelections([]);
          axiosMock?.onPost(DEFAULT_URL).reply(422, { message: 'Invalid organization' });

          const defaulting = store.setDefaultOrganization(other);
          const switching = store.selectOrganization(third);

          await expect(defaulting).rejects.toBeTruthy();
          await expect(switching).resolves.toBeUndefined();
          expect(syncPosts().map((r) => JSON.parse(r.data).organization_id)).toEqual(['org-333']);
          expect(store.currentOrganization).toEqual(third);
        });
      });
    });
  });

  describe('Creating organizations', () => {
    it('does not add a second card if the directory already received the saved workspace', async () => {
      store.organizations = [mockOrganization];
      axiosMock?.onPost('/api/organizations').reply(200, { record: mockOrganizationRaw });
      await store.createOrganization({ display_name: 'New Organization' });
      expect(store.organizations).toHaveLength(1);
    });

    it('creates a new organization successfully', async () => {
      const newOrgPayload = {
        display_name: 'New Organization',
        description: 'A new test organization',
      };

      axiosMock?.onPost('/api/organizations').reply(200, {
        record: mockOrganizationRaw,
      });

      const org = await store.createOrganization(newOrgPayload);

      expect(org).toEqual(mockOrganization);
      expect(store.organizations).toContainEqual(mockOrganization);
      expect(store.currentOrganization).toEqual(mockOrganization);
    });
  });

  describe('Updating organizations', () => {
    beforeEach(async () => {
      store.organizations = [mockOrganization];
      store.currentOrganization = mockOrganization;
    });

    describe('saving again after switching workspaces', () => {
      const path = '/api/organizations/on123abc';
      const rename = (display_name: string) => store.updateOrganization('on123abc', { display_name });
      const lifetime = (max_ttl: number) => store.updateSharingPolicy('on123abc', {
        recipient_email_mode: 'unrestricted',
        recipient_email_domains: [],
        passphrase_required: false,
        max_ttl,
      });

      beforeEach(() => {
        useBootstrapStore().authStatus = 'authenticated';
        useBootstrapStore().custid = 'owner';
      });

      // Let a second PUT finish first unless the store orders the two saves.
      function delayFirst(url = path, status = 200) {
        let release!: () => void;
        const gate = new Promise<void>((resolve) => { release = resolve; });
        axiosMock?.onPut(url).replyOnce(async ({ data }) => {
          await gate;
          return [status, { record: { ...mockOrganizationRaw, ...JSON.parse(data) } }];
        });
        axiosMock?.onPut(url).reply(({ data }) => [
          200, { record: { ...mockOrganizationRaw, ...JSON.parse(data) } },
        ]);
        return release;
      }

      const canReload = () => window.dispatchEvent(new Event('beforeunload', { cancelable: true }));

      it('guards reload while a second Sharing save waits and until its own reply arrives', async () => {
        const url = path + '/sharing-policy';
        const releaseFirst = delayFirst(url);
        let releaseSecond!: () => void;
        const gate = new Promise<void>((resolve) => { releaseSecond = resolve; });
        axiosMock?.onPut(url).reply(async ({ data }) => {
          await gate;
          return [200, { record: { ...mockOrganizationRaw, ...JSON.parse(data) } }];
        });
        expect(canReload()).toBe(true);
        const first = lifetime(1800);
        const second = lifetime(300);
        try {
          await vi.waitFor(() => expect(axiosMock?.history.put).toHaveLength(1));
          expect(canReload()).toBe(false);
          expect(store.hasQueuedSharingSave('on123abc')).toBe(true);
          expect(store.hasQueuedSharingSave('on2')).toBe(false);

          releaseFirst();
          await vi.waitFor(() => expect(axiosMock?.history.put).toHaveLength(2));
          expect(store.hasQueuedSharingSave('on123abc')).toBe(false);
          expect(canReload()).toBe(false);
        } finally {
          releaseFirst();
          releaseSecond();
          await Promise.all([first, second]);
        }
        expect(canReload()).toBe(true);
      });

      it('clears the Sharing warning on reset even before a delayed reply arrives', async () => {
        const release = delayFirst(path + '/sharing-policy');
        const save = lifetime(1800);
        try {
          expect(canReload()).toBe(false);
          store.$reset();
          expect(canReload()).toBe(true);
        } finally {
          release();
          await save;
        }
      });

      it.each(['name', 'lifetime'])('applies the last %s after a delayed save', async (field) => {
        const name = field === 'name';
        const release = delayFirst(name ? path : `${path}/sharing-policy`);
        const first = name ? rename('First') : lifetime(3600);
        await vi.waitFor(() => expect(axiosMock?.history.put).toHaveLength(1));
        const second = name ? rename('Second') : lifetime(7200);
        try {
          await flushPromises();
          expect(axiosMock?.history.put).toHaveLength(1);
        } finally {
          release();
        }
        const [, saved] = await Promise.all([first, second]);
        const expected = name ? { display_name: 'Second' } : { sharing_policy: { max_ttl: 7200 } };
        expect(saved).toMatchObject(expected);
        expect(store.currentOrganization).toMatchObject(expected);
        expect(store.organizations[0]).toMatchObject(expected);
        expect(axiosMock?.history.put).toHaveLength(2);
        expect(store.loading).toBe(false);
      });

      it('keeps the next save moving after a rejected save and bounds the wait', async () => {
        const release = delayFirst(path, 422);
        const rejected = expect(rename('Invalid')).rejects.toBeTruthy();
        const next = rename('Second');
        release();
        await rejected;
        await expect(next).resolves.toMatchObject({ display_name: 'Second' });
        expect(axiosMock?.history.put.map(({ timeout }) => timeout)).toEqual([10_000, 10_000]);
      });

      it('waits for the second save before sending a third', async () => {
        const releaseFirst = delayFirst();
        let releaseSecond!: () => void;
        const gate = new Promise<void>((resolve) => { releaseSecond = resolve; });
        axiosMock?.onPut(path).reply(async ({ data }) => {
          if (JSON.parse(data).display_name === 'Second') await gate;
          return [200, { record: { ...mockOrganizationRaw, ...JSON.parse(data) } }];
        });
        const saves = [rename('First'), rename('Second'), rename('Third')];
        releaseFirst();
        try {
          await vi.waitFor(() => expect(axiosMock?.history.put).toHaveLength(2));
          expect(store.loading).toBe(true);
        } finally {
          releaseSecond();
        }
        await Promise.all(saves);
        expect(store.currentOrganization?.display_name).toBe('Third');
      });

      it('keeps the client timeout for billing and lets a rename finish separately', async () => {
        const release = delayFirst();
        const billing_email = 'invoices@example.test';
        const billing = store.updateOrganization('on123abc', { billing_email });
        const name = rename('Latest');
        try {
          await flushPromises();
          expect(axiosMock?.history.put.map(({ timeout }) => timeout)).toEqual([5000, 10_000]);
          await name;
        } finally {
          release();
        }
        await Promise.all([billing, name]);
        expect(store.currentOrganization).toMatchObject({ display_name: 'Latest', billing_email });
      });

      it('allows another workspace to save independently', async () => {
        const release = delayFirst();
        const first = rename('First');
        const other = { ...mockOrganizationRaw, objid: 'org-2', extid: 'on2', display_name: 'Other' };
        axiosMock?.onPut('/api/organizations/on2').reply(200, { record: other });
        try {
          await expect(store.updateOrganization('on2', { display_name: 'Other' }))
            .resolves.toMatchObject({ display_name: 'Other' });
        } finally {
          release();
        }
        await first;
        expect(store.currentOrganization?.display_name).toBe('First');
      });

      it.each(['reset', 'stale session', 'change of account'])(
        'does not send a queued edit after a %s',
        async (reason) => {
          const release = delayFirst();
          const first = rename('First');
          await vi.waitFor(() => expect(axiosMock?.history.put).toHaveLength(1));
          const next = rename('Second');
          if (reason === 'reset') store.$reset();
          else if (reason === 'stale session') useAuthStore().staleSession = true;
          else useBootstrapStore().custid = 'other';
          release();
          await expect(next).rejects.toBeInstanceOf(CanceledError);
          await first;
          expect(axiosMock?.history.put).toHaveLength(1);
          if (reason === 'reset') expect(store.organizations).toEqual([]);
        }
      );
    });

    it.each(['rename', 'sharing'])('keeps both saves when %s responds last', async last => {
      const path = '/api/organizations/on123abc';
      const policy = {
        recipient_email_mode: 'unrestricted' as const,
        recipient_email_domains: [],
        passphrase_required: false,
        max_ttl: 86400,
      };
      const name = { display_name: 'Renamed' };
      const both = { ...mockOrganizationRaw, ...name, sharing_policy: policy };
      let release!: () => void;
      const pending = new Promise<void>((resolve) => { release = resolve; });
      axiosMock?.onPut(path).reply(async () => {
        if (last === 'rename') await pending;
        return [200, { record: last === 'rename' ? { ...mockOrganizationRaw, ...name } : both }];
      });
      axiosMock?.onPut(`${path}/sharing-policy`).reply(async () => {
        if (last === 'sharing') await pending;
        const stale = { ...mockOrganizationRaw, sharing_policy: policy };
        return [200, { record: last === 'sharing' ? stale : both }];
      });

      const rename = store.updateOrganization('on123abc', name);
      const sharing = store.updateSharingPolicy('on123abc', policy);
      try {
        await (last === 'rename' ? sharing : rename);
      } finally {
        release();
      }
      const result = await (last === 'rename' ? rename : sharing);
      const expected = { ...name, sharing_policy: policy };
      expect(result).toMatchObject(expected);
      expect(store.organizations[0]).toMatchObject(expected);
      expect(store.currentOrganization).toMatchObject(expected);
      expect(axiosMock?.history.get).toHaveLength(0);
    });

    it('rejects a reply for another workspace before applying it to the switcher', async () => {
      axiosMock?.onPut('/api/organizations/another').reply(200, {
        record: { ...mockOrganizationRaw, display_name: 'Different workspace' },
      });
      await expect(store.updateOrganization('another', { display_name: 'Renamed' })).rejects.toThrow();
      expect(store.currentOrganization).toEqual(mockOrganization);
      expect(store.organizations).toEqual([mockOrganization]);
    });

    it('updates an organization successfully', async () => {
      const updates = {
        display_name: 'Updated Organization Name',
      };

      const updatedOrgRaw = { ...mockOrganizationRaw, ...updates };

      axiosMock?.onPut('/api/organizations/on123abc').reply(200, {
        record: updatedOrgRaw,
      });

      const result = await store.updateOrganization('on123abc', updates);

      expect(result.display_name).toBe('Updated Organization Name');
      expect(store.organizations[0].display_name).toBe('Updated Organization Name');
      expect(store.currentOrganization?.display_name).toBe('Updated Organization Name');
    });
  });

  describe('Deleting organizations', () => {
    beforeEach(() => {
      store.organizations = [mockOrganization];
      store.currentOrganization = mockOrganization;
    });

    it('deletes an organization successfully', async () => {
      axiosMock?.onDelete('/api/organizations/on123abc').reply(200);

      await store.deleteOrganization('on123abc');

      expect(store.organizations).toEqual([]);
      expect(store.currentOrganization).toBeNull();
    });
  });

  describe('Getters', () => {
    it('computes hasOrganizations correctly', () => {
      expect(store.hasOrganizations).toBe(false);

      store.organizations = [mockOrganization];
      expect(store.hasOrganizations).toBe(true);
    });

    it('finds organization by ID', () => {
      store.organizations = [mockOrganization];

      // getOrganizationById uses internal id (objid), not extid
      const found = store.getOrganizationById('org-123');
      expect(found).toEqual(mockOrganization);

      const notFound = store.getOrganizationById('nonexistent');
      expect(notFound).toBeUndefined();
    });
  });

  describe('Reset functionality', () => {
    it('resets store to initial state', () => {
      store.organizations = [mockOrganization];
      store.currentOrganization = mockOrganization;

      store.$reset();

      expect(store.organizations).toEqual([]);
      expect(store.currentOrganization).toBeNull();
      expect(store._initialized).toBe(false);
    });
  });

  describe('Organization with billing_email', () => {
    it('preserves billing_email in organization data', async () => {
      const orgWithBillingEmail = {
        ...mockOrganizationRaw,
        billing_email: 'billing@example.com',
        contact_email: 'contact@example.com',
      };
      axiosMock?.onGet('/api/organizations/on123abc').reply(200, {
        record: orgWithBillingEmail,
      });

      const org = await store.fetchOrganization('on123abc');

      expect(org.billing_email).toBe('billing@example.com');
      expect(org.contact_email).toBe('contact@example.com');
    });

    it('handles null billing_email gracefully', async () => {
      const orgWithoutBillingEmail = {
        ...mockOrganizationRaw,
        billing_email: null,
        contact_email: 'contact@example.com',
      };
      axiosMock?.onGet('/api/organizations/on123abc').reply(200, {
        record: orgWithoutBillingEmail,
      });

      const org = await store.fetchOrganization('on123abc');

      expect(org.billing_email).toBeNull();
      expect(org.contact_email).toBe('contact@example.com');
    });

    it('handles undefined billing_email gracefully', async () => {
      const orgWithUndefinedBillingEmail = {
        ...mockOrganizationRaw,
        contact_email: 'contact@example.com',
        // billing_email not present in response
      };
      axiosMock?.onGet('/api/organizations/on123abc').reply(200, {
        record: orgWithUndefinedBillingEmail,
      });

      const org = await store.fetchOrganization('on123abc');

      expect(org.billing_email).toBeUndefined();
      expect(org.contact_email).toBe('contact@example.com');
    });
  });

  describe('Organization Invitations', () => {
    // Mock invitation data
    const mockInvitationRaw = {
      id: 'inv-123',
      organization_id: 'org-123',
      email: 'invitee@example.com',
      role: 'member' as const,
      status: 'pending' as const,
      invited_by: 'owner@example.com',
      invited_at: Math.floor(new Date('2024-01-01T00:00:00Z').getTime() / 1000),
      expires_at: Math.floor(new Date('2024-01-08T00:00:00Z').getTime() / 1000),
      resend_count: 0,
    };

    const mockInvitationRaw2 = {
      id: 'inv-456',
      organization_id: 'org-123',
      email: 'another@example.com',
      role: 'admin' as const,
      status: 'pending' as const,
      invited_by: 'owner@example.com',
      invited_at: Math.floor(new Date('2024-01-02T00:00:00Z').getTime() / 1000),
      expires_at: Math.floor(new Date('2024-01-09T00:00:00Z').getTime() / 1000),
      resend_count: 1,
    };

    describe('fetchInvitations', () => {
      it('fetches invitations for an organization successfully', async () => {
        axiosMock?.onGet('/api/organizations/on123abc/invitations').reply(200, {
          records: [mockInvitationRaw, mockInvitationRaw2],
        });

        const invitations = await store.fetchInvitations('on123abc');

        expect(invitations).toHaveLength(2);
        expect(store.invitations).toHaveLength(2);
        expect(invitations[0].email).toBe('invitee@example.com');
        expect(invitations[0].role).toBe('member');
        expect(invitations[1].email).toBe('another@example.com');
        expect(invitations[1].role).toBe('admin');
      });

      it('handles empty invitations response', async () => {
        axiosMock?.onGet('/api/organizations/on123abc/invitations').reply(200, {
          records: [],
        });

        const invitations = await store.fetchInvitations('on123abc');

        expect(invitations).toEqual([]);
        expect(store.invitations).toEqual([]);
      });

      it('validates invitation data with schema', async () => {
        axiosMock?.onGet('/api/organizations/on123abc/invitations').reply(200, {
          records: [mockInvitationRaw],
        });

        const invitations = await store.fetchInvitations('on123abc');

        expect(invitations[0]).toMatchObject({
          id: 'inv-123',
          organization_id: 'org-123',
          email: 'invitee@example.com',
          role: 'member',
          status: 'pending',
          invited_by: 'owner@example.com',
          resend_count: 0,
        });
        expect(invitations[0]).not.toHaveProperty('token');
      });

      it('sets loading state during fetch', async () => {
        let resolveRequest: (value: unknown) => void;
        const requestPromise = new Promise((resolve) => {
          resolveRequest = resolve;
        });

        axiosMock?.onGet('/api/organizations/on123abc/invitations').reply(async () => {
          await requestPromise;
          return [200, { records: [mockInvitationRaw] }];
        });

        const fetchPromise = store.fetchInvitations('on123abc');
        expect(store.loading).toBe(true);

        resolveRequest!(undefined);
        await fetchPromise;

        expect(store.loading).toBe(false);
      });
    });

    describe('createInvitation', () => {
      it('creates an invitation successfully', async () => {
        const payload = {
          email: 'newmember@example.com',
          role: 'member' as const,
        };

        const createdInvitationRaw = {
          ...mockInvitationRaw,
          id: 'inv-new',
          email: 'newmember@example.com',
        };

        axiosMock?.onPost('/api/organizations/on123abc/invitations').reply(200, {
          record: createdInvitationRaw,
        });

        const invitation = await store.createInvitation('on123abc', payload);

        expect(invitation.email).toBe('newmember@example.com');
        expect(invitation.role).toBe('member');
        expect(store.invitations).toContainEqual(
          expect.objectContaining({ email: 'newmember@example.com' })
        );
      });

      it('creates an admin invitation', async () => {
        const payload = {
          email: 'newadmin@example.com',
          role: 'admin' as const,
        };

        const createdInvitationRaw = {
          ...mockInvitationRaw,
          id: 'inv-admin',
          email: 'newadmin@example.com',
          role: 'admin' as const,
        };

        axiosMock?.onPost('/api/organizations/on123abc/invitations').reply(200, {
          record: createdInvitationRaw,
        });

        const invitation = await store.createInvitation('on123abc', payload);

        expect(invitation.email).toBe('newadmin@example.com');
        expect(invitation.role).toBe('admin');
      });

      it('adds created invitation to store invitations array', async () => {
        // Pre-populate with existing invitation
        store.invitations = [
          {
            id: objId('inv-existing'),
            organization_id: extId('org-123'),
            email: 'existing@example.com',
            role: 'member',
            status: 'pending',
            invited_by: objId('owner@example.com'),
            invited_at: Date.now() / 1000,
            expires_at: Date.now() / 1000 + 604800,
            resend_count: 0,
          },
        ];

        const payload = {
          email: 'new@example.com',
          role: 'member' as const,
        };

        axiosMock?.onPost('/api/organizations/on123abc/invitations').reply(200, {
          record: { ...mockInvitationRaw, email: 'new@example.com' },
        });

        await store.createInvitation('on123abc', payload);

        expect(store.invitations).toHaveLength(2);
      });

      it('validates payload before sending', async () => {
        const invalidPayload = {
          email: 'invalid-email',
          role: 'member' as const,
        };

        await expect(store.createInvitation('on123abc', invalidPayload)).rejects.toThrow();
      });

      it('sets loading state during creation', async () => {
        const payload = {
          email: 'test@example.com',
          role: 'member' as const,
        };

        let resolveRequest: (value: unknown) => void;
        const requestPromise = new Promise((resolve) => {
          resolveRequest = resolve;
        });

        axiosMock?.onPost('/api/organizations/on123abc/invitations').reply(async () => {
          await requestPromise;
          return [200, { record: mockInvitationRaw }];
        });

        const createPromise = store.createInvitation('on123abc', payload);
        expect(store.loading).toBe(true);

        resolveRequest!(undefined);
        await createPromise;

        expect(store.loading).toBe(false);
      });
    });

    describe('resendInvitation', () => {
      beforeEach(() => {
        // Pre-populate with invitation
        store.invitations = [
          {
            id: objId('inv-123'),
            organization_id: extId('org-123'),
            email: 'invitee@example.com',
            role: 'member',
            status: 'pending',
            invited_by: objId('owner@example.com'),
            invited_at: Date.now() / 1000,
            expires_at: Date.now() / 1000 + 604800,
            resend_count: 0,
          },
        ];
      });

      it('updates the matching invitation from the resend reply and leaves the list read to Members', async () => {
        const record = { ...mockInvitationRaw, resend_count: 1 };
        axiosMock?.onPost('/api/organizations/org-123/invitations/inv-123/resend').reply(200, { record });

        await store.resendInvitation('org-123', 'inv-123');

        expect(store.invitations[0]).toMatchObject({ resend_count: 1, invited_at: record.invited_at });
        expect(axiosMock?.history.get).toHaveLength(0);
      });

      it('leaves other workspaces alone when a resend completes late', async () => {
        const record = { ...mockInvitationRaw, organization_id: 'other-org', resend_count: 1 };
        axiosMock?.onPost('/api/organizations/other-org/invitations/inv-123/resend').reply(200, { record });
        await store.resendInvitation('other-org', 'inv-123');
        expect(store.invitations[0].resend_count).toBe(0);
      });

      it('sets loading state during resend', async () => {
        let resolveRequest: (value: unknown) => void;
        const requestPromise = new Promise((resolve) => {
          resolveRequest = resolve;
        });

        axiosMock
          ?.onPost('/api/organizations/on123abc/invitations/inv-123/resend')
          .reply(async () => {
            await requestPromise;
            return [200, {}];
          });

        const resendPromise = store.resendInvitation('on123abc', 'inv-123');
        expect(store.loading).toBe(true);

        resolveRequest!(undefined);
        await resendPromise;

        expect(store.loading).toBe(false);
      });
    });

    describe('revokeInvitation', () => {
      beforeEach(() => {
        // Pre-populate with invitations
        store.invitations = [
          {
            id: objId('inv-123'),
            organization_id: extId('org-123'),
            email: 'invitee@example.com',
            role: 'member',
            status: 'pending',
            invited_by: objId('owner@example.com'),
            invited_at: Date.now() / 1000,
            expires_at: Date.now() / 1000 + 604800,
            resend_count: 0,
          },
          {
            id: objId('inv-456'),
            organization_id: extId('org-123'),
            email: 'another@example.com',
            role: 'admin',
            status: 'pending',
            invited_by: objId('owner@example.com'),
            invited_at: Date.now() / 1000,
            expires_at: Date.now() / 1000 + 604800,
            resend_count: 0,
          },
        ];
      });

      it('revokes an invitation successfully', async () => {
        axiosMock
          ?.onDelete('/api/organizations/on123abc/invitations/inv-123')
          .reply(200, {});

        await store.revokeInvitation('on123abc', 'inv-123');

        expect(store.invitations).toHaveLength(1);
        expect(store.invitations[0].id).toBe('inv-456');
      });

      it('removes revoked invitation from store', async () => {
        axiosMock
          ?.onDelete('/api/organizations/on123abc/invitations/inv-123')
          .reply(200, {});

        const initialCount = store.invitations.length;
        await store.revokeInvitation('on123abc', 'inv-123');

        expect(store.invitations).toHaveLength(initialCount - 1);
        expect(store.invitations.find((inv) => inv.id === 'inv-123')).toBeUndefined();
      });

      it('sets loading state during revoke', async () => {
        let resolveRequest: (value: unknown) => void;
        const requestPromise = new Promise((resolve) => {
          resolveRequest = resolve;
        });

        axiosMock
          ?.onDelete('/api/organizations/on123abc/invitations/inv-123')
          .reply(async () => {
            await requestPromise;
            return [200, {}];
          });

        const revokePromise = store.revokeInvitation('on123abc', 'inv-123');
        expect(store.loading).toBe(true);

        resolveRequest!(undefined);
        await revokePromise;

        expect(store.loading).toBe(false);
      });
    });

    describe('Invitation state management', () => {
      it('clears invitations on store reset', () => {
        store.invitations = [
          {
            id: objId('inv-123'),
            organization_id: extId('org-123'),
            email: 'test@example.com',
            role: 'member',
            status: 'pending',
            invited_by: objId('owner@example.com'),
            invited_at: Date.now() / 1000,
            expires_at: Date.now() / 1000 + 604800,
            resend_count: 0,
          },
        ];

        store.$reset();

        expect(store.invitations).toEqual([]);
      });
    });
  });
});

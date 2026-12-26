// src/tests/views/notificationSettings.spec.ts

import { useAccountStore } from '@/shared/stores/accountStore';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { setupTestPinia } from '../setup';

/**
 * Creates a complete account response fixture matching V3 Zod schema.
 * V3 uses JSON-native types (numbers, booleans), not Redis strings.
 */
function createAccountFixture(overrides: { notify_on_reveal?: boolean } = {}) {
  const nowEpoch = Math.floor(Date.now() / 1000); // Unix epoch seconds
  return {
    record: {
      cust: {
        identifier: 'test-cust-id',
        objid: 'cust:test-cust-123',
        extid: 'ext-test-123',
        created: nowEpoch,
        updated: nowEpoch,
        role: 'customer',
        email: 'test@example.com',
        verified: true,
        active: true,
        contributor: false,
        secrets_created: 0,
        secrets_burned: 0,
        secrets_shared: 0,
        emails_sent: 0,
        last_login: null,
        locale: 'en',
        notify_on_reveal: overrides.notify_on_reveal ?? false,
      },
      apitoken: 'test-api-token-123',
    },
  };
}

describe('NotificationSettings', () => {
  let axiosMock: AxiosMockAdapter | null;

  beforeEach(async () => {
    const setup = await setupTestPinia();
    axiosMock = setup.axiosMock;
  });

  afterEach(() => {
    if (axiosMock) axiosMock.reset();
    vi.restoreAllMocks();
  });

  describe('accountStore.updateNotificationPreference', () => {
    it('sends correct payload to update notification preference', async () => {
      // Mock the update endpoint
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: true },
        old_value: false,
      });

      // Mock the account fetch endpoint with complete fixture
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture({ notify_on_reveal: true }));

      const store = useAccountStore();

      await store.updateNotificationPreference('notify_on_reveal', true);

      // Verify the update was called with correct payload
      expect(axiosMock!.history.post).toHaveLength(1);
      expect(axiosMock!.history.post[0].url).toBe('/api/account/update-notification-preference');
      expect(JSON.parse(axiosMock!.history.post[0].data)).toEqual({
        field: 'notify_on_reveal',
        value: true,
      });
    });

    it.each([true, false])(
      'shows the confirmed choice (%s) even if another account read would fail',
      async (saved) => {
        const store = useAccountStore();
        axiosMock!
          .onGet('/api/account')
          .replyOnce(200, createAccountFixture({ notify_on_reveal: !saved }));
        const account = await store.fetch();
        axiosMock!.onGet('/api/account').reply(503);
        axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
          record: { notify_on_reveal: saved },
          old_value: !saved,
        });

        await store.updateNotificationPreference('notify_on_reveal', saved);

        expect(store.account?.cust.notify_on_reveal).toBe(saved);
        expect(store.account).toBe(account);
        expect(axiosMock!.history.get).toHaveLength(1);
      }
    );

    it('uses the returned boolean instead of assuming the requested value was saved', async () => {
      const store = useAccountStore();
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());
      await store.fetch();
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: false },
      });

      await store.updateNotificationPreference('notify_on_reveal', true);

      expect(store.account?.cust.notify_on_reveal).toBe(false);
      expect(axiosMock!.history.get).toHaveLength(1);
    });

    it('refreshes an unconfirmed response instead of interpreting a string as a boolean', async () => {
      const store = useAccountStore();
      axiosMock!
        .onGet('/api/account')
        .replyOnce(200, createAccountFixture({ notify_on_reveal: true }));
      await store.fetch();
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: 'false' },
      });
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());

      await store.updateNotificationPreference('notify_on_reveal', false);

      expect(store.account?.cust.notify_on_reveal).toBe(false);
      expect(axiosMock!.history.get).toHaveLength(2);
    });

    it('can toggle preference from true to false', async () => {
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: false },
        old_value: true,
      });

      axiosMock!
        .onGet('/api/account')
        .reply(200, createAccountFixture({ notify_on_reveal: false }));

      const store = useAccountStore();

      await store.updateNotificationPreference('notify_on_reveal', false);

      expect(JSON.parse(axiosMock!.history.post[0].data)).toEqual({
        field: 'notify_on_reveal',
        value: false,
      });
    });

    it('keeps a confirmed save when an earlier account read finishes late', async () => {
      const store = useAccountStore();
      axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
      await store.fetch();

      let finishRead!: () => void;
      const pendingRead = new Promise<void>((resolve) => {
        finishRead = resolve;
      });
      axiosMock!.onGet('/api/account').replyOnce(async () => {
        await pendingRead;
        return [200, createAccountFixture()];
      });
      const reading = store.fetch();
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: true },
      });
      await store.updateNotificationPreference('notify_on_reveal', true);
      finishRead();
      await reading;
      expect(store.account?.cust.notify_on_reveal).toBe(true);
    });

    it('ignores an older confirmation after returning to Settings and saving again', async () => {
      const store = useAccountStore();
      axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
      await store.fetch();

      let release!: () => void;
      const pending = new Promise<void>((resolve) => {
        release = resolve;
      });
      const endpoint = '/api/account/update-notification-preference';
      axiosMock!.onPost(endpoint).replyOnce(async () => {
        await pending;
        return [200, { record: { notify_on_reveal: true } }];
      });
      const firstSave = store.updateNotificationPreference('notify_on_reveal', true);

      // The server applied the change before we returned, but its reply is still in flight.
      axiosMock!
        .onGet('/api/account')
        .replyOnce(200, createAccountFixture({ notify_on_reveal: true }));
      await store.fetch();
      expect(store.account?.cust.notify_on_reveal).toBe(true);
      axiosMock!.onPost(endpoint).replyOnce(200, { record: { notify_on_reveal: false } });
      await store.updateNotificationPreference('notify_on_reveal', false);
      release();
      await firstSave;

      expect(store.account?.cust.notify_on_reveal).toBe(false);
    });

    it('ignores a confirmation after the account store has been reset', async () => {
      const store = useAccountStore();
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());
      await store.fetch();
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: true },
      });

      const saving = store.updateNotificationPreference('notify_on_reveal', true);
      store.$reset();
      await saving;
      expect(store.account).toBeNull();
      expect(axiosMock!.history.get).toHaveLength(1);
    });

    it('throws error on server failure', async () => {
      axiosMock!.onPost('/api/account/update-notification-preference').reply(500, {
        message: 'Internal Server Error',
      });

      const store = useAccountStore();

      await expect(store.updateNotificationPreference('notify_on_reveal', true)).rejects.toThrow();

      // Verify no fetch was attempted after failed update
      expect(axiosMock!.history.get).toHaveLength(0);
    });

    it('throws error on network failure', async () => {
      axiosMock!.onPost('/api/account/update-notification-preference').networkError();

      const store = useAccountStore();

      await expect(store.updateNotificationPreference('notify_on_reveal', true)).rejects.toThrow();
    });

    it('handles invalid field gracefully', async () => {
      // Server returns 400 for invalid field
      axiosMock!.onPost('/api/account/update-notification-preference').reply(400, {
        message: 'Invalid field',
      });

      const store = useAccountStore();

      await expect(store.updateNotificationPreference('invalid_field', true)).rejects.toThrow();
    });

    it('handles unauthenticated user', async () => {
      // Server returns 401 for unauthenticated user
      axiosMock!.onPost('/api/account/update-notification-preference').reply(401, {
        message: 'Not authenticated',
      });

      const store = useAccountStore();

      await expect(store.updateNotificationPreference('notify_on_reveal', true)).rejects.toThrow();
    });
  });

  describe('notification preference state', () => {
    it('account state reflects notify_on_reveal after fetch', async () => {
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture({ notify_on_reveal: true }));

      const store = useAccountStore();
      await store.fetch();

      expect(store.account?.cust?.notify_on_reveal).toBe(true);
    });

    it('account state defaults notify_on_reveal to false when not present', async () => {
      axiosMock!
        .onGet('/api/account')
        .reply(200, createAccountFixture({ notify_on_reveal: false }));

      const store = useAccountStore();
      await store.fetch();

      // The schema transform should default to false
      expect(store.account?.cust?.notify_on_reveal).toBe(false);
    });
  });
});

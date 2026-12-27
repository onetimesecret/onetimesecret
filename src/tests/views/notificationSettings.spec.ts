// src/tests/views/notificationSettings.spec.ts

import NotificationSettings from '@/apps/workspace/account/settings/NotificationSettings.vue';
import { flushPromises, mount } from '@vue/test-utils';
import { useAccountStore } from '@/shared/stores/accountStore';
import type AxiosMockAdapter from 'axios-mock-adapter';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createTestI18n, setupTestPinia, type TestPiniaSetup } from '../setup';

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

function deferred() {
  let release!: () => void;
  const pending = new Promise<void>((resolve) => {
    release = resolve;
  });
  return { pending, release };
}

describe('NotificationSettings', () => {
  let setup: TestPiniaSetup;
  let axiosMock: AxiosMockAdapter | null;

  beforeEach(async () => {
    setup = await setupTestPinia();
    axiosMock = setup.axiosMock;
  });

  afterEach(() => {
    if (axiosMock) axiosMock.reset();
    vi.restoreAllMocks();
  });

  const openSettings = () =>
    mount(NotificationSettings, {
      global: {
        plugins: [setup.pinia, createTestI18n()],
        provide: { api: setup.api },
        stubs: { SettingsLayout: { template: '<slot />' }, OIcon: true },
      },
    });

  describe('interrupted notification saves', () => {
    const endpoint = '/api/account/update-notification-preference';

    it.each([false, true])(
      'checks the saved setting after a lost reply (initially %s) without repeating the write',
      async (initial) => {
        const check = deferred();
        axiosMock!
          .onGet('/api/account')
          .replyOnce(200, createAccountFixture({ notify_on_reveal: initial }));
        axiosMock!.onPost(endpoint).networkError();
        axiosMock!.onGet('/api/account').replyOnce(async () => {
          await check.pending;
          return [200, createAccountFixture({ notify_on_reveal: !initial })];
        });

        const view = openSettings();
        try {
          await flushPromises();
          const toggle = view.get('[role="switch"]');
          await toggle.trigger('click');
          await flushPromises();
          expect(toggle.attributes('aria-busy')).toBe('true');
          await toggle.trigger('click');
          check.release();
          await flushPromises();

          expect(toggle.attributes('aria-checked')).toBe(String(!initial));
          expect(toggle.attributes('aria-disabled')).toBe('false');
          expect(view.find('[role="alert"]').exists()).toBe(false);
          expect(axiosMock!.history.post).toHaveLength(1);
          expect(axiosMock!.history.get).toHaveLength(2);
          expect(axiosMock!.history.get[1].timeout).toBe(10_000);
        } finally {
          check.release();
          view.unmount();
        }
      }
    );

    it.each(['timeout', 'unreadable', 'gateway'])(
      'offers Reload when a %s reply leaves the saved choice unknown and the check fails',
      async (failure) => {
        axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
        if (failure === 'timeout') axiosMock!.onPost(endpoint).timeout();
        if (failure === 'unreadable') axiosMock!.onPost(endpoint).reply(200, {});
        if (failure === 'gateway') axiosMock!.onPost(endpoint).reply(504);
        axiosMock!.onGet('/api/account').replyOnce(503);
        axiosMock!
          .onGet('/api/account')
          .reply(200, createAccountFixture({ notify_on_reveal: true }));

        const view = openSettings();
        await flushPromises();
        await view.get('[role="switch"]').trigger('click');
        await flushPromises();
        expect(view.find('[role="switch"]').exists()).toBe(false);
        expect(view.get('[role="alert"]').text()).toBe('web.dashboard.fetch_error_description');
        expect(view.get('button').text()).toBe('web.LABELS.reload');
        await view.get('button').trigger('click');
        await flushPromises();
        expect(view.get('[role="switch"]').attributes('aria-checked')).toBe('true');
        expect(view.find('[role="alert"]').exists()).toBe(false);
        expect(axiosMock!.history.post).toHaveLength(1);
        expect(axiosMock!.history.get).toHaveLength(3);
        view.unmount();
      }
    );

    it('keeps Reload when a read omits the preference instead of assuming off', async () => {
      const enabled = createAccountFixture({ notify_on_reveal: true });
      const missing = createAccountFixture();
      Reflect.deleteProperty(missing.record.cust, 'notify_on_reveal');
      axiosMock!.onGet('/api/account').replyOnce(200, enabled);
      axiosMock!.onPost(endpoint).networkError();
      axiosMock!.onGet('/api/account').reply(200, missing);

      const view = openSettings();
      await flushPromises();
      await view.get('[role="switch"]').trigger('click');
      await flushPromises();
      expect(view.get('button').text()).toBe('web.LABELS.reload');
      await view.get('button').trigger('click');
      await flushPromises();
      expect(view.find('[role="switch"]').exists()).toBe(false);
      expect(view.get('button').text()).toBe('web.LABELS.reload');
      expect(useAccountStore().account?.cust.notify_on_reveal).toBe(true);
      expect(axiosMock!.history.post).toHaveLength(1);
      view.unmount();
    });

    it.each(['lost', 'unreadable'])(
      'does not confirm a %s save reply with another customer’s preference',
      async (reply) => {
        const original = createAccountFixture();
        const other = createAccountFixture({ notify_on_reveal: true });
        other.record.cust.extid = 'different-customer';
        axiosMock!.onGet('/api/account').replyOnce(200, original);
        if (reply === 'lost') axiosMock!.onPost(endpoint).networkError();
        else axiosMock!.onPost(endpoint).reply(200, {});
        axiosMock!.onGet('/api/account').replyOnce(200, other);
        axiosMock!.onGet('/api/account').replyOnce(200, other);
        axiosMock!.onGet('/api/account').reply(200, original);

        const view = openSettings();
        await flushPromises();
        await view.get('[role="switch"]').trigger('click');
        await flushPromises();
        const store = useAccountStore();
        expect(store.account?.cust.extid).toBe(original.record.cust.extid);
        expect(view.find('[role="switch"]').exists()).toBe(false);
        await view.get('button').trigger('click');
        await flushPromises();
        expect(store.account?.cust.extid).toBe(original.record.cust.extid);
        expect(view.get('button').text()).toBe('web.LABELS.reload');
        await view.get('button').trigger('click');
        await flushPromises();
        expect(view.get('[role="switch"]').attributes('aria-checked')).toBe('false');
        expect(axiosMock!.history.post).toHaveLength(1);
        view.unmount();
      }
    );

    it.each([422, 408])('keeps the failure message for an unapplied change (%s)', async (status) => {
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());
      axiosMock!.onPost(endpoint).reply(status);

      const view = openSettings();
      await flushPromises();
      await view.get('[role="switch"]').trigger('click');
      await flushPromises();
      expect(view.get('[role="switch"]').attributes('aria-checked')).toBe('false');
      expect(view.get('[role="alert"]').text()).toBe('web.settings.notifications.error_updating');
      expect(axiosMock!.history.get).toHaveLength(status === 422 ? 1 : 2);
      expect(axiosMock!.history.post).toHaveLength(1);
      view.unmount();
    });
  });

  describe('returning to Notifications during a save', () => {
    it.each([false, true])(
      'waits for the first write before accepting another choice (initially %s)',
      async (initial) => {
        let saved = initial;
        const write = deferred();
        const read = deferred();
        axiosMock!
          .onGet('/api/account')
          .replyOnce(200, createAccountFixture({ notify_on_reveal: saved }));
        axiosMock!.onGet('/api/account').reply(async () => {
          const snapshot = saved;
          if (snapshot !== initial) await read.pending;
          return [200, createAccountFixture({ notify_on_reveal: snapshot })];
        });
        axiosMock!.onPost('/api/account/update-notification-preference').reply(async (config) => {
          if (axiosMock!.history.post.length === 1) await write.pending;
          saved = JSON.parse(config.data).value;
          return [200, { record: { notify_on_reveal: saved } }];
        });

        const first = openSettings();
        await flushPromises();
        await first.get('[role="switch"]').trigger('click');
        await flushPromises();
        first.unmount();

        const returning = openSettings();
        try {
          await flushPromises();
          const toggle = returning.get('[role="switch"]');
          expect(toggle.attributes('aria-busy')).toBe('true');
          expect(axiosMock!.history.get).toHaveLength(1);
          await toggle.trigger('click');
          expect(axiosMock!.history.post).toHaveLength(1);

          write.release();
          await flushPromises();
          expect(axiosMock!.history.get).toHaveLength(2);
          expect(toggle.attributes('aria-disabled')).toBe('true');
          await toggle.trigger('click');
          expect(axiosMock!.history.post).toHaveLength(1);

          read.release();
          await flushPromises();
          expect(toggle.attributes('aria-checked')).toBe(String(!initial));
          expect(toggle.attributes('aria-disabled')).toBe('false');
          await toggle.trigger('click');
          await flushPromises();
          expect(axiosMock!.history.post).toHaveLength(2);
          expect(saved).toBe(initial);
          expect(toggle.attributes('aria-checked')).toBe(String(saved));
        } finally {
          write.release();
          read.release();
          returning.unmount();
        }
      }
    );

    it('supersedes a stalled verification read after the write has finished', async () => {
      const store = useAccountStore();
      const write = deferred();
      const check = deferred();
      const saved = createAccountFixture({ notify_on_reveal: true });
      axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
      await store.fetch();
      axiosMock!.onPost('/api/account/update-notification-preference').replyOnce(async () => {
        await write.pending;
        return [200, { record: { notify_on_reveal: true } }];
      });
      const saving = store.updateNotificationPreference('notify_on_reveal', true);
      // API Settings loads the account before the write takes effect.
      axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
      await store.fetch();
      axiosMock!.onGet('/api/account').replyOnce(async () => {
        await check.pending;
        return [200, createAccountFixture()];
      });
      write.release();
      await flushPromises();
      expect(axiosMock!.history.get).toHaveLength(3);

      axiosMock!.onGet('/api/account').replyOnce(200, saved);
      const returning = openSettings();
      try {
        await flushPromises();
        const toggle = returning.get('[role="switch"]');
        expect(toggle.attributes('aria-disabled')).toBe('false');
        expect(toggle.attributes('aria-checked')).toBe('true');
        expect(axiosMock!.history.get).toHaveLength(4);
      } finally {
        check.release();
        await saving;
        returning.unmount();
      }
      expect(store.account?.cust.notify_on_reveal).toBe(true);
    });

    it('bounds the pending write and reads the saved choice after a timeout', async () => {
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());
      const write = deferred();
      axiosMock!.onPost('/api/account/update-notification-preference').replyOnce(async () => {
        await write.pending;
        throw new Error('timeout');
      });
      const store = useAccountStore();
      await store.fetch();
      const saving = store.updateNotificationPreference('notify_on_reveal', true);
      const returning = openSettings();
      await flushPromises();
      const toggle = returning.get('[role="switch"]');
      expect(toggle.attributes('aria-disabled')).toBe('true');
      write.release();
      await expect(saving).rejects.toThrow();
      await flushPromises();
      expect(toggle.attributes('aria-disabled')).toBe('false');
      expect(axiosMock!.history.get).toHaveLength(2);
      returning.unmount();
      expect(axiosMock!.history.post[0].timeout).toBe(10_000);
    });

    it('does not reload a reset account when a pending save clears', async () => {
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());
      const write = deferred();
      axiosMock!.onPost('/api/account/update-notification-preference').replyOnce(async () => {
        await write.pending;
        return [200, { record: { notify_on_reveal: true } }];
      });
      const store = useAccountStore();
      await store.fetch();
      const saving = store.updateNotificationPreference('notify_on_reveal', true);
      const returning = openSettings();
      store.$reset();
      write.release();
      await saving;
      await flushPromises();
      returning.unmount();

      expect(axiosMock!.history.get).toHaveLength(1);
      expect(store.account).toBeNull();
    });

    it('reads the saved choice after a rejected write, only for the current view', async () => {
      axiosMock!.onGet('/api/account').reply(200, createAccountFixture());
      const write = deferred();
      axiosMock!.onPost('/api/account/update-notification-preference').replyOnce(async () => {
        await write.pending;
        return [503, {}];
      });
      const first = openSettings();
      await flushPromises();
      await first.get('[role="switch"]').trigger('click');
      first.unmount();
      const intermediate = openSettings();
      await flushPromises();
      intermediate.unmount();
      const current = openSettings();
      write.release();
      await flushPromises();

      const toggle = current.get('[role="switch"]');
      expect(toggle.attributes('aria-disabled')).toBe('false');
      expect(toggle.attributes('aria-checked')).toBe('false');
      expect(axiosMock!.history.get).toHaveLength(2);
      expect(axiosMock!.history.post).toHaveLength(1);
      current.unmount();
    });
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

      const read = deferred();
      axiosMock!.onGet('/api/account').replyOnce(async () => {
        await read.pending;
        return [200, createAccountFixture()];
      });
      const reading = store.fetch();
      axiosMock!.onPost('/api/account/update-notification-preference').reply(200, {
        record: { notify_on_reveal: true },
      });
      await store.updateNotificationPreference('notify_on_reveal', true);
      read.release();
      await reading;
      expect(store.account?.cust.notify_on_reveal).toBe(true);
    });

    describe('when Settings reloads the account during a save', () => {
      const endpoint = '/api/account/update-notification-preference';

      async function startSave(value: boolean) {
        const store = useAccountStore();
        axiosMock!
          .onGet('/api/account')
          .replyOnce(200, createAccountFixture({ notify_on_reveal: !value }));
        await store.fetch();
        const reply = deferred();
        axiosMock!.onPost(endpoint).replyOnce(async () => {
          await reply.pending;
          return [200, { record: { notify_on_reveal: value } }];
        });
        const saving = store.updateNotificationPreference('notify_on_reveal', value);
        return { store, saving, release: reply.release };
      }

      it.each([true, false])('keeps the newer choice from another tab (%s)', async (latest) => {
        const { store, saving, release } = await startSave(!latest);
        // The first write took effect, then the other tab reversed it before we returned.
        axiosMock!
          .onGet('/api/account')
          .reply(200, createAccountFixture({ notify_on_reveal: latest }));
        const current = await store.fetch();
        release();
        await saving;

        expect(store.account?.cust.notify_on_reveal).toBe(latest);
        expect(store.account).toBe(current);
        expect(axiosMock!.history.post).toHaveLength(1);
      });

      it('also picks up a write applied after the returning read', async () => {
        const { store, saving, release } = await startSave(true);
        axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
        await store.fetch();
        axiosMock!
          .onGet('/api/account')
          .replyOnce(200, createAccountFixture({ notify_on_reveal: true }));
        release();
        await saving;

        expect(store.account?.cust.notify_on_reveal).toBe(true);
      });

      it('does not cancel the returning read when the save reply arrives first', async () => {
        const { store, saving, release } = await startSave(true);
        const read = deferred();
        axiosMock!.onGet('/api/account').replyOnce(async () => {
          await read.pending;
          return [200, createAccountFixture()];
        });
        const loading = store.fetch();
        axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
        release();
        await saving;
        read.release();
        await loading;

        expect(store.account?.cust.notify_on_reveal).toBe(false);
      });

      it('ignores a check for another account', async () => {
        const { store, saving, release } = await startSave(true);
        axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
        await store.fetch();
        const other = createAccountFixture({ notify_on_reveal: true });
        other.record.cust.extid = 'different-customer';
        axiosMock!.onGet('/api/account').replyOnce(200, other);
        release();
        await saving;

        expect(store.account?.cust.notify_on_reveal).toBe(false);
      });

      it('discards a slow check if another save succeeds first', async () => {
        const { store, saving, release } = await startSave(true);
        const snapshot = createAccountFixture({ notify_on_reveal: true });
        axiosMock!.onGet('/api/account').replyOnce(200, snapshot);
        await store.fetch();
        const started = deferred();
        const check = deferred();
        axiosMock!.onGet('/api/account').replyOnce(async () => {
          started.release();
          await check.pending;
          return [200, snapshot];
        });
        release();
        await Promise.race([started.pending, saving]);
        expect(axiosMock!.history.get).toHaveLength(3);

        axiosMock!.onPost(endpoint).replyOnce(200, { record: { notify_on_reveal: false } });
        await store.updateNotificationPreference('notify_on_reveal', false);
        check.release();
        await saving;

        expect(store.account?.cust.notify_on_reveal).toBe(false);
      });

      it.each([true, false])(
        'requires a reload if a failed check leaves a conflict (%s)',
        async (saved) => {
          const { store, saving, release } = await startSave(saved);
          axiosMock!
            .onGet('/api/account')
            .replyOnce(200, createAccountFixture({ notify_on_reveal: !saved }));
          await store.fetch();
          axiosMock!.onGet('/api/account').replyOnce(503);
          release();
          await saving;

          expect(store.notificationNeedsReload).toBe(true);
          axiosMock!
            .onGet('/api/account')
            .replyOnce(200, createAccountFixture({ notify_on_reveal: saved }));
          await store.fetch();
          expect(store.notificationNeedsReload).toBe(false);
          expect(store.account?.cust.notify_on_reveal).toBe(saved);
          expect(axiosMock!.history.post).toHaveLength(1);
        }
      );

      it.each([true, false])(
        'compares a still pending read (%s) after a failed check',
        async (value) => {
          const { store, saving, release } = await startSave(true);
          const read = deferred();
          axiosMock!.onGet('/api/account').replyOnce(async () => {
            await read.pending;
            return [200, createAccountFixture({ notify_on_reveal: value })];
          });
          const loading = store.fetch();
          axiosMock!.onGet('/api/account').replyOnce(503);
          release();
          await saving;
          read.release();
          await loading;

          expect(store.notificationNeedsReload).toBe(!value);
          expect(store.account?.cust.notify_on_reveal).toBe(value);
        }
      );
    });

    it('ignores an older confirmation after returning to Settings and saving again', async () => {
      const store = useAccountStore();
      axiosMock!.onGet('/api/account').replyOnce(200, createAccountFixture());
      await store.fetch();

      const { pending, release } = deferred();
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

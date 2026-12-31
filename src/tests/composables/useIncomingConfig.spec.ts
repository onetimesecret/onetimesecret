// src/tests/composables/useIncomingConfig.spec.ts
//
// Tests for the rewritten useIncomingConfig composable. Single-state
// architecture: formState holds plaintext {email, name} recipients that
// round-trip through the admin /incoming-config endpoint.

import { useIncomingConfig } from '@/shared/composables/useIncomingConfig';
import { createPinia, setActivePinia } from 'pinia';
import { effectScope, nextTick } from 'vue';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  emptyFormState,
  mockEmptyConfigResponse,
  mockMultipleRecipientsConfigResponse,
  mockSingleRecipientConfigResponse,
} from '../fixtures/incomingConfig.fixture';

// ---------------------------------------------------------------------------
// Mock setup
// ---------------------------------------------------------------------------

const mockGetConfig = vi.fn();
const mockPutConfig = vi.fn();
const mockDeleteConfig = vi.fn();
const mockNotificationsShow = vi.fn();
const mockRouterPush = vi.fn();

vi.mock('@/services/incomingConfig.service', () => ({
  IncomingConfigService: {
    getConfigForDomain: (...args: unknown[]) => mockGetConfig(...args),
    putConfigForDomain: (...args: unknown[]) => mockPutConfig(...args),
    deleteConfigForDomain: (...args: unknown[]) => mockDeleteConfig(...args),
  },
}));

vi.mock('@/shared/stores', () => ({
  useNotificationsStore: () => ({
    show: mockNotificationsShow,
  }),
}));

vi.mock('vue-router', () => ({
  useRouter: () => ({
    push: mockRouterPush,
  }),
}));

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string, params?: Record<string, unknown>) => {
      const translations: Record<string, string> = {
        'web.domains.incoming.update_success': 'Recipients updated',
        'web.domains.incoming.delete_success': 'Recipients cleared',
        'web.domains.incoming.max_recipients_reached': `Maximum ${params?.max ?? 20} recipients allowed`,
        'web.domains.incoming.duplicate_recipient': 'This email is already added',
      };
      return translations[key] ?? key;
    },
  }),
}));

// Pass-through async wrapper so we can inspect underlying service calls
// directly. The composable does not need notification/loading orchestration
// in unit tests.
vi.mock('@/shared/composables/useAsyncHandler', () => ({
  useAsyncHandler: ({ onError }: { onError: (error: unknown) => void }) => ({
    wrap: vi.fn(async (fn: () => Promise<unknown>) => {
      try {
        return await fn();
      } catch (error) {
        onError(error);
        return undefined;
      }
    }),
  }),
  createError: vi.fn(),
}));

describe('useIncomingConfig (single-state, plaintext)', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });

  describe('returning to Incoming during a write', () => {
    function delayWrite() {
      let finish!: () => void;
      const pending = new Promise<void>((resolve) => { finish = resolve; });
      return { pending, finish };
    }

    it('loads the saved label on return without delaying a different domain', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const editor = useIncomingConfig('first');
      await editor.initialize();
      const { pending, finish } = delayWrite();
      mockPutConfig.mockImplementationOnce(async () => {
        await pending;
        const record = { ...mockSingleRecipientConfigResponse.record, memo_label: 'Second' };
        mockGetConfig.mockResolvedValue({ record });
        return { record };
      });
      editor.formState.value.memo_label = 'Second';
      const saving = editor.saveConfig();

      const reopened = useIncomingConfig('first');
      const loading = reopened.initialize();
      await useIncomingConfig('other').initialize();
      const reads = mockGetConfig.mock.calls.map(([id]) => id);
      finish();
      await Promise.all([saving, loading]);

      expect(reads).toEqual(['first', 'other']);
      expect(mockGetConfig).toHaveBeenLastCalledWith('first');
      expect(reopened.formState.value.memo_label).toBe('Second');
      expect(reopened.hasUnsavedChanges.value).toBe(false);
    });

    it('fetches again after a rejected recipient change, unless the user left again', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const editor = useIncomingConfig('first');
      await editor.initialize();
      const { pending, finish } = delayWrite();
      mockPutConfig.mockImplementationOnce(async () => {
        await pending;
        throw new Error('Save rejected');
      });
      editor.addRecipient('new@example.test', 'New');
      const saving = editor.saveConfig({ immediate: 'recipients' });

      const page = effectScope();
      const abandoned = page.run(() => useIncomingConfig('first').initialize());
      page.stop();
      const reopened = useIncomingConfig('first');
      const loading = reopened.initialize();
      await nextTick();
      const readsBeforeFailure = mockGetConfig.mock.calls.length;
      finish();
      expect(await saving).toBe(false);
      await Promise.all([abandoned, loading]);

      expect(readsBeforeFailure).toBe(1);
      expect(mockGetConfig).toHaveBeenCalledTimes(2);
      expect(reopened.formState.value.recipients).toEqual(mockSingleRecipientConfigResponse.record.recipients);
    });

    it('stays in the reopened editor when an earlier delete returns 404', async () => {
      mockGetConfig.mockResolvedValueOnce(mockSingleRecipientConfigResponse);
      const page = effectScope();
      const editor = page.run(() => useIncomingConfig('first'))!;
      await editor.initialize();
      const { pending, finish } = delayWrite();
      mockDeleteConfig.mockImplementationOnce(async () => {
        await pending;
        throw Object.assign(new Error('Already deleted'), { code: 404 });
      });
      const deleting = editor.deleteConfig();
      page.stop();

      mockGetConfig.mockResolvedValueOnce(mockEmptyConfigResponse);
      const reopened = useIncomingConfig('first');
      const loading = reopened.initialize();
      finish();
      expect(await deleting).toBe(false);
      await loading;

      expect(mockRouterPush).not.toHaveBeenCalled();
      expect(reopened.savedFormState.value).toEqual(emptyFormState);
    });

    it('still redirects when the current editor loads a missing domain', async () => {
      mockGetConfig.mockRejectedValueOnce({ code: 404 });
      const page = effectScope();
      await page.run(() => useIncomingConfig('missing').initialize());
      expect(mockRouterPush).toHaveBeenCalledWith({ name: 'NotFound' });
      page.stop();
    });

    it('loads empty settings when a pending deletion succeeds', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const editor = useIncomingConfig('first');
      await editor.initialize();
      const { pending, finish } = delayWrite();
      mockDeleteConfig.mockImplementationOnce(async () => {
        await pending;
        mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
        return 'deleted';
      });
      const deleting = editor.deleteConfig();
      const reopened = useIncomingConfig('first');
      const loading = reopened.initialize();
      finish();
      await Promise.all([deleting, loading]);

      expect(reopened.savedFormState.value).toEqual(emptyFormState);
    });
  });

  // -------------------------------------------------------------------------
  // initialize()
  // -------------------------------------------------------------------------

  describe('initialize()', () => {
    it('populates formState from the server response (plaintext recipients)', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(mockGetConfig).toHaveBeenCalledWith('dom_test_123');
      expect(composable.formState.value.enabled).toBe(true);
      expect(composable.formState.value.recipients).toEqual([
        { email: 'security@acme.com', name: 'Security Team' },
        { email: 'support@acme.com', name: 'Support' },
      ]);
    });

    it('snapshots savedFormState so hasUnsavedChanges is false right after load', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.savedFormState.value).toEqual(composable.formState.value);
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('handles the empty/unconfigured state (no IncomingConfig record yet)', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.formState.value).toEqual({
        ...emptyFormState,
      });
      expect(composable.isConfigured.value).toBe(false);
    });

    it('reflects max_recipients from the server response', async () => {
      mockGetConfig.mockResolvedValue({
        record: {
          ...mockEmptyConfigResponse.record,
          max_recipients: 5,
        },
      });

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.maxRecipients.value).toBe(5);
    });

    it('sets isInitialized to true once complete', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      expect(composable.isInitialized.value).toBe(false);
      await composable.initialize();
      expect(composable.isInitialized.value).toBe(true);
    });

    it('decouples formState from the response object (defensive clone)', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      // Mutating the form must not affect the original response array.
      composable.formState.value.recipients.push({ email: 'x@y.com', name: 'X' });
      expect(mockMultipleRecipientsConfigResponse.record.recipients).toHaveLength(2);
    });
  });

  // -------------------------------------------------------------------------
  // addRecipient()
  // -------------------------------------------------------------------------

  describe('addRecipient()', () => {
    it('appends to formState (no service call)', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      const ok = composable.addRecipient('new@example.com', 'New Person');

      expect(ok).toBe(true);
      expect(composable.formState.value.recipients).toEqual([
        { email: 'new@example.com', name: 'New Person' },
      ]);
      expect(mockPutConfig).not.toHaveBeenCalled();
    });

    it('flips hasUnsavedChanges to true after a successful add', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.addRecipient('new@example.com', 'New');
      await nextTick();

      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('rejects a duplicate email (case-insensitive)', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      const ok = composable.addRecipient('SECURITY@acme.com', 'Other');

      expect(ok).toBe(false);
      expect(composable.formState.value.recipients).toHaveLength(1);
      expect(mockNotificationsShow).toHaveBeenCalledWith(
        'This email is already added',
        'warning',
        'top',
      );
    });

    it('rejects when at max capacity', async () => {
      mockGetConfig.mockResolvedValue({
        record: {
          ...mockEmptyConfigResponse.record,
          enabled: true,
          recipients: Array.from({ length: 20 }, (_, i) => ({
            email: `r${i}@example.com`,
            name: `R${i}`,
          })),
          max_recipients: 20,
        },
      });
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      const ok = composable.addRecipient('overflow@example.com', 'Overflow');

      expect(ok).toBe(false);
      expect(composable.formState.value.recipients).toHaveLength(20);
      expect(mockNotificationsShow).toHaveBeenCalledWith(
        'Maximum 20 recipients allowed',
        'warning',
        'top',
      );
    });

    it('defaults the name to the email local-part when not provided', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.addRecipient('nameless@example.com');

      expect(composable.formState.value.recipients[0]).toEqual({
        email: 'nameless@example.com',
        name: 'nameless',
      });
    });

    it('trims whitespace from email and name', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.addRecipient('  spaced@example.com  ', '  Name  ');

      expect(composable.formState.value.recipients[0]).toEqual({
        email: 'spaced@example.com',
        name: 'Name',
      });
    });
  });

  // -------------------------------------------------------------------------
  // removeRecipient()
  // -------------------------------------------------------------------------

  describe('removeRecipient()', () => {
    it('removes by index', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.removeRecipient(0);

      expect(composable.formState.value.recipients).toEqual([
        { email: 'support@acme.com', name: 'Support' },
      ]);
    });

    it('flips hasUnsavedChanges to true', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.removeRecipient(0);
      await nextTick();

      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('is a no-op for an out-of-range index', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.removeRecipient(99);
      composable.removeRecipient(-1);

      expect(composable.formState.value.recipients).toHaveLength(1);
    });
  });

  // -------------------------------------------------------------------------
  // discardChanges()
  // -------------------------------------------------------------------------

  describe('discardChanges()', () => {
    it.each([false, true])('checks the saved status after losing the reply to setting enabled=%s', async (enabled) => {
      const record = { ...mockSingleRecipientConfigResponse.record, enabled };
      mockGetConfig.mockResolvedValueOnce({ record: { ...record, enabled: !enabled } })
        .mockResolvedValue({ record });
      const editor = useIncomingConfig('example');
      await editor.initialize();
      editor.updateEnabled(enabled);
      mockPutConfig.mockRejectedValueOnce(new Error('Reply lost'));
      expect(await editor.saveConfig({ immediate: 'enabled' })).toBe(false);

      await editor.discardChanges();

      expect(mockGetConfig).toHaveBeenCalledTimes(2);
      expect(mockGetConfig).toHaveBeenLastCalledWith('example', { timeout: 10_000 });
      expect(mockPutConfig).toHaveBeenCalledTimes(1);
      expect(editor.formState.value.enabled).toBe(enabled);
      expect(editor.savedFormState.value?.enabled).toBe(enabled);
      expect(editor.hasUnsavedChanges.value).toBe(false);
      expect(editor.error.value).toBeNull();
    });

    it('keeps an unconfirmed pause visible until Discard can check the saved status', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const editor = useIncomingConfig('example');
      await editor.initialize();
      editor.updateEnabled(false);
      mockPutConfig.mockRejectedValueOnce(new Error('Unavailable'));
      await editor.saveConfig({ immediate: 'enabled' });

      mockGetConfig.mockRejectedValue(new Error('Still offline'));
      const check = editor.discardChanges();
      expect(editor.error.value).not.toBeNull();
      await check;
      expect(editor.error.value?.message).toBe('Still offline');
      expect(editor.formState.value.enabled).toBe(false);
      expect(editor.savedFormState.value?.enabled).toBe(true);
      expect(editor.hasUnsavedChanges.value).toBe(true);

      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      await editor.discardChanges();
      expect(editor.formState.value.enabled).toBe(true);
      expect(editor.hasUnsavedChanges.value).toBe(false);
      expect(editor.error.value).toBeNull();
      expect(mockPutConfig).toHaveBeenCalledTimes(1);
    });

    it('restores formState to the last saved snapshot', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.addRecipient('extra@example.com', 'Extra');
      composable.updateEnabled(false);
      expect(composable.hasUnsavedChanges.value).toBe(true);

      composable.discardChanges();

      expect(composable.hasUnsavedChanges.value).toBe(false);
      expect(composable.formState.value).toEqual({
        ...emptyFormState,
        enabled: true,
        recipients: [{ email: 'security@acme.com', name: 'Security Team' }],
      });
    });
  });

  // -------------------------------------------------------------------------
  // saveConfig()
  // -------------------------------------------------------------------------

  describe('saveConfig()', () => {
    it('blocks writes until a successful read establishes the saved configuration', async () => {
      mockGetConfig.mockRejectedValueOnce(new Error('Connection interrupted'));
      const config = useIncomingConfig('example');
      await config.initialize();
      config.updateEnabled(true);
      expect(await config.saveConfig({ immediate: 'enabled' })).toBe(false);
      expect(await config.deleteConfig()).toBe(false);
      expect(mockPutConfig).not.toHaveBeenCalled();
      expect(mockDeleteConfig).not.toHaveBeenCalled();
    });

    it('saves a memo without replacing recipients and adopts normalized settings', async () => {
      const memo = { memo_label: 'Ticket', memo_prompt: 'CASE-246', memo_required: true };
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      mockPutConfig.mockResolvedValue({ record: { ...mockEmptyConfigResponse.record, ...memo } });
      const config = useIncomingConfig('example');
      await config.initialize();
      Object.assign(config.formState.value, memo, { memo_label: ' Ticket ' });
      expect(config.hasUnsavedChanges.value).toBe(true);
      expect(await config.saveConfig()).toBe(true);
      expect(mockPutConfig).toHaveBeenCalledWith('example', { ...memo, memo_label: ' Ticket ' });
      expect(config.formState.value).toMatchObject(memo);
      expect(config.isConfigured.value).toBe(true);
      expect(config.hasUnsavedChanges.value).toBe(false);

      mockGetConfig.mockResolvedValue({ record: { ...mockEmptyConfigResponse.record, ...memo } });
      await config.initialize();
      expect(config.formState.value).toMatchObject(memo);
      config.formState.value.memo_label = '';
      mockPutConfig.mockResolvedValue({ record: { ...mockEmptyConfigResponse.record, ...memo, memo_label: null, revision: 'c'.repeat(64) } });
      await config.saveConfig();
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', { memo_label: '' });
      expect(config.formState.value.memo_label).toBe('');
      mockDeleteConfig.mockResolvedValue('deleted');
      await config.deleteConfig();
      expect(config.formState.value).toEqual(emptyFormState);
      expect(config.isConfigured.value).toBe(false);
    });

    it('undoes a failed recipient add without sending an empty update that disables intake', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const config = useIncomingConfig('example');
      await config.initialize();
      config.addRecipient('rejected@example.com', 'Rejected');
      mockPutConfig.mockRejectedValueOnce(new Error('Invalid address'));
      expect(await config.saveConfig({ immediate: 'recipients' })).toBe(false);
      config.removeRecipient(1);
      mockPutConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      expect(await config.saveConfig({ immediate: 'recipients' })).toBe(true);
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', {
        enabled: true, recipients: mockSingleRecipientConfigResponse.record.recipients,
        revision: mockSingleRecipientConfigResponse.record.revision,
      });
    });

    it('preserves a requested pause after a lost response and a subsequent recipient edit', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const config = useIncomingConfig('example');
      await config.initialize();
      config.updateEnabled(false);
      mockPutConfig.mockRejectedValueOnce(new Error('Connection lost after write'));
      expect(await config.saveConfig({ immediate: 'enabled' })).toBe(false);
      expect(config.hasUnsavedChanges.value).toBe(true);
      config.addRecipient('team@example.com', 'Team');
      mockPutConfig.mockResolvedValue({
        record: { ...mockSingleRecipientConfigResponse.record, enabled: false, recipients: config.formState.value.recipients },
      });
      await config.saveConfig({ immediate: 'recipients' });
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', expect.objectContaining({ enabled: false }));
      expect(config.formState.value.enabled).toBe(false);
    });

    it('can pause intake without retrying a rejected recipient', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const config = useIncomingConfig('example');
      await config.initialize();
      config.addRecipient('rejected@example.com', 'Rejected');
      mockPutConfig.mockRejectedValueOnce(new Error('Invalid address'));
      expect(await config.saveConfig({ immediate: 'recipients' })).toBe(false);
      config.updateEnabled(false);
      mockPutConfig.mockResolvedValue({ record: { ...mockSingleRecipientConfigResponse.record, enabled: false } });
      expect(await config.saveConfig({ immediate: 'enabled' })).toBe(true);
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', { enabled: false });
      expect(config.formState.value.recipients).toHaveLength(2);
      expect(config.hasUnsavedChanges.value).toBe(true);
      config.discardChanges();
      expect(config.formState.value.recipients).toHaveLength(1);
      expect(config.formState.value.enabled).toBe(false);
    });

    it('keeps drafts across recipient edits and pause, then discards only the draft', async () => {
      const saved = { ...mockSingleRecipientConfigResponse.record, memo_label: 'Case' };
      mockGetConfig.mockResolvedValue({ record: saved });
      const config = useIncomingConfig('example');
      await config.initialize();
      const draft = { memo_label: 'Ticket', memo_prompt: 'CASE-246', memo_required: true, max_ttl: 60 };
      Object.assign(config.formState.value, draft);
      config.addRecipient('team@example.com', 'Team');
      const recipients = [...config.formState.value.recipients];
      mockPutConfig.mockResolvedValue({ record: { ...saved, recipients } });
      await config.saveConfig({ immediate: 'recipients' });
      expect(mockPutConfig).toHaveBeenCalledWith('example', { enabled: true, recipients, revision: saved.revision });
      expect(config.formState.value).toMatchObject(draft);

      config.updateEnabled(false);
      mockPutConfig.mockResolvedValue({ record: { ...saved, recipients, enabled: false } });
      await config.saveConfig({ immediate: 'enabled' });
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', { enabled: false });
      expect(config.formState.value).toMatchObject(draft);
      expect(config.hasUnsavedChanges.value).toBe(true);
      mockPutConfig.mockRejectedValueOnce(new Error('500'));
      expect(await config.saveConfig()).toBe(false);
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', draft);
      expect(config.formState.value).toMatchObject(draft);
      config.discardChanges();
      expect(config.formState.value).toEqual({ ...emptyFormState, recipients, memo_label: 'Case' });
    });

    it('persists creation controls and can remove an existing lifetime ceiling', async () => {
      mockGetConfig.mockResolvedValue({
        record: { ...mockSingleRecipientConfigResponse.record, max_ttl: 604800 },
      });
      mockPutConfig.mockResolvedValue({
        record: { ...mockSingleRecipientConfigResponse.record, max_ttl: null, passphrase_required: true },
      });
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();
      expect(composable.formState.value.max_ttl).toBe(604800);
      composable.formState.value.max_ttl = null;
      composable.formState.value.passphrase_required = true;
      expect(composable.hasUnsavedChanges.value).toBe(true);
      await composable.saveConfig();
      expect(mockPutConfig).toHaveBeenCalledWith('dom_test_123', {
        max_ttl: null,
        passphrase_required: true,
      });
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });
  });

  describe('recipient revisions', () => {
    it('keeps a new recipient for review when another editor saved first', async () => {
      const first = mockSingleRecipientConfigResponse.record;
      const latest = mockMultipleRecipientsConfigResponse.record;
      mockGetConfig.mockResolvedValueOnce({ record: first }).mockResolvedValue({ record: latest });
      const editor = useIncomingConfig('example');
      await editor.initialize();
      editor.addRecipient('third@example.com', 'Third');
      mockPutConfig.mockResolvedValueOnce('changed');
      expect(await editor.saveConfig({ immediate: 'recipients' })).toBe(false);
      expect(mockPutConfig).toHaveBeenCalledWith('example', expect.objectContaining({ revision: first.revision }));
      expect(editor.needsReload.value).toBe(true);
      expect(await editor.saveConfig()).toBe(false);
      mockGetConfig.mockRejectedValueOnce(new Error('Offline'));
      await editor.initialize();
      expect(editor.needsReload.value).toBe(true);
      await editor.initialize();
      const recipients = [...latest.recipients, { email: 'third@example.com', name: 'Third' }];
      expect(editor.savedFormState.value?.recipients).toEqual(latest.recipients);
      expect(editor.formState.value.recipients).toEqual(recipients);
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(mockPutConfig).toHaveBeenCalledTimes(1);
      mockPutConfig.mockResolvedValueOnce({ record: { ...latest, recipients } });
      expect(await editor.saveConfig()).toBe(true);
      expect(mockPutConfig).toHaveBeenLastCalledWith('example', {
        enabled: latest.enabled, revision: latest.revision, recipients,
      });
      expect(editor.hasUnsavedChanges.value).toBe(false);
    });

    it('checks for first creation even when no revision was loaded', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const editor = useIncomingConfig('example');
      await editor.initialize();
      editor.addRecipient('first@example.com', 'First');
      mockPutConfig.mockResolvedValueOnce('changed');
      expect(await editor.saveConfig({ immediate: 'recipients' })).toBe(false);
      expect(mockPutConfig).toHaveBeenCalledWith('example', expect.objectContaining({ revision: null }));
      expect(editor.needsReload.value).toBe(true);
    });

    it('does not retry an old proposal under a newer revision returned by a toggle', async () => {
      mockGetConfig.mockResolvedValueOnce(mockSingleRecipientConfigResponse);
      const editor = useIncomingConfig('example');
      await editor.initialize();
      editor.addRecipient('third@example.com', 'Third');
      mockPutConfig.mockRejectedValueOnce(new Error('Offline'));
      await editor.saveConfig({ immediate: 'recipients' });
      editor.updateEnabled(false);
      const latest = {
        ...mockMultipleRecipientsConfigResponse.record, enabled: false,
        recipients: [{ email: 'THIRD@example.com', name: 'Saved elsewhere' }],
      };
      mockPutConfig.mockResolvedValueOnce({ record: latest });
      expect(await editor.saveConfig({ immediate: 'enabled' })).toBe(true);
      expect(await editor.saveConfig()).toBe(false);
      expect(mockPutConfig).toHaveBeenCalledTimes(2);
      mockGetConfig.mockResolvedValueOnce({ record: latest });
      await editor.initialize();
      expect(editor.formState.value.recipients).toEqual(latest.recipients);
      expect(editor.hasUnsavedChanges.value).toBe(false);
    });
  });

  describe('recipient saves', () => {
    it('PUTs the full intended state (enabled + recipients)', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      mockPutConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();
      composable.addRecipient('support@acme.com', 'Support');

      await composable.saveConfig();

      expect(mockPutConfig).toHaveBeenCalledWith('dom_test_123', {
        enabled: true,
        revision: mockSingleRecipientConfigResponse.record.revision,
        recipients: [
          { email: 'security@acme.com', name: 'Security Team' },
          { email: 'support@acme.com', name: 'Support' },
        ],
      });
    });

    it('preserves existing recipients on save (regression for #3095)', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);
      mockPutConfig.mockResolvedValue({
        record: {
          ...mockMultipleRecipientsConfigResponse.record,
          recipients: [
            ...mockMultipleRecipientsConfigResponse.record.recipients,
            { email: 'newcomer@acme.com', name: 'Newcomer' },
          ],
        },
      });

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      // Existing list is still in formState; add one more.
      composable.addRecipient('newcomer@acme.com', 'Newcomer');
      await composable.saveConfig();

      // The PUT body must include ALL three recipients, not just the
      // newly added one. This is the bug #3095 was about.
      const [, payload] = mockPutConfig.mock.calls[0];
      expect(payload.recipients).toHaveLength(3);
      expect(payload.recipients).toEqual(
        expect.arrayContaining([
          { email: 'security@acme.com', name: 'Security Team' },
          { email: 'support@acme.com', name: 'Support' },
          { email: 'newcomer@acme.com', name: 'Newcomer' },
        ]),
      );
    });

    it('updates formState and savedFormState from the server response', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      mockPutConfig.mockResolvedValue(mockSingleRecipientConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();
      composable.addRecipient('security@acme.com', 'Security Team');
      composable.updateEnabled(true);

      const success = await composable.saveConfig();

      expect(success).toBe(true);
      expect(composable.formState.value.recipients).toEqual([
        { email: 'security@acme.com', name: 'Security Team' },
      ]);
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('returns false and leaves state untouched on service failure', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      mockPutConfig.mockRejectedValue(new Error('500'));

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();
      composable.addRecipient('new@acme.com', 'New');

      const success = await composable.saveConfig();

      expect(success).toBe(false);
      // Pending change remains because the wrapped fn rejected.
      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('toggles isSaving around the request', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      mockPutConfig.mockResolvedValue(mockSingleRecipientConfigResponse);

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();
      composable.addRecipient('security@acme.com', 'Security Team');

      expect(composable.isSaving.value).toBe(false);
      const savePromise = composable.saveConfig();
      expect(composable.isSaving.value).toBe(true);
      await savePromise;
      expect(composable.isSaving.value).toBe(false);
    });
  });

  // -------------------------------------------------------------------------
  // deleteConfig()
  // -------------------------------------------------------------------------

  describe('deleteConfig()', () => {
    it('calls DELETE and resets formState to defaults', async () => {
      mockGetConfig.mockResolvedValue(mockMultipleRecipientsConfigResponse);
      mockDeleteConfig.mockResolvedValue('deleted');

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      await composable.deleteConfig();

      expect(mockDeleteConfig).toHaveBeenCalledWith('dom_test_123', mockMultipleRecipientsConfigResponse.record.revision);
      expect(composable.formState.value).toEqual({
        ...emptyFormState,
      });
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('keeps edits after a conflict and uses the reviewed replacement after reload', async () => {
      mockGetConfig.mockResolvedValueOnce(mockMultipleRecipientsConfigResponse)
        .mockRejectedValueOnce(new Error('Offline'))
        .mockResolvedValueOnce(mockSingleRecipientConfigResponse);
      mockDeleteConfig.mockResolvedValueOnce('changed').mockResolvedValueOnce('deleted');
      const editor = useIncomingConfig('test');
      await editor.initialize();
      editor.formState.value.memo_label = 'Local draft';

      expect(await editor.deleteConfig()).toBe(false);
      expect(editor.needsReload.value).toBe(true);
      expect(editor.formState.value.memo_label).toBe('Local draft');
      expect(mockNotificationsShow).not.toHaveBeenCalled();
      await editor.initialize();
      expect(editor.needsReload.value).toBe(true);
      expect(editor.formState.value.memo_label).toBe('Local draft');
      expect(await editor.saveConfig()).toBe(false);
      expect(await editor.deleteConfig()).toBe(false);
      expect(mockDeleteConfig).toHaveBeenCalledTimes(1);
      expect(mockPutConfig).not.toHaveBeenCalled();

      await editor.initialize();
      expect(editor.needsReload.value).toBe(false);
      expect(editor.formState.value.recipients).toEqual(mockSingleRecipientConfigResponse.record.recipients);
      expect(await editor.deleteConfig()).toBe(true);
      expect(mockDeleteConfig).toHaveBeenLastCalledWith('test', mockSingleRecipientConfigResponse.record.revision);
    });

    it('uses the revision from the last successful save', async () => {
      mockGetConfig.mockResolvedValueOnce(mockSingleRecipientConfigResponse);
      mockPutConfig.mockResolvedValueOnce(mockMultipleRecipientsConfigResponse);
      mockDeleteConfig.mockResolvedValueOnce('deleted');
      const editor = useIncomingConfig('test');
      await editor.initialize();
      editor.addRecipient('support@acme.com', 'Support');
      expect(await editor.saveConfig({ immediate: 'recipients' })).toBe(true);
      await editor.deleteConfig();
      expect(mockDeleteConfig).toHaveBeenCalledWith('test', mockMultipleRecipientsConfigResponse.record.revision);
    });

    it('never sends a blind deletion when the revision is missing', async () => {
      mockGetConfig.mockResolvedValueOnce({
        record: { ...mockSingleRecipientConfigResponse.record, revision: undefined },
      });
      const editor = useIncomingConfig('test');
      await editor.initialize();
      expect(await editor.deleteConfig()).toBe(false);
      expect(editor.needsReload.value).toBe(true);
      expect(mockDeleteConfig).not.toHaveBeenCalled();
    });

    it('toggles isDeleting around the request', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      mockDeleteConfig.mockResolvedValue('deleted');

      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.isDeleting.value).toBe(false);
      const promise = composable.deleteConfig();
      expect(composable.isDeleting.value).toBe(true);
      await promise;
      expect(composable.isDeleting.value).toBe(false);
    });
  });

  // -------------------------------------------------------------------------
  // updateEnabled()
  // -------------------------------------------------------------------------

  describe('updateEnabled()', () => {
    it('mutates formState.enabled and flips hasUnsavedChanges', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.updateEnabled(true);
      await nextTick();

      expect(composable.formState.value.enabled).toBe(true);
      expect(composable.hasUnsavedChanges.value).toBe(true);
    });
  });

  // -------------------------------------------------------------------------
  // isConfigured
  // -------------------------------------------------------------------------

  describe('isConfigured', () => {
    it('is false for the unconfigured/empty state', async () => {
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.isConfigured.value).toBe(false);
    });

    it('is true when saved recipients exist', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.isConfigured.value).toBe(true);
    });

    it('is true when only the saved enabled flag is on (no recipients)', async () => {
      // {enabled: true, recipients: []} is a legitimate persisted state:
      // a user toggled enabled and saved, or cleared all recipients
      // without disabling. isConfigured should match the form's canDelete
      // so the delete-all affordance stays visible.
      mockGetConfig.mockResolvedValue({
        record: {
          ...mockEmptyConfigResponse.record,
          enabled: true,
        },
      });
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.isConfigured.value).toBe(true);
    });

    it('tracks the SAVED state, not the in-flight form draft', async () => {
      // Adding a recipient locally must not flip isConfigured — it only
      // turns true once the addition is persisted.
      mockGetConfig.mockResolvedValue(mockEmptyConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      composable.addRecipient('local@example.com', 'Local');

      expect(composable.formState.value.recipients).toHaveLength(1);
      expect(composable.isConfigured.value).toBe(false);
    });
  });

  // -------------------------------------------------------------------------
  // canAddMore
  // -------------------------------------------------------------------------

  describe('canAddMore', () => {
    it('is true when below the limit', async () => {
      mockGetConfig.mockResolvedValue(mockSingleRecipientConfigResponse);
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.canAddMore.value).toBe(true);
    });

    it('is false when at the limit', async () => {
      mockGetConfig.mockResolvedValue({
        record: {
          ...mockEmptyConfigResponse.record,
          recipients: Array.from({ length: 20 }, (_, i) => ({
            email: `r${i}@example.com`,
            name: `R${i}`,
          })),
        },
      });
      const composable = useIncomingConfig('dom_test_123');
      await composable.initialize();

      expect(composable.canAddMore.value).toBe(false);
    });
  });
});

// src/tests/composables/useEmailConfig.spec.ts
//
// Tests for useEmailConfig composable covering:
// 1. initialize(): returns null config on 404, populates formState from config
// 2. saveConfig(): uses PUT when not configured, PATCH when configured
// 3. deleteConfig(): resets to default state
// 4. hasUnsavedChanges: detects field modifications
// 5. discardChanges(): restores saved state
// 6. usesFallbackSender: true when not configured, not verified, or disabled
// 7. reply_to always included in payload (bug fix coverage)
// 8. validateDomain: triggers DNS record verification

import {
  buildDomainEmailDefaults,
  NO_REPLY_LOCAL_PART,
  useEmailConfig as useEmailConfigInSetup,
} from '@/shared/composables/useEmailConfig';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { createPinia, setActivePinia } from 'pinia';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { defineComponent } from 'vue';

import type { CustomDomainEmailConfig } from '@/schemas/shapes/domains/email-config';
// Relative path (not the `@locales` alias): the alias is wired for vitest's
// runtime resolver (vitest.config.ts) but has no matching tsconfig "paths"
// entry, so vue-tsc can't resolve it. Matches the precedent in
// src/tests/i18n/security-messages.spec.ts.
import enWorkspaceDomains from '../../../locales/content/en/workspace-domains.json';

// The composable registers onUnmounted, which needs a component instance;
// called bare it made Vue warn in every test. Run it in a component's setup
// as the app does, and unmount after each test.
enableAutoUnmount(afterEach);

function useEmailConfig(extid: string): ReturnType<typeof useEmailConfigInSetup> {
  let composable!: ReturnType<typeof useEmailConfigInSetup>;
  mount(
    defineComponent({
      setup() {
        composable = useEmailConfigInSetup(extid);
        return () => null;
      },
    })
  );
  return composable;
}

// ─────────────────────────────────────────────────────────────────────────────
// Mock Setup
// ─────────────────────────────────────────────────────────────────────────────

const mockGetEmailConfig = vi.fn();
const mockPutEmailConfig = vi.fn();
const mockPatchEmailConfig = vi.fn();
const mockDeleteEmailConfig = vi.fn();
const mockValidateEmailConfig = vi.fn();
const mockTestEmailConfig = vi.fn();
const mockNotificationsShow = vi.fn();
const mockRouterPush = vi.fn();

vi.mock('@/shared/stores/domainsStore', () => ({
  useDomainsStore: () => ({
    getEmailConfig: mockGetEmailConfig,
    putEmailConfig: mockPutEmailConfig,
    patchEmailConfig: mockPatchEmailConfig,
    deleteEmailConfig: mockDeleteEmailConfig,
    validateEmailConfig: mockValidateEmailConfig,
    testEmailConfig: mockTestEmailConfig,
  }),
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
    // A `minutes` param is rendered into the result so the rounding of a
    // retry_after into minutes is observable.
    t: (key: string, params?: Record<string, unknown>) => {
      if (params && 'minutes' in params) return `${key}|minutes=${params.minutes}`;
      const translations: Record<string, string> = {
        'web.domains.email.update_success': 'Email configuration updated',
        'web.domains.email.delete_success': 'Email configuration removed',
        'web.domains.email.validation_failed': 'Validation failed',
        'web.COMMON.unexpected_error': 'An unexpected error occurred',
      };
      return translations[key] ?? key;
    },
  }),
}));

// Forwards a rejection to the composable's onError, as the real handler does,
// so the composable can read the classified failure (e.g. a 429).
vi.mock('@/shared/composables/useAsyncHandler', () => ({
  useAsyncHandler: (options: { onError?: (error: unknown) => void }) => ({
    wrap: vi.fn(async (fn: () => Promise<unknown>) => {
      try {
        return await fn();
      } catch (error) {
        options.onError?.(error);
        return undefined;
      }
    }),
  }),
  createError: vi.fn(),
}));

// ─────────────────────────────────────────────────────────────────────────────
// Test Fixtures
// ─────────────────────────────────────────────────────────────────────────────

const mockEmailConfigData: CustomDomainEmailConfig = {
  domain_id: 'domain-123',
  provider: 'ses',
  enabled: true,
  from_address: 'noreply@example.com',
  from_name: 'Acme Corp',
  reply_to: 'support@example.com',
  verification_status: 'verified',
  dns_records: [
    { type: 'TXT', name: '_dmarc.example.com', value: 'v=DMARC1; p=none', status: 'verified' },
    { type: 'CNAME', name: 'em._domainkey.example.com', value: 'dkim.example.com', status: 'pending' },
  ],
  last_validated_at: new Date('2025-01-15T10:00:00Z'),
  dns_check_completed_at: new Date('2025-01-15T10:00:00Z'),
  provider_check_completed_at: new Date('2025-01-15T10:00:00Z'),
  provider_domain_id: null,
  created_at: new Date('2025-01-01T00:00:00Z'),
  updated_at: new Date('2025-01-15T10:00:00Z'),
};

const mockPendingConfig: CustomDomainEmailConfig = {
  ...mockEmailConfigData,
  verification_status: 'pending',
  enabled: false,
  dns_check_completed_at: null,
  provider_check_completed_at: null,
};

const mockDisabledConfig: CustomDomainEmailConfig = {
  ...mockEmailConfigData,
  enabled: false,
};

// ─────────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────────

describe('useEmailConfig', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();

    // Default: no existing config (unconfigured)
    mockGetEmailConfig.mockReset().mockResolvedValue(null);
    mockPutEmailConfig.mockReset().mockResolvedValue(mockEmailConfigData);
    mockPatchEmailConfig.mockReset().mockResolvedValue(mockEmailConfigData);
    mockDeleteEmailConfig.mockResolvedValue({ success: true });
    mockValidateEmailConfig.mockResolvedValue({ record: mockEmailConfigData });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // initialize
  // ─────────────────────────────────────────────────────────────────────────

  describe('initialize', () => {
    it('sets emailConfig to null when domain is unconfigured (404)', async () => {
      mockGetEmailConfig.mockResolvedValue(null);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.emailConfig.value).toBeNull();
      expect(composable.isConfigured.value).toBe(false);
      expect(composable.isInitialized.value).toBe(true);
    });

    it('populates formState from existing config', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.emailConfig.value).toEqual(mockEmailConfigData);
      expect(composable.formState.value).toEqual({
        from_name: 'Acme Corp',
        from_address: 'noreply@example.com',
        reply_to: 'support@example.com',
        enabled: true,
      });
      expect(composable.isConfigured.value).toBe(true);
    });

    it('sets default formState when unconfigured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.formState.value).toEqual({
        from_name: '',
        from_address: '',
        reply_to: '',
        enabled: false,
      });
    });

    it('snapshots savedFormState on load', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      // hasUnsavedChanges should be false immediately after load
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('handles null reply_to in config by converting to empty string', async () => {
      const configWithNullReplyTo: CustomDomainEmailConfig = {
        ...mockEmailConfigData,
        reply_to: null,
      };
      mockGetEmailConfig.mockResolvedValue(configWithNullReplyTo);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.formState.value.reply_to).toBe('');
    });

    it('calls domainsStore.getEmailConfig with correct extid', async () => {
      const composable = useEmailConfig('dm-ext-456');
      await composable.initialize();

      expect(mockGetEmailConfig).toHaveBeenCalledWith('dm-ext-456');
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // initialize with sender defaults (no-reply@<domain>)
  // ─────────────────────────────────────────────────────────────────────────

  describe('initialize with sender defaults', () => {
    it('pre-fills formState with no-reply@<domain> defaults when unconfigured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize({
        fromAddress: 'no-reply@acme.example',
        fromName: 'Acme',
      });

      expect(composable.formState.value).toEqual({
        from_name: 'Acme',
        from_address: 'no-reply@acme.example',
        reply_to: '',
        enabled: false,
      });
    });

    it('leaves hasUnsavedChanges false right after pre-fill (toggle drives save-ability)', async () => {
      mockGetEmailConfig.mockResolvedValue(null);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize({
        fromAddress: 'no-reply@acme.example',
        fromName: 'Acme',
      });

      // Defaults are the saved snapshot, so nothing is "unsaved" yet...
      expect(composable.hasUnsavedChanges.value).toBe(false);

      // ...flipping the enabled toggle is the only change the operator must make.
      composable.formState.value = { ...composable.formState.value, enabled: true };
      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('ignores defaults when an existing config is present', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize({
        fromAddress: 'no-reply@acme.example',
        fromName: 'Acme',
      });

      expect(composable.formState.value.from_address).toBe('noreply@example.com');
      expect(composable.formState.value.from_name).toBe('Acme Corp');
    });

    it('trims blank defaults back to empty strings', async () => {
      mockGetEmailConfig.mockResolvedValue(null);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize({ fromAddress: '   ', fromName: '' });

      expect(composable.formState.value.from_address).toBe('');
      expect(composable.formState.value.from_name).toBe('');
    });

    it('restores the no-reply defaults after deleteConfig', async () => {
      // Start configured, then delete: the form should return to the
      // pre-filled defaults (not blank) so re-enabling stays one click away.
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize({
        fromAddress: 'no-reply@acme.example',
        fromName: 'Acme',
      });

      await composable.deleteConfig();

      expect(composable.formState.value).toEqual({
        from_name: 'Acme',
        from_address: 'no-reply@acme.example',
        reply_to: '',
        enabled: false,
      });
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // saveConfig
  // ─────────────────────────────────────────────────────────────────────────

  describe('save confirmation', () => {
    it('compares restored edits and Discard with the sender saved before a lost reply', async () => {
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockResolvedValueOnce(mockDisabledConfig);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.enabled = false;
      await editor.saveConfig();

      expect(editor.usesFallbackSender.value).toBe(true);
      expect(editor.hasUnsavedChanges.value).toBe(false);
      expect(editor.error.value).toBeNull();
      editor.formState.value.enabled = true;
      expect(editor.hasUnsavedChanges.value).toBe(true);
      editor.discardChanges();
      expect(editor.formState.value.enabled).toBe(false);
      expect(mockPatchEmailConfig).toHaveBeenCalledOnce();
    });

    it('keeps edits made during the confirmation read and uses PATCH after a saved PUT', async () => {
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value = {
        from_name: mockEmailConfigData.from_name,
        from_address: mockEmailConfigData.from_address,
        reply_to: mockEmailConfigData.reply_to ?? '',
        enabled: true,
      };
      mockPutEmailConfig.mockRejectedValueOnce({ response: { status: 502 } });
      let finish!: (record: CustomDomainEmailConfig) => void;
      mockGetEmailConfig.mockReturnValueOnce(new Promise((resolve) => { finish = resolve; }));
      const save = editor.saveConfig();
      await flushPromises();
      editor.formState.value.from_address = 'team@example.com';
      expect(editor.isSaving.value).toBe(true);
      finish(mockEmailConfigData);
      await save;

      expect(editor.formState.value.from_address).toBe('team@example.com');
      expect(editor.hasUnsavedChanges.value).toBe(true);
      await editor.saveConfig();
      expect(mockPutEmailConfig).toHaveBeenCalledOnce();
      expect(mockPatchEmailConfig).toHaveBeenCalledWith(
        'dm-ext-123',
        expect.objectContaining({ from_address: 'team@example.com' })
      );
    });

    it('keeps a newer draft when an ordinary save finishes', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      mockPatchEmailConfig.mockResolvedValueOnce(mockDisabledConfig);
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.enabled = false;
      const saving = editor.saveConfig();
      editor.formState.value.enabled = true;
      expect(editor.hasUnsavedChanges.value).toBe(true);
      await saving;

      expect(editor.formState.value.enabled).toBe(true);
      expect(editor.hasUnsavedChanges.value).toBe(true);
      editor.discardChanges();
      expect(editor.formState.value.enabled).toBe(false);
      expect(mockGetEmailConfig).toHaveBeenCalledOnce();
    });

    it.each(['PUT', 'PATCH'])('refreshes untouched fields when one is edited during %s', async (method) => {
      const create = method === 'PUT';
      mockGetEmailConfig.mockResolvedValueOnce(create ? null : mockEmailConfigData);
      const request = create ? mockPutEmailConfig : mockPatchEmailConfig;
      request.mockResolvedValueOnce({ ...mockEmailConfigData, from_name: 'Support' });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value = {
        from_name: ' Support ',
        from_address: ' noreply@example.com ',
        reply_to: 'support@example.com',
        enabled: true,
      };
      const save = editor.saveConfig();
      editor.formState.value.reply_to = 'west@example.com';
      await save;

      expect(request).toHaveBeenCalledOnce();
      expect(editor.formState.value).toEqual({
        from_name: 'Support',
        from_address: 'noreply@example.com',
        reply_to: 'west@example.com',
        enabled: true,
      });
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(mockNotificationsShow).not.toHaveBeenCalled();
      editor.discardChanges();
      expect(editor.formState.value.reply_to).toBe('support@example.com');
      expect(editor.hasUnsavedChanges.value).toBe(false);
    });

    it.each([false, true])('does not confirm a replacement sender after a lost reply (retry %s)', async (retry) => {
      const replacement = {
        ...mockEmailConfigData, from_name: 'Help', from_address: 'other@example.com',
        created_at: new Date('2025-01-02T00:00:00Z'),
      };
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData);
      if (retry) mockGetEmailConfig.mockRejectedValueOnce(new Error('Offline'));
      mockGetEmailConfig.mockResolvedValueOnce(replacement);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Help';
      await editor.saveConfig();
      if (retry) await editor.retrySaveCheck();

      expect(editor.needsSaveCheck.value).toBe(false);
      expect(mockNotificationsShow).toHaveBeenCalledExactlyOnceWith(
        'api.domains.errors.sender_changed', 'error', 'top'
      );
      expect(mockNotificationsShow).not.toHaveBeenCalledWith(expect.anything(), 'success', 'top');
      expect(editor.formState.value.from_name).toBe('Help');
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(mockPatchEmailConfig).toHaveBeenCalledOnce();
    });

    it('confirms a name-only PATCH after a lost reply alongside unrelated edits', async () => {
      const saved = { ...mockDisabledConfig, from_name: 'Help desk', reply_to: 'team@example.com' };
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData).mockResolvedValueOnce(saved);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = ' Help  desk ';
      await editor.saveConfig();

      expect(editor.error.value).toBeNull();
      expect(editor.hasUnsavedChanges.value).toBe(false);
      expect(editor.formState.value).toMatchObject({
        from_name: 'Help desk', reply_to: 'team@example.com', enabled: false,
      });
      expect(mockPatchEmailConfig).toHaveBeenCalledOnce();
    });

    it('takes a newer Reply-To when an uncertain save was not stored', async () => {
      const elsewhere = { ...mockEmailConfigData, reply_to: 'updated@example.com' };
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockResolvedValueOnce(elsewhere);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Support';
      await editor.saveConfig();

      expect(editor.needsSaveCheck.value).toBe(false);
      expect(editor.formState.value.from_name).toBe('Support');
      expect(editor.formState.value.reply_to).toBe('updated@example.com');
      mockPatchEmailConfig.mockResolvedValueOnce({ ...elsewhere, from_name: 'Support' });
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenLastCalledWith(
        'dm-ext-123',
        { from_name: 'Support', expected: { created_at: 1735689600, from_name: 'Acme Corp' } }
      );
    });

    it('keeps a field that was changed back after an uncertain save', async () => {
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockRejectedValueOnce(new Error('Offline'))
        .mockResolvedValueOnce({ ...mockDisabledConfig, reply_to: 'updated@example.com' });
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.enabled = false;
      await editor.saveConfig();
      editor.formState.value.enabled = true;
      await editor.retrySaveCheck();

      expect(editor.needsSaveCheck.value).toBe(false);
      expect(editor.formState.value.enabled).toBe(true);
      expect(editor.formState.value.reply_to).toBe('updated@example.com');
      expect(editor.hasUnsavedChanges.value).toBe(true);
      editor.discardChanges();
      expect(editor.formState.value.enabled).toBe(false);
    });

    it('keeps the draft when an uncertain save finds that the sender was removed', async () => {
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData).mockResolvedValueOnce(null);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Support';
      const draft = { ...editor.formState.value };
      await editor.saveConfig();

      expect(editor.isConfigured.value).toBe(false);
      expect(editor.formState.value).toEqual(draft);
      expect(editor.hasUnsavedChanges.value).toBe(true);
      mockPutEmailConfig.mockResolvedValueOnce({ ...mockEmailConfigData, from_name: 'Support' });
      await editor.saveConfig();
      expect(mockPutEmailConfig).toHaveBeenCalledExactlyOnceWith('dm-ext-123', { ...draft, create_only: true });
    });

    it('keeps the draft pending if confirmation fails and retries just the read', async () => {
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockRejectedValueOnce(new Error('Offline'))
        .mockResolvedValueOnce(mockDisabledConfig);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.enabled = false;
      await editor.saveConfig();
      editor.formState.value.enabled = true;
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(editor.needsSaveCheck.value).toBe(true);
      editor.formState.value.from_name = 'New draft';
      editor.discardChanges();
      await editor.saveConfig();
      await editor.deleteConfig();
      await Promise.all([editor.retrySaveCheck(), editor.retrySaveCheck()]);

      expect(mockGetEmailConfig).toHaveBeenCalledTimes(3);
      expect(mockPatchEmailConfig).toHaveBeenCalledOnce();
      expect(mockDeleteEmailConfig).not.toHaveBeenCalled();
      expect(editor.needsSaveCheck.value).toBe(false);
      expect(editor.formState.value.from_name).toBe('New draft');
      expect(editor.hasUnsavedChanges.value).toBe(true);
      editor.discardChanges();
      expect(editor.formState.value.enabled).toBe(false);
    });

    it('recognizes collapsed spaces in a saved name after a lost reply', async () => {
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockResolvedValueOnce({ ...mockEmailConfigData, from_name: 'Team News' });
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Team  News';
      await editor.saveConfig();

      expect(editor.error.value).toBeNull();
      expect(editor.formState.value.from_name).toBe('Team News');
      expect(editor.hasUnsavedChanges.value).toBe(false);
    });

    it.each([
      { confirmed: true, edited: false, expected: 'Team' },
      { confirmed: true, edited: true, expected: 'Later' },
      { confirmed: false, edited: false, expected: ' Team ' },
    ])('checks the submitted name on retry (confirmed $confirmed, edited $edited)', async ({
      confirmed, edited, expected,
    }) => {
      const saved = { ...mockEmailConfigData, from_name: 'Team' };
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockRejectedValueOnce(new Error('Offline'))
        .mockResolvedValueOnce(confirmed ? saved : mockEmailConfigData);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = ' Team ';
      await editor.saveConfig();
      if (edited) editor.formState.value.from_name = 'Later';
      await editor.retrySaveCheck();

      expect(editor.formState.value.from_name).toBe(expected);
      expect(editor.hasUnsavedChanges.value).toBe(!confirmed || edited);
      expect(mockPatchEmailConfig).toHaveBeenCalledOnce();
    });

    it.each([422, 503])('keeps an unsuccessful draft editable after HTTP %i', async (status) => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const failure = { response: { status }, code: status };
      mockPatchEmailConfig.mockRejectedValueOnce(failure);
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.enabled = false;
      await editor.saveConfig();

      expect(mockGetEmailConfig).toHaveBeenCalledTimes(status === 422 ? 1 : 2);
      expect(editor.error.value).toEqual(failure);
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(editor.formState.value.enabled).toBe(false);
      expect(mockNotificationsShow).not.toHaveBeenCalledWith(expect.anything(), 'success', 'top');
    });
  });

  describe('saveConfig', () => {
    it('keeps the newer Reply-To and disabled state after an older window renames the sender', async () => {
      let stored = { ...mockEmailConfigData, reply_to: 'welcome@example.com' };
      mockGetEmailConfig.mockImplementation(async () => ({ ...stored }));
      mockPatchEmailConfig.mockImplementation(async (_, { expected: _expected, ...changes }) => {
        stored = { ...stored, ...changes };
        return { ...stored };
      });
      const first = useEmailConfig('dm-ext-123');
      const older = useEmailConfig('dm-ext-123');
      await first.initialize();
      await older.initialize();
      first.formState.value.reply_to = 'team@example.com';
      first.formState.value.enabled = false;
      await first.saveConfig();
      older.formState.value.from_name = 'Help desk';
      await older.saveConfig();

      const reopened = useEmailConfig('dm-ext-123');
      await reopened.initialize();
      expect(reopened.formState.value).toMatchObject({
        from_name: 'Help desk', reply_to: 'team@example.com', enabled: false,
      });
      expect(older.formState.value).toEqual(reopened.formState.value);
      expect(older.hasUnsavedChanges.value).toBe(false);
    });

    it('guards the edited fields, including a cleared Reply-To, and keeps the draft on conflict', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.reply_to = '';
      editor.formState.value.enabled = false;
      mockPatchEmailConfig.mockRejectedValueOnce({ response: { status: 422 } });
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenCalledExactlyOnceWith('dm-ext-123', {
        reply_to: '', enabled: false,
        expected: { created_at: 1735689600, reply_to: 'support@example.com', enabled: true },
      });
      expect(editor.formState.value).toMatchObject({ reply_to: '', enabled: false });
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(mockPutEmailConfig).not.toHaveBeenCalled();
    });

    it('asks for creation only when the editor opened without a sender', async () => {
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize({ fromName: 'Help', fromAddress: 'mail@example.com' });
      editor.formState.value.enabled = true;
      mockPutEmailConfig.mockRejectedValueOnce({ response: { status: 422 } });
      await editor.saveConfig();
      expect(mockPutEmailConfig).toHaveBeenCalledExactlyOnceWith('dm-ext-123', {
        ...editor.formState.value, create_only: true,
      });
      expect(editor.hasUnsavedChanges.value).toBe(true);
      expect(mockPatchEmailConfig).not.toHaveBeenCalled();
    });

    it.each(['saveConfig', 'deleteConfig'] as const)(
      'ignores repeated and competing writes while %s is pending',
      async (first) => {
        mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
        const editor = useEmailConfig('dm-ext-123');
        await editor.initialize();
        editor.formState.value.from_name = 'New sender';

        // All three calls arrive before Vue can disable either button.
        await Promise.all([editor[first](), editor.saveConfig(), editor.deleteConfig()]);

        const saving = first === 'saveConfig';
        expect(mockPatchEmailConfig).toHaveBeenCalledTimes(saving ? 1 : 0);
        expect(mockDeleteEmailConfig).toHaveBeenCalledTimes(saving ? 0 : 1);
        expect(mockPutEmailConfig).not.toHaveBeenCalled();
        expect(mockNotificationsShow).toHaveBeenCalledTimes(1);
        expect(editor.isConfigured.value).toBe(saving);
      },
    );

    it('allows another change after a failed removal', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      mockDeleteEmailConfig.mockRejectedValueOnce(new Error('Try again'));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'New sender';

      await editor.deleteConfig();
      expect(editor.formState.value.from_name).toBe('New sender');
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenCalledTimes(1);
    });

    it('uses PUT when domain is not yet configured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      // Fill in form
      composable.formState.value = {
        from_name: 'Test Corp',
        from_address: 'test@example.com',
        reply_to: '',
        enabled: true,
      };

      await composable.saveConfig();

      expect(mockPutEmailConfig).toHaveBeenCalledWith('dm-ext-123', expect.objectContaining({
        from_name: 'Test Corp',
        from_address: 'test@example.com',
        enabled: true,
      }));
      expect(mockPatchEmailConfig).not.toHaveBeenCalled();
    });

    it('uses PATCH when domain is already configured', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      // Modify form
      composable.formState.value = {
        ...composable.formState.value,
        from_name: 'Updated Corp',
      };

      await composable.saveConfig();

      expect(mockPatchEmailConfig).toHaveBeenCalledWith('dm-ext-123', expect.objectContaining({
        from_name: 'Updated Corp',
      }));
      expect(mockPutEmailConfig).not.toHaveBeenCalled();
    });

    it('trims whitespace from text fields', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        from_name: '  Test Corp  ',
        from_address: '  test@example.com  ',
        reply_to: '  reply@example.com  ',
        enabled: true,
      };

      await composable.saveConfig();

      expect(mockPutEmailConfig).toHaveBeenCalledWith('dm-ext-123', expect.objectContaining({
        from_name: 'Test Corp',
        from_address: 'test@example.com',
        reply_to: 'reply@example.com',
      }));
    });

    it('always includes reply_to in PUT payload', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        from_name: 'Test Corp',
        from_address: 'test@example.com',
        reply_to: '',
        enabled: true,
      };

      await composable.saveConfig();

      const putCall = mockPutEmailConfig.mock.calls[0];
      expect(putCall[1]).toHaveProperty('reply_to');
      expect(putCall[1].reply_to).toBe('');
    });

    it('omits unchanged fields and checks the previous name on PATCH', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      // Modify only the from_name
      composable.formState.value = {
        ...composable.formState.value,
        from_name: 'Updated Corp',
      };

      await composable.saveConfig();

      const patchCall = mockPatchEmailConfig.mock.calls[0];
      expect(patchCall[1]).toEqual({
        from_name: 'Updated Corp', expected: { created_at: 1735689600, from_name: 'Acme Corp' },
      });
    });

    it('updates emailConfig and formState after successful save', async () => {
      const updatedConfig: CustomDomainEmailConfig = {
        ...mockEmailConfigData,
        from_name: 'Updated Corp',
      };
      mockGetEmailConfig.mockResolvedValue(null);
      mockPutEmailConfig.mockResolvedValue(updatedConfig);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        from_name: 'Updated Corp',
        from_address: 'test@example.com',
        reply_to: '',
        enabled: true,
      };

      await composable.saveConfig();

      expect(composable.emailConfig.value).toEqual(updatedConfig);
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('shows success notification after save', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        from_name: 'Test',
        from_address: 'test@example.com',
        reply_to: '',
        enabled: true,
      };

      await composable.saveConfig();

      expect(mockNotificationsShow).toHaveBeenCalledWith(
        'Email configuration updated',
        'success',
        'top',
      );
    });

    it('sets isSaving during operation', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      let resolvePut: (value: unknown) => void;
      mockPutEmailConfig.mockImplementation(() => new Promise((resolve) => {
        resolvePut = resolve;
      }));

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        from_name: 'Test',
        from_address: 'test@example.com',
        reply_to: '',
        enabled: true,
      };

      const savePromise = composable.saveConfig();
      expect(composable.isSaving.value).toBe(true);

      resolvePut!(mockEmailConfigData);
      await savePromise;

      expect(composable.isSaving.value).toBe(false);
    });

    it('resets isSaving even when save fails', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      // wrap returns undefined on error, which means result is falsy
      // so no notification is shown, but isSaving should still reset
      mockPutEmailConfig.mockRejectedValue(new Error('Network error'));

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        from_name: 'Test',
        from_address: 'test@example.com',
        reply_to: '',
        enabled: true,
      };

      await composable.saveConfig();

      expect(composable.isSaving.value).toBe(false);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // deleteConfig
  // ─────────────────────────────────────────────────────────────────────────

  describe('deleteConfig', () => {
    it('resets emailConfig to null after deletion', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.isConfigured.value).toBe(true);

      await composable.deleteConfig();

      expect(composable.emailConfig.value).toBeNull();
      expect(composable.isConfigured.value).toBe(false);
    });

    it('resets formState to default after deletion', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      await composable.deleteConfig();

      expect(composable.formState.value).toEqual({
        from_name: '',
        from_address: '',
        reply_to: '',
        enabled: false,
      });
    });

    it('resets savedFormState so hasUnsavedChanges is false', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      await composable.deleteConfig();

      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('calls domainsStore.deleteEmailConfig with correct extid', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-456');
      await composable.initialize();

      await composable.deleteConfig();

      expect(mockDeleteEmailConfig).toHaveBeenCalledWith('dm-ext-456');
    });

    it('shows success notification after deletion', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      await composable.deleteConfig();

      expect(mockNotificationsShow).toHaveBeenCalledWith(
        'Email configuration removed',
        'success',
        'top',
      );
    });

    it('sets isDeleting during operation', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      let resolveDelete: (value: unknown) => void;
      mockDeleteEmailConfig.mockImplementation(() => new Promise((resolve) => {
        resolveDelete = resolve;
      }));

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const deletePromise = composable.deleteConfig();
      expect(composable.isDeleting.value).toBe(true);

      resolveDelete!({ success: true });
      await deletePromise;

      expect(composable.isDeleting.value).toBe(false);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // hasUnsavedChanges
  // ─────────────────────────────────────────────────────────────────────────

  describe('hasUnsavedChanges', () => {
    it('returns false immediately after initialization', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('returns true when from_name is modified', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        ...composable.formState.value,
        from_name: 'Changed Name',
      };

      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('returns true when from_address is modified', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        ...composable.formState.value,
        from_address: 'changed@example.com',
      };

      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('returns true when reply_to is modified', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        ...composable.formState.value,
        reply_to: 'newreply@example.com',
      };

      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('returns true when enabled is toggled', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      composable.formState.value = {
        ...composable.formState.value,
        enabled: false,
      };

      expect(composable.hasUnsavedChanges.value).toBe(true);
    });

    it('returns false when changes are reverted to original values', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      // Modify
      composable.formState.value = {
        ...composable.formState.value,
        from_name: 'Changed',
      };
      expect(composable.hasUnsavedChanges.value).toBe(true);

      // Revert
      composable.formState.value = {
        ...composable.formState.value,
        from_name: 'Acme Corp',
      };
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('returns false before initialization (no savedFormState)', () => {
      const composable = useEmailConfig('dm-ext-123');
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // discardChanges
  // ─────────────────────────────────────────────────────────────────────────

  describe('discardChanges', () => {
    it('restores formState to saved values', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const originalFormState = { ...composable.formState.value };

      // Modify multiple fields
      composable.formState.value = {
        from_name: 'Changed Corp',
        from_address: 'changed@example.com',
        reply_to: 'changed-reply@example.com',
        enabled: false,
      };

      expect(composable.hasUnsavedChanges.value).toBe(true);

      composable.discardChanges();

      expect(composable.formState.value).toEqual(originalFormState);
      expect(composable.hasUnsavedChanges.value).toBe(false);
    });

    it('is a no-op when savedFormState is null (before init)', () => {
      const composable = useEmailConfig('dm-ext-123');

      // Should not throw
      composable.discardChanges();

      // formState should remain at defaults
      expect(composable.formState.value).toEqual({
        from_name: '',
        from_address: '',
        reply_to: '',
        enabled: false,
      });
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // usesFallbackSender
  // ─────────────────────────────────────────────────────────────────────────

  describe('usesFallbackSender', () => {
    it('returns true when domain is not configured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.usesFallbackSender.value).toBe(true);
    });

    it('returns true when domain is configured but not verified', async () => {
      mockGetEmailConfig.mockResolvedValue(mockPendingConfig);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.usesFallbackSender.value).toBe(true);
    });

    it('returns true when domain is configured and verified but disabled', async () => {
      mockGetEmailConfig.mockResolvedValue(mockDisabledConfig);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.usesFallbackSender.value).toBe(true);
    });

    it('returns false when configured, verified, and enabled', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.usesFallbackSender.value).toBe(false);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Computed properties
  // ─────────────────────────────────────────────────────────────────────────

  describe('computed properties', () => {
    it('isVerified returns true when verification_status is verified', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.isVerified.value).toBe(true);
    });

    it('isVerified returns false when verification_status is pending', async () => {
      mockGetEmailConfig.mockResolvedValue(mockPendingConfig);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.isVerified.value).toBe(false);
    });

    it('dnsRecords returns records from config', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.dnsRecords.value).toHaveLength(2);
      expect(composable.dnsRecords.value[0].type).toBe('TXT');
    });

    it('dnsRecords returns empty array when unconfigured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.dnsRecords.value).toEqual([]);
    });

    it('validationStatus defaults to pending when unconfigured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.validationStatus.value).toBe('pending');
    });

    it('lastCheckInconclusive follows the config, and is false without one', async () => {
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();
      expect(composable.lastCheckInconclusive.value).toBe(false);

      mockGetEmailConfig.mockResolvedValue({ ...mockEmailConfigData, last_check_inconclusive: true });
      await composable.initialize();
      expect(composable.lastCheckInconclusive.value).toBe(true);

      // An API that does not send the field
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      await composable.initialize();
      expect(composable.lastCheckInconclusive.value).toBe(false);
    });

    it('lastValidatedAt returns null when unconfigured', async () => {
      mockGetEmailConfig.mockResolvedValue(null);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.lastValidatedAt.value).toBeNull();
    });

    it('lastValidatedAt returns date from config', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      expect(composable.lastValidatedAt.value).toEqual(new Date('2025-01-15T10:00:00Z'));
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // validateDomain
  // ─────────────────────────────────────────────────────────────────────────

  describe('validation during sender edits', () => {
    beforeEach(() => {
      vi.useFakeTimers();
    });

    afterEach(() => {
      vi.useRealTimers();
    });

    // Stop the POST or its first GET while the owner edits the sender.
    async function delayValidation(stage: 'request' | 'poll') {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const sender = useEmailConfig('dm-ext-123');
      await sender.initialize({ fromName: 'Default' });

      let release!: () => void;
      const delayed = new Promise<void>((resolve) => {
        release = resolve;
      });
      if (stage === 'request') {
        mockValidateEmailConfig.mockReturnValueOnce(
          delayed.then(() => ({ record: mockPendingConfig }))
        );
      } else {
        mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
        mockGetEmailConfig.mockReturnValueOnce(delayed.then(() => mockEmailConfigData));
      }
      const check = sender.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      expect(mockGetEmailConfig).toHaveBeenCalledTimes(stage === 'poll' ? 2 : 1);
      return { sender, release, check };
    }

    describe.each(['request', 'poll'] as const)('delayed validation %s', (stage) => {
      it('keeps the saved Reply-To when only the name is edited next', async () => {
        const { sender, release, check } = await delayValidation(stage);
        const reply = 'new@example.com';
        sender.formState.value.reply_to = reply;
        const saved = { ...mockEmailConfigData, reply_to: reply };
        mockPatchEmailConfig.mockResolvedValueOnce(saved);
        mockGetEmailConfig.mockResolvedValueOnce(saved);
        await sender.saveConfig();
        release();
        await vi.advanceTimersByTimeAsync(3000);
        await check;

        expect(mockGetEmailConfig).toHaveBeenCalledTimes(stage === 'poll' ? 3 : 2);
        expect(sender.emailConfig.value?.reply_to).toBe(reply);
        expect(sender.hasUnsavedChanges.value).toBe(false);
        sender.formState.value.from_name = 'New name';
        await sender.saveConfig();
        expect(mockPatchEmailConfig).toHaveBeenLastCalledWith(
          'dm-ext-123',
          { from_name: 'New name', expected: { created_at: 1735689600, from_name: 'Acme Corp' } }
        );
      });

      it('leaves a removed sender unconfigured and stops polling', async () => {
        const { sender, release, check } = await delayValidation(stage);
        await sender.deleteConfig();
        release();
        await vi.advanceTimersByTimeAsync(3000);
        await check;

        expect(sender.isConfigured.value).toBe(false);
        expect(sender.formState.value.from_name).toBe('Default');
        expect(sender.hasUnsavedChanges.value).toBe(false);
        expect(mockGetEmailConfig).toHaveBeenCalledTimes(stage === 'poll' ? 2 : 1);
      });

      it('keeps edits and lets Discard restore the saved sender after verification', async () => {
        const { sender, release, check } = await delayValidation(stage);
        sender.formState.value.reply_to = 'draft@example.com';
        release();
        await vi.advanceTimersByTimeAsync(3000);
        await check;

        expect(sender.isVerified.value).toBe(true);
        expect(sender.formState.value.reply_to).toBe('draft@example.com');
        expect(sender.hasUnsavedChanges.value).toBe(true);
        sender.discardChanges();
        expect(sender.formState.value.reply_to).toBe(mockEmailConfigData.reply_to);
      });
    });

    it('does not accept a competing name hidden behind the draft during validation', async () => {
      const newer = { ...mockEmailConfigData, from_name: 'Other window' };
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData).mockResolvedValue(newer);
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Draft';
      const check = editor.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      await check;
      mockPatchEmailConfig.mockRejectedValueOnce({ response: { status: 422 } });
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenLastCalledWith('dm-ext-123', {
        from_name: 'Draft', expected: { created_at: 1735689600, from_name: 'Acme Corp' },
      });
      expect(editor.formState.value.from_name).toBe('Draft');
      editor.discardChanges();
      expect(editor.formState.value.from_name).toBe('Other window');
      editor.formState.value.from_name = 'Reviewed';
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenLastCalledWith('dm-ext-123', {
        from_name: 'Reviewed', expected: { created_at: 1735689600, from_name: 'Other window' },
      });
    });

    it('checks a field edited during a different save against its visible value', async () => {
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData);
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.enabled = false;
      const finish = deferredSave({ ...mockDisabledConfig, from_name: 'Other window' });
      const pending = editor.saveConfig();
      editor.formState.value.from_name = 'Draft';
      finish();
      await pending;
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenLastCalledWith('dm-ext-123', {
        from_name: 'Draft', expected: { created_at: 1735689600, from_name: 'Acme Corp' },
      });
    });

    it('refreshes untouched fields and the Discard values, and keeps the edited name', async () => {
      const elsewhere = { ...mockEmailConfigData, reply_to: 'updated@example.com' };
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData).mockResolvedValue(elsewhere);
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Support';
      const check = editor.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(editor.formState.value.from_name).toBe('Support');
      expect(editor.formState.value.reply_to).toBe('updated@example.com');
      editor.discardChanges();
      expect(editor.formState.value.from_name).toBe(mockEmailConfigData.from_name);
      expect(editor.formState.value.reply_to).toBe('updated@example.com');
      expect(editor.hasUnsavedChanges.value).toBe(false);
      editor.formState.value.from_name = 'Support';
      mockPatchEmailConfig.mockResolvedValueOnce({ ...elsewhere, from_name: 'Support' });
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenCalledExactlyOnceWith(
        'dm-ext-123',
        { from_name: 'Support', expected: { created_at: 1735689600, from_name: 'Acme Corp' } }
      );
    });

    it('uses the same replacement for Discard and the next name edit after a pending check', async () => {
      const replacement = {
        ...mockEmailConfigData, from_name: 'Replacement', created_at: new Date('2025-01-02T00:00:00Z'),
      };
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockRejectedValueOnce(new Error('Offline'))
        .mockResolvedValue(replacement);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Draft';
      await editor.saveConfig();
      expect(editor.needsSaveCheck.value).toBe(true);
      const check = editor.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      await check;
      await editor.retrySaveCheck();
      expect(editor.formState.value.from_name).toBe('Draft');
      editor.discardChanges();
      expect(editor.formState.value.from_name).toBe('Replacement');
      expect(editor.hasUnsavedChanges.value).toBe(false);
      editor.formState.value.from_name = 'Reviewed';
      await editor.saveConfig();
      expect(mockPatchEmailConfig).toHaveBeenLastCalledWith('dm-ext-123', {
        from_name: 'Reviewed', expected: { created_at: 1735776000, from_name: 'Replacement' },
      });
    });

    it('waits for the save check before a poll refreshes the form', async () => {
      const elsewhere = { ...mockEmailConfigData, reply_to: 'updated@example.com' };
      mockGetEmailConfig
        .mockResolvedValueOnce(mockEmailConfigData)
        .mockRejectedValueOnce(new Error('Offline'))
        .mockResolvedValue(elsewhere);
      mockPatchEmailConfig.mockRejectedValueOnce(new Error('Network error'));
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Support';
      await editor.saveConfig();
      expect(editor.needsSaveCheck.value).toBe(true);
      const check = editor.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(editor.isVerified.value).toBe(true);
      expect(editor.needsSaveCheck.value).toBe(true);
      expect(editor.formState.value.reply_to).toBe(mockEmailConfigData.reply_to);
      await editor.retrySaveCheck();
      expect(editor.needsSaveCheck.value).toBe(false);
      expect(editor.formState.value.from_name).toBe('Support');
      expect(editor.formState.value.reply_to).toBe('updated@example.com');
      editor.discardChanges();
      expect(editor.formState.value.from_name).toBe(mockEmailConfigData.from_name);
      expect(editor.formState.value.reply_to).toBe('updated@example.com');
    });

    it.each([422, 503])('continues validation and keeps the draft after HTTP %i', async (status) => {
      const { sender, release, check } = await delayValidation('poll');
      sender.formState.value.reply_to = 'draft@example.com';
      mockPatchEmailConfig.mockRejectedValueOnce({ response: { status } });
      await sender.saveConfig();
      expect(sender.isValidating.value).toBe(true);

      release();
      // An uncertain save refreshes the sender and supersedes the delayed poll.
      await vi.advanceTimersByTimeAsync(3000);
      await check;
      expect(sender.isVerified.value).toBe(true);
      expect(sender.formState.value.reply_to).toBe('draft@example.com');
      expect(sender.hasUnsavedChanges.value).toBe(true);
    });

    function deferredSave(saved: CustomDomainEmailConfig) {
      let finish!: () => void;
      mockPatchEmailConfig.mockReturnValueOnce(new Promise((resolve) => {
        finish = () => resolve(saved);
      }));
      return finish;
    }

    it.each(['before', 'after'])(
      'checks for a new result when a completed save snapshot arrives %s the validation reply',
      async (order) => {
        mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData);
        const sender = useEmailConfig('dm-ext-123');
        await sender.initialize();
        sender.formState.value.reply_to = 'new@example.com';
        const saved = { ...mockEmailConfigData, reply_to: sender.formState.value.reply_to };
        const patch = deferredSave(saved);
        const save = sender.saveConfig();
        let release!: () => void;
        mockValidateEmailConfig.mockReturnValueOnce(new Promise((resolve) => {
          release = () => resolve({ record: mockPendingConfig });
        }));
        mockGetEmailConfig.mockResolvedValueOnce({ ...saved, verification_status: 'failed' });
        const check = sender.validateDomain();
        if (order === 'before') {
          patch();
          await save;
          release();
        } else {
          release();
          await flushPromises();
          patch();
          await save;
        }
        await vi.advanceTimersByTimeAsync(3000);
        await check;

        expect(sender.validationStatus.value).toBe('failed');
        expect(sender.formState.value.reply_to).toBe(saved.reply_to);
      }
    );

    it.each([false, true])(
      'reports a current validation failure after saving the same address (stable %s)',
      async (stable) => {
        useBootstrapStore().$patch({ cust: { feature_flags: { email_validate_endpoint: stable } } });
        mockGetEmailConfig.mockResolvedValue(mockPendingConfig);
        const sender = useEmailConfig('dm-ext-123');
        await sender.initialize();
        let fail!: () => void;
        mockValidateEmailConfig.mockReturnValueOnce(new Promise((_, reject) => {
          fail = () => reject(new Error('Check failed'));
        }));
        const check = sender.validateDomain();
        sender.formState.value.reply_to = 'new@example.com';
        const saved = { ...mockPendingConfig, reply_to: sender.formState.value.reply_to };
        mockPatchEmailConfig.mockResolvedValueOnce(saved);
        await sender.saveConfig();
        mockGetEmailConfig.mockResolvedValueOnce({ ...mockEmailConfigData, reply_to: saved.reply_to });
        fail();
        await vi.advanceTimersByTimeAsync(3000);
        await check;

        if (stable) {
          expect(sender.error.value?.message).toBe('Check failed');
        } else {
          expect(mockNotificationsShow).toHaveBeenCalledWith('Validation failed', 'error', 'top');
        }
      }
    );

    it('reads the final status again when a pending save outlasts the poll', async () => {
      const { sender, release, check } = await delayValidation('poll');
      sender.formState.value.reply_to = 'new@example.com';
      const saved = { ...mockPendingConfig, reply_to: sender.formState.value.reply_to };
      const patch = deferredSave(saved);
      const save = sender.saveConfig();
      release();
      await flushPromises();
      patch();
      await save;
      mockGetEmailConfig.mockResolvedValueOnce({ ...mockEmailConfigData, reply_to: saved.reply_to });
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(sender.isVerified.value).toBe(true);
      expect(sender.formState.value.reply_to).toBe(saved.reply_to);
    });

    it.each([true, false])(
      'keeps the final check when a save overlaps poll ten (save succeeds %s)',
      async (succeeds) => {
        mockGetEmailConfig.mockResolvedValue(mockPendingConfig);
        mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
        const sender = useEmailConfig('dm-ext-123');
        await sender.initialize();
        const check = sender.validateDomain();
        await vi.advanceTimersByTimeAsync(27_000);

        let finishRead!: () => void;
        mockGetEmailConfig.mockReturnValueOnce(new Promise((resolve) => {
          finishRead = () => resolve(mockEmailConfigData);
        }));
        await vi.advanceTimersByTimeAsync(3000);
        expect(mockGetEmailConfig).toHaveBeenCalledTimes(11);

        sender.formState.value.reply_to = 'new@example.com';
        const saved = { ...mockPendingConfig, reply_to: sender.formState.value.reply_to };
        let finishSave!: () => void;
        mockPatchEmailConfig.mockReturnValueOnce(new Promise((resolve, reject) => {
          finishSave = () => succeeds ? resolve(saved) : reject({ response: { status: 422 } });
        }));
        const save = sender.saveConfig();
        finishRead();
        await flushPromises();
        finishSave();
        await save;
        mockGetEmailConfig.mockResolvedValue({ ...mockEmailConfigData, reply_to: saved.reply_to });
        await vi.advanceTimersByTimeAsync(3000);
        await check;

        expect(sender.isVerified.value).toBe(true);
        expect(sender.formState.value.reply_to).toBe(saved.reply_to);
        expect(sender.hasUnsavedChanges.value).toBe(!succeeds);
        expect(mockGetEmailConfig).toHaveBeenCalledTimes(succeeds ? 12 : 11);
      }
    );

    it('does not let the previous sender finish a new validation', async () => {
      const { sender, release, check } = await delayValidation('poll');
      const updated = { ...mockPendingConfig, from_address: 'different@example.com' };
      sender.formState.value.from_address = updated.from_address;
      mockPatchEmailConfig.mockResolvedValueOnce(updated);
      await sender.saveConfig();
      expect(sender.isValidating.value).toBe(false);

      mockValidateEmailConfig.mockResolvedValueOnce({ record: updated });
      mockGetEmailConfig.mockResolvedValueOnce({
        ...mockEmailConfigData,
        from_address: updated.from_address,
      });
      const next = sender.validateDomain();
      release();
      await check;
      expect(sender.isValidating.value).toBe(true);
      expect(sender.isVerified.value).toBe(false);
      await vi.advanceTimersByTimeAsync(3000);
      await next;
      expect(sender.isVerified.value).toBe(true);
      expect(sender.formState.value.from_address).toBe(updated.from_address);
    });

    it('continues a pending check for the same address with a fresh read after saving', async () => {
      const { sender, release, check } = await delayValidation('poll');
      const reply = 'new@example.com';
      sender.formState.value.reply_to = reply;
      mockPatchEmailConfig.mockResolvedValueOnce({ ...mockPendingConfig, reply_to: reply });
      await sender.saveConfig();
      mockGetEmailConfig.mockResolvedValueOnce({ ...mockEmailConfigData, reply_to: reply });
      release();
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(mockGetEmailConfig).toHaveBeenCalledTimes(3);
      expect(sender.isVerified.value).toBe(true);
      expect(sender.formState.value.reply_to).toBe(reply);
      expect(sender.hasUnsavedChanges.value).toBe(false);
    });
  });

  describe('validateDomain', () => {
    beforeEach(() => {
      vi.useFakeTimers();
    });

    afterEach(() => {
      vi.useRealTimers();
    });

    /** Advance fake timers through all polling iterations. */
    const drainPolling = async () => {
      for (let i = 0; i < 10; i++) {
        vi.advanceTimersByTime(3000);
        await flushPromises();
      }
    };

    it('calls domainsStore.validateEmailConfig with correct extid', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const composable = useEmailConfig('dm-ext-789');
      await composable.initialize();

      const promise = composable.validateDomain();
      await drainPolling();
      await promise;

      expect(mockValidateEmailConfig).toHaveBeenCalledWith('dm-ext-789');
    });

    it('updates emailConfig and formState from validation response', async () => {
      const updatedConfig: CustomDomainEmailConfig = {
        ...mockEmailConfigData,
        verification_status: 'verified',
      };
      mockValidateEmailConfig.mockResolvedValue({ record: updatedConfig });
      mockGetEmailConfig.mockResolvedValue(updatedConfig);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();
      await drainPolling();
      await promise;

      expect(composable.emailConfig.value?.verification_status).toBe('verified');
    });

    it('shows error notification when validation fails', async () => {
      mockValidateEmailConfig.mockRejectedValue(new Error('DNS check failed'));
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();
      await drainPolling();
      await promise;

      expect(mockNotificationsShow).toHaveBeenCalledWith(
        'Validation failed',
        'error',
        'top',
      );
    });

    it('sets isValidating during operation', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      mockValidateEmailConfig.mockResolvedValue({ record: mockEmailConfigData });

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const validatePromise = composable.validateDomain();
      expect(composable.isValidating.value).toBe(true);

      await drainPolling();
      await validatePromise;

      expect(composable.isValidating.value).toBe(false);
    });

    it('resets isValidating even when validation fails', async () => {
      mockValidateEmailConfig.mockRejectedValue(new Error('DNS check failed'));
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();
      await drainPolling();
      await promise;

      expect(composable.isValidating.value).toBe(false);
    });

    it('guards against concurrent calls', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      mockValidateEmailConfig.mockResolvedValue({ record: mockEmailConfigData });

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const p1 = composable.validateDomain();
      composable.validateDomain(); // should be a no-op

      await drainPolling();
      await p1;

      expect(mockValidateEmailConfig).toHaveBeenCalledTimes(1);
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // pollForValidationResult (via validateDomain)
  // ─────────────────────────────────────────────────────────────────────────

  describe('pollForValidationResult (via validateDomain)', () => {
    beforeEach(() => {
      vi.useFakeTimers();
    });

    afterEach(() => {
      vi.useRealTimers();
    });

    it('stops polling when status transitions from pending to verified', async () => {
      mockValidateEmailConfig.mockResolvedValue({ record: mockPendingConfig });
      // initialize returns pending, first poll returns pending, second returns verified
      mockGetEmailConfig
        .mockResolvedValueOnce(mockPendingConfig)  // initialize
        .mockResolvedValueOnce(mockPendingConfig)  // poll 1
        .mockResolvedValueOnce(mockEmailConfigData); // poll 2 (verified)

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();

      // Advance through 2 polls
      await vi.advanceTimersByTimeAsync(3000);
      await vi.advanceTimersByTimeAsync(3000);
      await promise;

      expect(composable.emailConfig.value?.verification_status).toBe('verified');
      // 1 (init) + 2 (polls)
      expect(mockGetEmailConfig).toHaveBeenCalledTimes(3);
    });

    it('stops polling when status transitions from pending to failed', async () => {
      const failedConfig: CustomDomainEmailConfig = {
        ...mockEmailConfigData,
        verification_status: 'failed',
        dns_check_completed_at: new Date('2025-01-15T10:00:00Z'),
        provider_check_completed_at: new Date('2025-01-15T10:00:00Z'),
      };
      mockValidateEmailConfig.mockResolvedValue({ record: mockPendingConfig });
      mockGetEmailConfig
        .mockResolvedValueOnce(mockPendingConfig)  // initialize
        .mockResolvedValueOnce(failedConfig);       // poll 1

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      await promise;

      expect(composable.emailConfig.value?.verification_status).toBe('failed');
    });

    it('stops after maxAttempts if status stays pending', async () => {
      mockValidateEmailConfig.mockResolvedValue({ record: mockPendingConfig });
      mockGetEmailConfig.mockResolvedValue(mockPendingConfig);

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();

      // Drain all 10 polls using advanceTimersByTimeAsync so that
      // setTimeout + awaited promises interleave correctly.
      for (let i = 0; i < 10; i++) {
        await vi.advanceTimersByTimeAsync(3000);
      }
      await promise;

      // 1 (init) + 10 (polls)
      expect(mockGetEmailConfig).toHaveBeenCalledTimes(11);
      expect(composable.emailConfig.value?.verification_status).toBe('pending');
    });

    it('keeps isValidating true during polling and sets false after', async () => {
      mockValidateEmailConfig.mockResolvedValue({ record: mockPendingConfig });
      mockGetEmailConfig
        .mockResolvedValueOnce(mockPendingConfig)    // initialize
        .mockResolvedValueOnce(mockPendingConfig)    // poll 1
        .mockResolvedValueOnce(mockEmailConfigData); // poll 2 (verified)

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();

      // After first poll, still validating
      await vi.advanceTimersByTimeAsync(3000);
      expect(composable.isValidating.value).toBe(true);

      // After second poll (verified), done
      await vi.advanceTimersByTimeAsync(3000);
      await promise;
      expect(composable.isValidating.value).toBe(false);
    });

    it('swallows network errors during polling', async () => {
      mockValidateEmailConfig.mockResolvedValue({ record: mockPendingConfig });
      mockGetEmailConfig
        .mockResolvedValueOnce(mockPendingConfig)    // initialize
        .mockRejectedValueOnce(new Error('Network'))  // poll 1 fails
        .mockResolvedValueOnce(mockEmailConfigData); // poll 2 succeeds

      const composable = useEmailConfig('dm-ext-123');
      await composable.initialize();

      const promise = composable.validateDomain();

      await vi.advanceTimersByTimeAsync(3000);
      await vi.advanceTimersByTimeAsync(3000);
      await promise;

      expect(composable.emailConfig.value?.verification_status).toBe('verified');
    });
  });

  // ─────────────────────────────────────────────────────────────────────────
  // Initial state
  // ─────────────────────────────────────────────────────────────────────────

  describe('sendTestEmail', () => {
    // The API caps test sends per customer (SenderTestEmailRateLimiter) and
    // answers 429 with a LimitExceeded body; the classifier turns that into
    // an ApplicationError with code 429 and the body as details.
    const rateLimited = (retry_after?: number) => ({
      name: 'ApplicationError',
      message: 'Too many test emails. Please try again later.',
      type: 'human',
      severity: 'error',
      code: 429,
      details: { error: 'Too many test emails.', error_type: 'LimitExceeded', retry_after },
    });

    it('reports a 429 as the send limit, with the wait rounded up to minutes', async () => {
      mockTestEmailConfig.mockRejectedValue(rateLimited(1234));
      const composable = useEmailConfig('dm-ext-123');

      await composable.sendTestEmail();

      expect(composable.testResult.value).toBeNull();
      // 1234 s is 20.6 minutes: rounded up, never down to 20.
      expect(composable.testError.value).toBe(
        'web.domains.email.test_email_rate_limited_retry|minutes=21'
      );
      expect(composable.isTesting.value).toBe(false);
    });

    it('never reports a wait of less than one minute', async () => {
      mockTestEmailConfig.mockRejectedValue(rateLimited(5));
      const composable = useEmailConfig('dm-ext-123');

      await composable.sendTestEmail();

      expect(composable.testError.value).toBe(
        'web.domains.email.test_email_rate_limited_retry|minutes=1'
      );
    });

    it('reports a 429 without retry_after as the send limit with no wait', async () => {
      mockTestEmailConfig.mockRejectedValue(rateLimited());
      const composable = useEmailConfig('dm-ext-123');

      await composable.sendTestEmail();

      expect(composable.testError.value).toBe('web.domains.email.test_email_rate_limited');
    });

    it('reports any other failure as a generic send failure', async () => {
      mockTestEmailConfig.mockRejectedValue(new Error('Network error'));
      const composable = useEmailConfig('dm-ext-123');

      await composable.sendTestEmail();

      expect(composable.testError.value).toBe('web.domains.email.test_email_failed');
    });

    // A 404 navigates away in onError without recording the error, so only
    // the reset at the start of the send keeps the earlier 429 from being
    // reported again.
    it("does not read an earlier failure as this send's", async () => {
      mockTestEmailConfig.mockRejectedValueOnce(rateLimited(60));
      mockTestEmailConfig.mockRejectedValueOnce({ name: 'ApplicationError', code: 404, details: {} });
      const composable = useEmailConfig('dm-ext-123');

      await composable.sendTestEmail();
      expect(composable.testError.value).toBe(
        'web.domains.email.test_email_rate_limited_retry|minutes=1'
      );

      await composable.sendTestEmail();
      expect(composable.testError.value).toBe('web.domains.email.test_email_failed');
    });

    it('clears an earlier failure when the next send succeeds', async () => {
      mockTestEmailConfig.mockRejectedValueOnce(rateLimited(60));
      mockTestEmailConfig.mockResolvedValueOnce({ success: true, message: 'Sent', details: {} });
      const composable = useEmailConfig('dm-ext-123');

      await composable.sendTestEmail();
      await composable.sendTestEmail();

      expect(composable.testError.value).toBe('');
      expect(composable.testResult.value?.success).toBe(true);
    });
  });

  describe('initial state', () => {
    it('starts with isLoading false', () => {
      const composable = useEmailConfig('dm-ext-123');
      expect(composable.isLoading.value).toBe(false);
    });

    it('starts with isInitialized false', () => {
      const composable = useEmailConfig('dm-ext-123');
      expect(composable.isInitialized.value).toBe(false);
    });

    it('starts with isSaving false', () => {
      const composable = useEmailConfig('dm-ext-123');
      expect(composable.isSaving.value).toBe(false);
    });

    it('starts with error null', () => {
      const composable = useEmailConfig('dm-ext-123');
      expect(composable.error.value).toBeNull();
    });

    it('starts with emailConfig null', () => {
      const composable = useEmailConfig('dm-ext-123');
      expect(composable.emailConfig.value).toBeNull();
    });
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// buildDomainEmailDefaults — pure default-derivation helper
//
// This is the logic that used to live inline in DomainEmail.vue's `emailDefaults`
// computed (untestable without mounting the whole page). Extracting it makes the
// no-reply@<domain> / display-name rules directly assertable.
// ─────────────────────────────────────────────────────────────────────────────

describe('buildDomainEmailDefaults', () => {
  it('pre-fills no-reply@<domain> and prefers the sender name', () => {
    expect(buildDomainEmailDefaults('acme.example', 'Acme Inc')).toEqual({
      fromAddress: 'no-reply@acme.example',
      fromName: 'Acme Inc',
    });
  });

  it('falls back to the domain as the display name when no sender name is given', () => {
    expect(buildDomainEmailDefaults('acme.example')).toEqual({
      fromAddress: 'no-reply@acme.example',
      fromName: 'acme.example',
    });
  });

  it('falls back to the domain when the sender name is an empty string', () => {
    expect(buildDomainEmailDefaults('acme.example', '').fromName).toBe('acme.example');
  });

  it('treats a whitespace-only sender name as empty and falls back to the domain', () => {
    // Regression: without trimming before the fallback, "   " survives as the
    // from_name and is later trimmed to '' by createDefaultFormState, blanking
    // the pre-filled name even though a domain is present.
    expect(buildDomainEmailDefaults('acme.example', '   ').fromName).toBe('acme.example');
  });

  it('trims surrounding whitespace from a real sender name', () => {
    expect(buildDomainEmailDefaults('acme.example', '  Acme Inc  ').fromName).toBe('Acme Inc');
  });

  it('leaves the address blank when the domain is unknown', () => {
    // No domain → nothing to anchor `no-reply@` to; a bare local part is not a
    // valid sender address, so the form stays (correctly) unsaveable.
    expect(buildDomainEmailDefaults(undefined, 'Acme Inc')).toEqual({
      fromAddress: '',
      fromName: 'Acme Inc',
    });
  });

  it('returns fully blank defaults when neither domain nor name is known', () => {
    expect(buildDomainEmailDefaults()).toEqual({ fromAddress: '', fromName: '' });
  });

  it('caps the display name at 100 characters to match the server-side limit', () => {
    expect(buildDomainEmailDefaults('acme.example', 'x'.repeat(150)).fromName).toBe(
      'x'.repeat(100)
    );
  });

  it('derives the address local part from NO_REPLY_LOCAL_PART', () => {
    expect(buildDomainEmailDefaults('acme.example', 'Acme').fromAddress).toBe(
      `${NO_REPLY_LOCAL_PART}@acme.example`
    );
  });
});

// ─────────────────────────────────────────────────────────────────────────────
// Canonical no-reply local part — single source of truth
//
// "no-reply" is expressed twice: as the pre-filled default (NO_REPLY_LOCAL_PART,
// via buildDomainEmailDefaults) and as the split-input placeholder's i18n text.
// This test binds the two so a change to one without the other fails CI.
// ─────────────────────────────────────────────────────────────────────────────

describe('no-reply canonical local part', () => {
  it('the split-input placeholder i18n text matches NO_REPLY_LOCAL_PART', () => {
    const key = 'web.domains.email.from_address_local_placeholder';
    const entry = (enWorkspaceDomains as Record<string, { text?: string }>)[key];
    // Assert the entry (and its `text` shape) exists first, so a renamed key or
    // changed JSON format fails with a clear message instead of `undefined`.
    expect(entry, `Missing i18n entry "${key}" in en/workspace-domains.json`).toBeDefined();
    expect(entry.text).toBe(NO_REPLY_LOCAL_PART);
  });
});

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
    mockGetEmailConfig.mockResolvedValue(null);
    mockPutEmailConfig.mockResolvedValue(mockEmailConfigData);
    mockPatchEmailConfig.mockResolvedValue(mockEmailConfigData);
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

  describe('saveConfig', () => {
    it.each(['PUT', 'PATCH'])('keeps newer edits after %s until discarded', async (method) => {
      const create = method === 'PUT';
      mockGetEmailConfig.mockResolvedValueOnce(create ? null : mockEmailConfigData);
      const request = create ? mockPutEmailConfig : mockPatchEmailConfig;
      const confirmed = { ...mockEmailConfigData, from_name: 'Support', reply_to: null };
      request.mockResolvedValueOnce(confirmed);
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value = {
        from_name: ' Support ',
        from_address: ' noreply@example.com ',
        reply_to: '',
        enabled: true,
      };

      const save = editor.saveConfig();
      editor.formState.value.from_name = 'Acme Corp';
      editor.formState.value.reply_to = 'west@example.com';
      editor.formState.value.enabled = false;
      await save;

      expect(request).toHaveBeenCalledExactlyOnceWith('dm-ext-123', {
        from_name: 'Support',
        from_address: 'noreply@example.com',
        reply_to: '',
        enabled: true,
      });
      expect(editor.emailConfig.value).toEqual(confirmed);
      expect(editor.formState.value).toEqual({
        from_name: 'Acme Corp',
        from_address: 'noreply@example.com',
        reply_to: 'west@example.com',
        enabled: false,
      });
      expect(editor.hasUnsavedChanges.value).toBe(true);
      editor.discardChanges();
      expect(editor.formState.value).toEqual({
        from_name: 'Support',
        from_address: 'noreply@example.com',
        reply_to: '',
        enabled: true,
      });
      expect(editor.hasUnsavedChanges.value).toBe(false);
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

    it('always includes reply_to in PATCH payload', async () => {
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
      expect(patchCall[1]).toHaveProperty('reply_to');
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

    it('refreshes verification without discarding edits before or during the check', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Support';
      const check = editor.validateDomain();
      editor.formState.value.reply_to = 'team@example.com';
      await flushPromises();

      expect(editor.validationStatus.value).toBe('pending');
      expect(editor.formState.value.from_name).toBe('Support');
      editor.formState.value.from_address = 'west@example.com';
      await vi.advanceTimersByTimeAsync(3000);
      await check;
      expect(editor.isVerified.value).toBe(true);
      expect(editor.formState.value).toEqual({
        from_name: 'Support',
        from_address: 'west@example.com',
        reply_to: 'team@example.com',
        enabled: true,
      });
      expect(editor.hasUnsavedChanges.value).toBe(true);
      editor.discardChanges();
      expect(editor.formState.value.from_name).toBe('Acme Corp');
      expect(editor.hasUnsavedChanges.value).toBe(false);
    });

    it.each(['POST', 'poll'])('ignores a validation %s older than a save', async (step) => {
      let finish!: () => void;
      const gate = new Promise<void>((resolve) => (finish = resolve));
      const saved = { ...mockEmailConfigData, from_name: 'Support' };
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData).mockResolvedValue(saved);
      if (step === 'POST') {
        mockValidateEmailConfig.mockReturnValueOnce(gate.then(() => ({ record: mockPendingConfig })));
      } else {
        mockGetEmailConfig.mockReturnValueOnce(gate.then(() => mockEmailConfigData));
      }
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      const check = editor.validateDomain();
      if (step === 'poll') await vi.advanceTimersByTimeAsync(3000);
      editor.formState.value.from_name = 'Support';
      mockPatchEmailConfig.mockResolvedValueOnce(saved);
      await editor.saveConfig();
      finish();
      await flushPromises();

      expect(editor.emailConfig.value).toEqual(saved);
      expect(editor.formState.value.from_name).toBe('Support');
      expect(editor.hasUnsavedChanges.value).toBe(false);
      await vi.advanceTimersByTimeAsync(3000);
      await check;
      expect(editor.formState.value.from_name).toBe('Support');
    });

    it('refreshes untouched fields and the discard snapshot while keeping the edited name', async () => {
      const elsewhere = { ...mockEmailConfigData, reply_to: 'updated@example.com' };
      mockGetEmailConfig.mockResolvedValueOnce(mockEmailConfigData).mockResolvedValue(elsewhere);
      mockValidateEmailConfig.mockResolvedValueOnce({ record: elsewhere });
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      editor.formState.value.from_name = 'Support';

      const check = editor.validateDomain();
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(editor.formState.value.reply_to).toBe(elsewhere.reply_to);
      expect(editor.formState.value.from_name).toBe('Support');
      editor.discardChanges();
      expect(editor.formState.value.reply_to).toBe(elsewhere.reply_to);
      expect(editor.formState.value.from_name).toBe(elsewhere.from_name);
      expect(editor.hasUnsavedChanges.value).toBe(false);
    });

    it('checks the final status after a delayed save returns a pending record', async () => {
      let finish!: () => void;
      const gate = new Promise<void>((resolve) => (finish = resolve));
      const pending = { ...mockPendingConfig, from_name: 'Support' };
      const verified = { ...mockEmailConfigData, from_name: 'Support' };
      mockGetEmailConfig.mockResolvedValueOnce(mockPendingConfig).mockResolvedValue(verified);
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      mockPatchEmailConfig.mockReturnValueOnce(gate.then(() => pending));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      const check = editor.validateDomain();
      await flushPromises();
      editor.formState.value.from_name = 'Support';
      const save = editor.saveConfig();
      await vi.advanceTimersByTimeAsync(3000);
      finish();
      await save;
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(editor.isVerified.value).toBe(true);
      expect(editor.formState.value.from_name).toBe('Support');
    });

    it.each(['success', 'failure'])('keeps the last poll across save %s', async (outcome) => {
      const succeeded = outcome === 'success';
      let finish!: () => void;
      const gate = new Promise<void>((resolve) => (finish = resolve));
      const pending = { ...mockPendingConfig, from_name: 'Support' };
      const verified = {
        ...mockEmailConfigData,
        from_name: succeeded ? pending.from_name : mockPendingConfig.from_name,
      };
      mockGetEmailConfig.mockResolvedValue(mockPendingConfig);
      mockValidateEmailConfig.mockResolvedValueOnce({ record: mockPendingConfig });
      mockPatchEmailConfig.mockReturnValueOnce(gate.then(() => {
        if (!succeeded) throw new Error('Save failed');
        return pending;
      }));
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      const check = editor.validateDomain();
      await vi.advanceTimersByTimeAsync(27000);
      expect(mockGetEmailConfig).toHaveBeenCalledTimes(10); // Initial load and nine polls.

      editor.formState.value.from_name = 'Support';
      const save = editor.saveConfig();
      mockGetEmailConfig.mockResolvedValue(verified);
      await vi.advanceTimersByTimeAsync(3000);
      finish();
      await save;
      await check;

      expect(editor.isVerified.value).toBe(true);
      expect(editor.formState.value.from_name).toBe('Support');
      expect(editor.hasUnsavedChanges.value).toBe(!succeeded);
      expect(mockGetEmailConfig).toHaveBeenCalledTimes(succeeded ? 12 : 11);
    });

    it('stops polling when the sender is removed during a check', async () => {
      mockGetEmailConfig.mockResolvedValue(mockEmailConfigData);
      const editor = useEmailConfig('dm-ext-123');
      await editor.initialize();
      const check = editor.validateDomain();
      await flushPromises();
      await editor.deleteConfig();
      await vi.advanceTimersByTimeAsync(3000);
      await check;

      expect(mockGetEmailConfig).toHaveBeenCalledTimes(1);
      expect(editor.isConfigured.value).toBe(false);
      expect(editor.isValidating.value).toBe(false);
    });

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

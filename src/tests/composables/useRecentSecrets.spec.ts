// src/tests/composables/useRecentSecrets.spec.ts

import type { ReceiptList } from '@/schemas/shapes/v3/receipt';
import type { MemoSave } from '@/shared/stores/receiptListStore';
import type { LocalReceipt } from '@/types/ui/local-receipt';
import { createTestingPinia } from '@pinia/testing';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { createApp, effectScope, nextTick, ref } from 'vue';

// Mock useAsyncHandler before other mocks since it uses useI18n internally
vi.mock('@/shared/composables/useAsyncHandler', () => ({
  useAsyncHandler: () => ({
    wrap: vi.fn(async <T>(fn: () => Promise<T>) => await fn()),
  }),
}));

// Mock the stores before importing the composable
vi.mock('@/shared/stores/authStore', () => ({
  useAuthStore: vi.fn(() => ({
    isFullyAuthenticated: false,
  })),
}));

vi.mock('@/shared/stores/notificationsStore', () => ({
  useNotificationsStore: vi.fn(() => ({
    show: vi.fn(),
  })),
}));

// Create mock store states that we can control
const mockConcealedMessages = ref<LocalReceipt[]>([]);
const mockWorkspaceMode = ref(false);
const mockHasMessages = ref(false);
const mockIsInitialized = ref(false);
const mockPendingMemos = ref(new Map<string, string>());
const mockMemoSaves = ref(new Map<string, MemoSave>());
const mockFailedMemos = ref(new Map<string, string>());

vi.mock('@/shared/stores/localReceiptStore', () => ({
  useLocalReceiptStore: vi.fn(() => ({
    localReceipts: mockConcealedMessages,
    workspaceMode: mockWorkspaceMode,
    hasReceipts: mockHasMessages,
    isInitialized: mockIsInitialized.value,
    init: vi.fn(() => {
      mockIsInitialized.value = true;
    }),
    clearReceipts: vi.fn(() => {
      mockConcealedMessages.value = [];
      mockHasMessages.value = false;
    }),
    toggleWorkspaceMode: vi.fn(() => {
      mockWorkspaceMode.value = !mockWorkspaceMode.value;
    }),
    refreshReceiptStatuses: vi.fn(),
  })),
}));

const mockApiRecords = ref<ReceiptList[]>([]);
const mockFetchList = vi.fn().mockResolvedValue(undefined);
const mockRefreshOnWorkspaceEntry = vi.fn().mockResolvedValue(undefined);

vi.mock('@/shared/stores/receiptListStore', () => ({
  useReceiptListStore: vi.fn(() => ({
    records: mockApiRecords,
    fetchList: mockFetchList,
    refreshOnWorkspaceEntry: mockRefreshOnWorkspaceEntry,
    $reset: vi.fn(() => {
      mockApiRecords.value = [];
    }),
    pendingMemoFor: (id: string) => mockPendingMemos.value.get(id),
    memoSaveFor: (id: string) => mockMemoSaves.value.get(id),
    failedMemoFor: (id: string) => mockFailedMemos.value.get(id),
  })),
}));

// Import the composable after mocks are set up
import {
  receiptRouteFor,
  useRecentSecrets,
  type RecentSecretRecord,
} from '@/shared/composables/useRecentSecrets';
import { useAuthStore } from '@/shared/stores/authStore';
import { shareLinkFor } from '@/shared/utils/receiptShareLink';

/**
 * Creates a mock LocalReceipt for local (guest) mode testing.
 */
function createMockLocalReceipt(
  overrides: Partial<LocalReceipt> = {}
): LocalReceipt {
  const id = overrides.id ?? `local-${Date.now()}-${Math.random().toString(36).slice(2)}`;
  return {
    id,
    receiptExtid: overrides.receiptExtid ?? `receipt-${id}`,
    receiptShortid: overrides.receiptShortid ?? id.slice(0, 8),
    secretExtid: overrides.secretExtid ?? `secret-${id}`,
    secretShortid: overrides.secretShortid ?? `sec-${id.slice(0, 5)}`,
    shareDomain: overrides.shareDomain ?? null,
    hasPassphrase: overrides.hasPassphrase ?? false,
    ttl: overrides.ttl ?? 3600,
    createdAt: overrides.createdAt ?? Date.now(),
  };
}

/**
 * Creates a mock ReceiptList for API (authenticated) mode testing.
 */
function createMockApiRecord(overrides: Partial<ReceiptList> = {}): ReceiptList {
  const now = new Date();
  return {
    key: overrides.key ?? `api-key-${Date.now()}`,
    shortid: overrides.shortid ?? 'shortid1',
    identifier: overrides.identifier ?? `api-identifier-${Date.now()}`,
    secret_identifier: overrides.secret_identifier ?? `secret-identifier-${Date.now()}`,
    secret_shortid: overrides.secret_shortid ?? 'sec-short',
    state: overrides.state ?? 'new',
    created: overrides.created ?? now,
    updated: overrides.updated ?? now,
    is_previewed: overrides.is_previewed ?? false,
    is_revealed: overrides.is_revealed ?? false,
    is_burned: overrides.is_burned ?? false,
    is_destroyed: overrides.is_destroyed ?? false,
    is_expired: overrides.is_expired ?? false,
    is_orphaned: overrides.is_orphaned ?? false,
    has_passphrase: overrides.has_passphrase ?? false,
    secret_ttl: overrides.secret_ttl ?? 3600,
    share_domain: overrides.share_domain ?? undefined,
    receipt_ttl: overrides.receipt_ttl ?? 0,
    lifespan: overrides.lifespan ?? 0,
    show_recipients: overrides.show_recipients ?? false,
    owner_id: overrides.owner_id ?? 'test-owner',
  } as ReceiptList;
}

describe('useRecentSecrets', () => {
  const site = { site_host: 'site.example', site_ssl: true, domains_enabled: true };

  beforeEach(() => {
    // Reset mock states
    mockConcealedMessages.value = [];
    mockWorkspaceMode.value = false;
    mockHasMessages.value = false;
    mockIsInitialized.value = false;
    mockApiRecords.value = [];
    mockPendingMemos.value.clear();
    mockMemoSaves.value.clear();
    mockFailedMemos.value.clear();

    // Default to unauthenticated
    vi.mocked(useAuthStore).mockReturnValue({
      isFullyAuthenticated: false,
    } as any);

    const app = createApp({});
    const pinia = createTestingPinia({ stubActions: false });
    app.use(pinia);
  });

  afterEach(() => {
    vi.clearAllMocks();
  });

  describe('workspace entry', () => {
    it('waits for the forced entry read and keeps ordinary fetch independent', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);
      let release!: () => void;
      mockRefreshOnWorkspaceEntry.mockReturnValueOnce(
        new Promise<void>((resolve) => {
          release = resolve;
        })
      );
      const { fetch, fetchOnWorkspaceEntry } = useRecentSecrets();

      let entrySettled = false;
      const entry = fetchOnWorkspaceEntry().then(() => {
        entrySettled = true;
      });

      expect(mockRefreshOnWorkspaceEntry).toHaveBeenCalledExactlyOnceWith(true);
      expect(mockFetchList).not.toHaveBeenCalled();

      await fetch();
      expect(mockFetchList).toHaveBeenCalledExactlyOnceWith({});
      expect(entrySettled).toBe(false);
      release();
      await entry;
    });

    it('checks cached memos until the shared entry read replaces the list', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);
      mockApiRecords.value = [createMockApiRecord()];
      const { records, fetchOnWorkspaceEntry } = useRecentSecrets();
      const entry = fetchOnWorkspaceEntry();
      expect(records.value[0].memoRefresh).toBe('pending');
      await entry;
      expect(records.value[0].memoRefresh).toBe('failed');

      mockRefreshOnWorkspaceEntry.mockImplementationOnce(async () => {
        mockApiRecords.value = [...mockApiRecords.value];
      });
      await fetchOnWorkspaceEntry();
      expect(records.value[0].memoRefresh).toBeUndefined();
    });

    it('initializes the local source for guests without a receipt-list request', async () => {
      const { fetchOnWorkspaceEntry } = useRecentSecrets();

      await fetchOnWorkspaceEntry();

      expect(mockIsInitialized.value).toBe(true);
      expect(mockRefreshOnWorkspaceEntry).not.toHaveBeenCalled();
      expect(mockFetchList).not.toHaveBeenCalled();
    });
  });

  describe('transformLocalRecord', () => {
    it('correctly transforms LocalReceipt to RecentSecretRecord', async () => {
      const now = Date.now();
      const localMessage = createMockLocalReceipt({
        id: 'local-123',
        receiptExtid: 'receipt-extid-abc',
        receiptShortid: 'rcpt1234',
        secretExtid: 'secret-extid-xyz',
        secretShortid: 'sec12345',
        shareDomain: 'custom.example.com',
        hasPassphrase: true,
        ttl: 7200,
        createdAt: now,
      });

      mockConcealedMessages.value = [localMessage];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      const record = records.value[0];

      expect(record).toBeDefined();
      expect(record.id).toBe('local-123');
      expect(record.extid).toBe('receipt-extid-abc');
      expect(record.shortid).toBe('sec12345'); // Uses secretShortid for display, not receiptShortid
      expect(record.secretExtid).toBe('secret-extid-xyz');
      expect(record.hasPassphrase).toBe(true);
      expect(record.ttl).toBe(7200);
      expect(record.shareDomain).toBe('custom.example.com');
      expect(record.createdAt).toBeInstanceOf(Date);
      expect(record.source).toBe('local');
    });

    it('handles null shareDomain correctly', async () => {
      const localMessage = createMockLocalReceipt({
        id: 'null-domain-test',
        shareDomain: null,
      });

      mockConcealedMessages.value = [localMessage];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value[0].shareDomain).toBeUndefined();
    });

    it('local records default to isPreviewed=false, isRevealed=false, isBurned=false', async () => {
      mockConcealedMessages.value = [createMockLocalReceipt()];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      const record = records.value[0];
      expect(record.isPreviewed).toBe(false);
      expect(record.isRevealed).toBe(false);
      expect(record.isBurned).toBe(false);
    });

    it('preserves original LocalReceipt in originalRecord field', async () => {
      const localMessage = createMockLocalReceipt({ id: 'original-test' });
      mockConcealedMessages.value = [localMessage];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      // Use toStrictEqual since the object is deeply copied via computed
      expect(records.value[0].originalRecord).toStrictEqual(localMessage);
    });

    // RISK-2026-08-14-M10: sessionStorage keeps no secret identifier.
    it('leaves secretExtid undefined for a record restored from sessionStorage', async () => {
      const { secretExtid: _dropped, ...restored } = createMockLocalReceipt({ id: 'restored' });
      mockConcealedMessages.value = [restored];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value[0].extid).toBe('receipt-restored');
      expect(records.value[0].secretExtid).toBeUndefined();
    });
  });

  describe('shareLinkFor (M10)', () => {
    it('builds the share link on the share domain', () => {
      expect(
        shareLinkFor({ secretExtid: 'abc123', shareDomain: 'secrets.example.com' }, site)
      ).toBe('https://secrets.example.com/secret/abc123');
    });

    it('falls back to the site host without a share domain', () => {
      expect(shareLinkFor({ secretExtid: 'abc123', shareDomain: undefined }, site)).toBe(
        'https://site.example/secret/abc123'
      );
    });

    it.each([
      ['localhost:3000', undefined, 'http://localhost:3000'],
      ['127.0.0.1:7143', '', 'http://127.0.0.1:7143'],
      ['[::1]:3000', null, 'http://[::1]:3000'],
      ['localhost:3000', 'links.example', 'https://links.example'],
      ['localhost.example', undefined, 'https://localhost.example'],
    ] as const)('limits HTTP to the local site (%s, %s)', (host, shareDomain, origin) => {
      const config = { ...site, site_host: host, site_ssl: false };
      expect(shareLinkFor({ secretExtid: 'abc123', shareDomain }, config)).toBe(
        `${origin}/secret/abc123`
      );
    });

    it('keeps HTTPS on a loopback site with SSL enabled', () => {
      const config = { ...site, site_host: 'localhost:3000', site_ssl: true };
      expect(shareLinkFor({ secretExtid: 'abc123' }, config)).toBe(
        'https://localhost:3000/secret/abc123'
      );
    });

    it('keeps HTTPS on a different loopback share host even when site SSL is off', () => {
      const config = { ...site, site_host: 'localhost:3000', site_ssl: false };
      const record = { secretExtid: 'abc123', shareDomain: '127.0.0.1:7143' };
      expect(shareLinkFor(record, config)).toBe('https://127.0.0.1:7143/secret/abc123');
    });

    it('offers no link without a usable host', () => {
      expect(shareLinkFor({ secretExtid: 'abc123' }, { ...site, site_host: '' })).toBeNull();
    });

    it('returns null without a secret identifier', () => {
      expect(shareLinkFor({ secretExtid: undefined, shareDomain: 'x.example' }, site)).toBeNull();
      expect(shareLinkFor({ secretExtid: '', shareDomain: undefined }, site)).toBeNull();
    });
  });

  describe('expired detection for local records', () => {
    it('counts down and expires untouched guest receipts without changing their stored TTL', async () => {
      vi.useFakeTimers();
      const scope = effectScope();
      try {
        const { records } = scope.run(useRecentSecrets)!;
        expect(records.value).toEqual([]);
        mockConcealedMessages.value = [
          createMockLocalReceipt({ ttl: 60 }),
          { ...createMockLocalReceipt({ ttl: 120 }), isPreviewed: true },
        ];
        await nextTick();
        expect(records.value.map((record) => record.ttl)).toEqual([60, 120]);

        await vi.advanceTimersByTimeAsync(59_000);
        expect(records.value[0]).toMatchObject({ ttl: 1, isExpired: false, isDestroyed: false });
        await vi.advanceTimersByTimeAsync(1000);
        expect(records.value[0]).toMatchObject({ ttl: 0, isExpired: true, isDestroyed: true });
        expect(records.value[0].terminalAt).toEqual(new Date());
        expect(records.value[1]).toMatchObject({ ttl: 60, isPreviewed: true, isExpired: false });
        expect(mockConcealedMessages.value.map((receipt) => receipt.ttl)).toEqual([60, 120]);

        await vi.advanceTimersByTimeAsync(60_000);
        expect(records.value[1]).toMatchObject({ ttl: 0, isExpired: true, isDestroyed: true });
        expect(vi.getTimerCount()).toBe(0);
      } finally {
        scope.stop();
        vi.useRealTimers();
      }
    });

    it('catches up on return from a hidden tab without waiting for the network', async () => {
      vi.useFakeTimers();
      const scope = effectScope();
      const visibility = vi.spyOn(document, 'visibilityState', 'get');
      try {
        mockConcealedMessages.value = [createMockLocalReceipt({ ttl: 300 })];
        const { records } = scope.run(useRecentSecrets)!;
        expect(records.value[0].ttl).toBe(300);
        await vi.advanceTimersByTimeAsync(60_000);
        expect(records.value[0].ttl).toBe(240);

        visibility.mockReturnValue('hidden');
        document.dispatchEvent(new Event('visibilitychange'));
        await nextTick();
        expect(vi.getTimerCount()).toBe(0);
        await vi.advanceTimersByTimeAsync(241_000);

        visibility.mockReturnValue('visible');
        document.dispatchEvent(new Event('visibilitychange'));
        await nextTick();
        expect(records.value[0]).toMatchObject({ ttl: 0, isExpired: true, isDestroyed: true });
      } finally {
        visibility.mockRestore();
        scope.stop();
        vi.useRealTimers();
      }
    });

    it('keeps revealed and burned outcomes when a later receipt expires', async () => {
      vi.useFakeTimers();
      const scope = effectScope();
      try {
        mockConcealedMessages.value = [
          { ...createMockLocalReceipt({ ttl: 60 }), isRevealed: true },
          { ...createMockLocalReceipt({ ttl: 60 }), isBurned: true },
          createMockLocalReceipt({ ttl: 120 }),
        ];
        const { records } = scope.run(useRecentSecrets)!;
        expect(records.value).toHaveLength(3);
        await vi.advanceTimersByTimeAsync(120_000);
        expect(records.value[0]).toMatchObject({ isRevealed: true, isExpired: false });
        expect(records.value[1]).toMatchObject({ isBurned: true, isExpired: false });
        expect(records.value[2].isExpired).toBe(true);
        expect(vi.getTimerCount()).toBe(0);
      } finally {
        scope.stop();
        vi.useRealTimers();
      }
    });

    it('cancels the guest timer on clear and disposal and resumes on a new receipt', async () => {
      vi.useFakeTimers();
      const scope = effectScope();
      try {
        mockConcealedMessages.value = [createMockLocalReceipt({ ttl: 60 })];
        const { records, clear } = scope.run(useRecentSecrets)!;
        expect(records.value).toHaveLength(1);
        expect(vi.getTimerCount()).toBe(1);
        clear();
        await nextTick();
        expect(vi.getTimerCount()).toBe(0);

        await vi.advanceTimersByTimeAsync(120_000);
        mockConcealedMessages.value = [createMockLocalReceipt({ ttl: 60 })];
        await nextTick();
        expect(records.value[0].ttl).toBe(60);
        expect(vi.getTimerCount()).toBe(1);
        scope.stop();
        expect(vi.getTimerCount()).toBe(0);
      } finally {
        scope.stop();
        vi.useRealTimers();
      }
    });

    it('calculates isExpired=true when createdAt + ttl < now', async () => {
      const twoHoursAgo = Date.now() - 7200 * 1000;
      const expiredMessage = createMockLocalReceipt({
        id: 'expired-test',
        createdAt: twoHoursAgo,
        ttl: 3600, // 1 hour TTL, but created 2 hours ago
      });

      mockConcealedMessages.value = [expiredMessage];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value[0].isExpired).toBe(true);
    });

    it('calculates isExpired=false when createdAt + ttl > now', async () => {
      const now = Date.now();
      const validMessage = createMockLocalReceipt({
        id: 'valid-test',
        createdAt: now,
        ttl: 3600, // 1 hour TTL
      });

      mockConcealedMessages.value = [validMessage];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value[0].isExpired).toBe(false);
    });

    it('handles edge case where TTL just expired', async () => {
      const justExpired = Date.now() - 1000; // 1 second ago
      const message = createMockLocalReceipt({
        id: 'just-expired',
        createdAt: justExpired - 3600 * 1000, // Created 1 hour + 1 second ago
        ttl: 3600, // 1 hour TTL
      });

      mockConcealedMessages.value = [message];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value[0].isExpired).toBe(true);
    });
  });

  describe('transformApiRecord', () => {
    it('uses the recorded action or the whole-second expiry for each API row', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);
      const created = new Date('2026-05-01T10:00:00.876Z');
      const revealed = new Date('2026-05-01T10:02:00Z');
      const burned = new Date('2026-05-01T10:03:00Z');
      const receipt = createMockApiRecord({ created, secret_ttl: 300 });
      mockApiRecords.value = [
        { ...receipt, is_revealed: true, revealed },
        { ...receipt, is_burned: true, burned },
        { ...receipt, is_expired: true },
        { ...receipt, is_revealed: true, revealed: null },
        receipt,
      ];

      const { records } = useRecentSecrets();
      expect(records.value.map((row) => row.terminalAt)).toEqual([
        revealed,
        burned,
        new Date('2026-05-01T10:05:00Z'),
        undefined,
        undefined,
      ]);
    });

    it('keeps memo edits waiting for the latest list read, including a failed refresh', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);
      const receipt = { ...createMockApiRecord(), memo: 'first' };
      mockApiRecords.value = [receipt];
      const { records, refreshInBackground, fetch } = useRecentSecrets();
      let release!: () => void;
      mockFetchList.mockReturnValueOnce(
        new Promise((resolve) => {
          release = () => resolve({ records: [receipt] });
        })
      );
      const older = fetch();
      mockFetchList.mockResolvedValueOnce(null);
      const newer = refreshInBackground();
      expect(records.value[0].memoRefresh).toBe('pending');
      await newer;
      release();
      await older;
      expect(records.value[0].memoRefresh).toBe('failed');

      mockFetchList.mockImplementationOnce(async () => {
        mockApiRecords.value = [{ ...receipt, memo: 'newer' }];
        return { records: mockApiRecords.value };
      });
      await refreshInBackground();
      expect(records.value[0].memoRefresh).toBeUndefined();
      expect(records.value[0].memo).toBe('newer');
    });

    it('projects a queued clear separately from the accepted memo', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);
      const receipt = { ...createMockApiRecord(), memo: 'accepted memo' };
      mockApiRecords.value = [receipt];
      const { records } = useRecentSecrets();

      mockPendingMemos.value.set(receipt.identifier, '');
      const edit = { text: '', failed: false, confirmed: 'earlier save' };
      mockMemoSaves.value.set(receipt.identifier, edit);
      expect(records.value[0]).toMatchObject({
        memo: 'accepted memo',
        pendingMemo: '',
        memoSave: edit,
      });
      mockPendingMemos.value.delete(receipt.identifier);
      mockMemoSaves.value.delete(receipt.identifier);
      expect(records.value[0].pendingMemo).toBeUndefined();
      expect(records.value[0].memoSave).toBeUndefined();
      expect(records.value[0].memo).toBe('accepted memo');
    });

    it('projects the text of a failed memo save separately from the accepted memo', () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as ReturnType<typeof useAuthStore>);
      const receipt = { ...createMockApiRecord(), memo: 'accepted memo' };
      mockApiRecords.value = [receipt];
      const { records } = useRecentSecrets();
      expect(records.value[0].failedMemo).toBeUndefined();

      mockFailedMemos.value.set(receipt.identifier, 'typed memo');
      expect(records.value[0]).toMatchObject({ memo: 'accepted memo', failedMemo: 'typed memo' });
      mockFailedMemos.value.delete(receipt.identifier);
      expect(records.value[0].failedMemo).toBeUndefined();
    });

    it('uses secret_identifier when available (preferred over secret_shortid)', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      const apiRecord = createMockApiRecord({
        secret_identifier: 'full-secret-identifier-abc123',
        secret_shortid: 'short-id',
      });

      mockApiRecords.value = [apiRecord];

      const { records } = useRecentSecrets();
      await nextTick();

      // secretExtid should use secret_identifier
      expect(records.value[0].secretExtid).toBe('full-secret-identifier-abc123');
    });

    it('leaves secretExtid absent when secret_identifier is withheld', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      // Create a record without secret_identifier by setting it to null
      const apiRecord = createMockApiRecord({
        secret_shortid: 'fallback-shortid',
      });
      (apiRecord as any).secret_identifier = null;

      mockApiRecords.value = [apiRecord];

      const { records } = useRecentSecrets();
      await nextTick();

      // A short id does not open the secret, so no link may be built from it.
      expect(records.value[0].secretExtid).toBeUndefined();
      expect(records.value[0].shortid).toBe('fallback-shortid');
      expect(shareLinkFor(records.value[0], site)).toBeNull();
    });

    it('leaves extid absent when the server sent the short id as the identifier', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      mockApiRecords.value = [
        createMockApiRecord({ identifier: 'rcpt1234', shortid: 'rcpt1234' }),
        createMockApiRecord({ identifier: 'rcpt5678-full', shortid: 'rcpt5678' }),
      ];

      const { records } = useRecentSecrets();
      await nextTick();

      const [withheld, own] = records.value;
      expect(withheld.id).toBe('rcpt1234');
      expect(withheld.extid).toBeUndefined();
      expect(receiptRouteFor(withheld)).toBeNull();
      expect(receiptRouteFor(own)).toBe('/receipt/rcpt5678-full');
    });

    it('correctly transforms API record boolean flags', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      const apiRecord = createMockApiRecord({
        is_previewed: true,
        is_revealed: true,
        is_burned: false,
        is_expired: true,
      });

      mockApiRecords.value = [apiRecord];

      const { records } = useRecentSecrets();
      await nextTick();

      const record = records.value[0];
      expect(record.isPreviewed).toBe(true);
      expect(record.isRevealed).toBe(true);
      expect(record.isBurned).toBe(false);
      expect(record.isExpired).toBe(true);
    });

    it('keeps isBurned and isDestroyed as separate states', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      const apiRecord = createMockApiRecord({
        is_burned: false,
        is_destroyed: true,
      });

      mockApiRecords.value = [apiRecord];

      const { records } = useRecentSecrets();
      await nextTick();

      // isBurned should only reflect is_burned, not is_destroyed
      // is_destroyed can be true for received, burned, expired, or orphaned states
      expect(records.value[0].isBurned).toBe(false);
      expect(records.value[0].isDestroyed).toBe(true);
    });

    it('filters out records with missing secret_shortid', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      const validRecord = createMockApiRecord({
        identifier: 'valid-record',
        secret_shortid: 'has-shortid',
      });

      const invalidRecord = createMockApiRecord({
        identifier: 'invalid-record',
      });
      // Explicitly remove secret_shortid to trigger filtering
      (invalidRecord as any).secret_shortid = '';

      mockApiRecords.value = [validRecord, invalidRecord];

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value.length).toBe(1);
      expect(records.value[0].extid).toBe('valid-record');
    });
  });

  describe('mode switching (authenticated vs guest)', () => {
    it('uses local source when not authenticated', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as any);

      mockConcealedMessages.value = [createMockLocalReceipt({ id: 'local-1' })];
      mockHasMessages.value = true;
      mockApiRecords.value = [createMockApiRecord({ identifier: 'api-1' })];

      const { records, isAuthenticated } = useRecentSecrets();
      await nextTick();

      expect(isAuthenticated.value).toBe(false);
      expect(records.value.length).toBe(1);
      expect(records.value[0].source).toBe('local');
      expect(records.value[0].id).toBe('local-1');
    });

    it('uses API source when authenticated', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      mockConcealedMessages.value = [createMockLocalReceipt({ id: 'local-1' })];
      mockHasMessages.value = true;
      mockApiRecords.value = [
        createMockApiRecord({
          shortid: 'api-short-1',
          secret_shortid: 'sec-1',
        }),
      ];

      const { records, isAuthenticated } = useRecentSecrets();
      await nextTick();

      expect(isAuthenticated.value).toBe(true);
      expect(records.value.length).toBe(1);
      expect(records.value[0].source).toBe('api');
    });

    it('workspaceMode is available only in local mode', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as any);

      mockWorkspaceMode.value = true;

      const { workspaceMode } = useRecentSecrets();
      await nextTick();

      expect(workspaceMode.value).toBe(true);
    });

    it('workspaceMode reads from local store in API mode', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      mockWorkspaceMode.value = true;

      const { workspaceMode } = useRecentSecrets();
      await nextTick();

      expect(workspaceMode.value).toBe(true);
    });
  });

  describe('hasRecords computed', () => {
    it('returns true when local records exist in guest mode', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as any);

      mockConcealedMessages.value = [createMockLocalReceipt()];
      mockHasMessages.value = true;

      const { hasRecords } = useRecentSecrets();
      await nextTick();

      expect(hasRecords.value).toBe(true);
    });

    it('returns false when no local records in guest mode', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: false,
      } as any);

      mockConcealedMessages.value = [];
      mockHasMessages.value = false;

      const { hasRecords } = useRecentSecrets();
      await nextTick();

      expect(hasRecords.value).toBe(false);
    });

    it('returns true when API records exist in authenticated mode', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      mockApiRecords.value = [
        createMockApiRecord({ secret_shortid: 'sec-1' }),
      ];

      const { hasRecords } = useRecentSecrets();
      await nextTick();

      expect(hasRecords.value).toBe(true);
    });

    it('returns false when API records exist but all lack secret_shortid', async () => {
      vi.mocked(useAuthStore).mockReturnValue({
        isFullyAuthenticated: true,
      } as any);

      // Create records and explicitly remove secret_shortid
      const record1 = createMockApiRecord({});
      const record2 = createMockApiRecord({});
      (record1 as any).secret_shortid = '';
      (record2 as any).secret_shortid = '';

      mockApiRecords.value = [record1, record2];

      const { hasRecords } = useRecentSecrets();
      await nextTick();

      // Records without secret_shortid are filtered out
      expect(hasRecords.value).toBe(false);
    });
  });

  describe('RecentSecretRecord structure', () => {
    it('has all required fields for display', async () => {
      mockConcealedMessages.value = [createMockLocalReceipt()];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      const record: RecentSecretRecord = records.value[0];

      // All fields that UI components expect
      expect(record).toHaveProperty('id');
      expect(record).toHaveProperty('extid');
      expect(record).toHaveProperty('shortid');
      expect(record).toHaveProperty('secretExtid');
      expect(record).toHaveProperty('hasPassphrase');
      expect(record).toHaveProperty('ttl');
      expect(record).toHaveProperty('createdAt');
      expect(record).toHaveProperty('shareDomain');
      expect(record).toHaveProperty('isPreviewed');
      expect(record).toHaveProperty('isRevealed');
      expect(record).toHaveProperty('isBurned');
      expect(record).toHaveProperty('isExpired');
      expect(record).toHaveProperty('source');
      expect(record).toHaveProperty('originalRecord');
    });

    it('createdAt is always a Date object', async () => {
      const timestamp = Date.now();
      mockConcealedMessages.value = [
        createMockLocalReceipt({ createdAt: timestamp }),
      ];
      mockHasMessages.value = true;

      const { records } = useRecentSecrets();
      await nextTick();

      expect(records.value[0].createdAt).toBeInstanceOf(Date);
      expect(records.value[0].createdAt.getTime()).toBe(timestamp);
    });
  });

  describe('return type completeness', () => {
    it('returns all expected properties', async () => {
      const result = useRecentSecrets();

      expect(result).toHaveProperty('records');
      expect(result).toHaveProperty('isLoading');
      expect(result).toHaveProperty('error');
      expect(result).toHaveProperty('hasRecords');
      expect(result).toHaveProperty('fetch');
      expect(result).toHaveProperty('clear');
      expect(result).toHaveProperty('workspaceMode');
      expect(result).toHaveProperty('toggleWorkspaceMode');
      expect(result).toHaveProperty('isAuthenticated');
    });

    it('fetch is a callable function', async () => {
      const { fetch } = useRecentSecrets();
      expect(typeof fetch).toBe('function');
    });

    it('clear is a callable function', async () => {
      const { clear } = useRecentSecrets();
      expect(typeof clear).toBe('function');
    });

    it('toggleWorkspaceMode is a callable function', async () => {
      const { toggleWorkspaceMode } = useRecentSecrets();
      expect(typeof toggleWorkspaceMode).toBe('function');
    });
  });
});

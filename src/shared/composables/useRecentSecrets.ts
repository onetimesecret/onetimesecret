// src/shared/composables/useRecentSecrets.ts

import type { ReceiptList } from '@/schemas/shapes/v3/receipt';
import type { ApplicationError } from '@/schemas/errors';
import { useAuthStore } from '@/shared/stores/authStore';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import {
  useReceiptListStore,
  type FetchListOptions,
  type MemoSave,
} from '@/shared/stores/receiptListStore';
import { receiptEventTime } from '@/shared/utils/receiptEventTime';
import { receiptPageEnabled } from '@/shared/utils/receiptPage';
import { receiptReferences } from '@/shared/utils/receiptReferences';
import type { LocalReceipt } from '@/types/ui/local-receipt';
import { usableReceiptIdentifier } from '@/utils/receiptIdentifier';
import { useDocumentVisibility } from '@vueuse/core';
import { storeToRefs } from 'pinia';
import { computed, getCurrentScope, ref, watchEffect, type ComputedRef, type Ref } from 'vue';

import { AsyncHandlerOptions, useAsyncHandler } from './useAsyncHandler';

/**
 * Unified record type for recent secrets display.
 * Abstracts differences between local (LocalReceipt) and API (ReceiptList) sources.
 *
 * Uses canonical terminology matching backend Receipt model:
 * - isPreviewed: secret link was accessed (confirmation page shown)
 * - isRevealed: secret content was decrypted/consumed
 * - isBurned: secret was manually destroyed before being revealed
 */
export interface RecentSecretRecord {
  /** Unique identifier for the record */
  id: string;
  /**
   * Receipt identifier for URL routing. Absent when the server withheld it
   * (another member's receipt, or any receipt while impersonating); use
   * receiptRouteFor(), and show no link when it returns null.
   */
  extid?: string;
  /** Guest list number assigned when the receipt was added. */
  guestReceiptNumber?: number;
  fromEarlierForm?: boolean;
  /** Receipt label for account rows and guests awaiting saved numbers. */
  receiptReference?: string;
  /** Short ID for display (truncated version) */
  shortid: string;
  /**
   * Secret identifier for the secret link. Absent for guest records restored
   * from sessionStorage, which does not persist it (RISK-2026-08-14-M10), and
   * when the server withheld it; use shareLinkFor(), and fall back to the
   * receipt page when it returns null.
   */
  secretExtid?: string;
  /** Whether the secret has a passphrase */
  hasPassphrase: boolean;
  /** Remaining seconds for active guest receipts, server TTL for API records. */
  ttl: number;
  /** Creation timestamp */
  createdAt: Date;
  /** Domain for share URL construction */
  shareDomain?: string;
  /** Whether the secret link has been accessed (confirmation page shown) */
  isPreviewed: boolean;
  /** Whether the secret content has been revealed (decrypted/consumed) */
  isRevealed: boolean;
  /** Whether the secret has been burned (manually destroyed) */
  isBurned: boolean;
  /** Whether the secret has expired */
  isExpired: boolean;
  /** Time of the reveal, burn or expiry, when known. */
  terminalAt?: Date;
  /** Whether any of revealed, burned, expired are true (no longer accessible) */
  isDestroyed: boolean;
  /** The last guest status check failed or a burn is awaiting confirmation. */
  statusUnknown?: boolean;
  /** Original source data for advanced usage */
  source: 'local' | 'api';
  /** Original record for type-specific operations */
  originalRecord: LocalReceipt | ReceiptList;
  /** Optional user-defined memo for identifying the secret */
  memo?: string;
  /** A list refresh may bring in a newer memo before this draft is saved. */
  memoRefresh?: 'pending' | 'failed';
  /** Latest submitted memo for reopening the editor while a save is pending. */
  pendingMemo?: string;
  /** Save in progress or available for retry, including its latest confirmation. */
  memoSave?: Readonly<MemoSave>;
  /** What was typed in the latest memo save that failed, until the next save. */
  failedMemo?: string;
}

/**
 * Return type for useRecentSecrets composable
 */
export interface UseRecentSecretsReturn {
  /** Unified list of recent secret records */
  records: ComputedRef<RecentSecretRecord[]>;
  /** Loading state */
  isLoading: Ref<boolean>;
  /** Error state */
  error: Ref<ApplicationError | null>;
  /** The signed-in list could not be loaded, independent of memo saves. */
  listLoadFailed: Ref<boolean>;
  /** Whether any records exist */
  hasRecords: ComputedRef<boolean>;
  /** Fetch/refresh records from source */
  fetch: (options?: FetchListOptions) => Promise<void>;
  /** Load the workspace dashboard, sharing a pending layout entry read. */
  fetchOnWorkspaceEntry: () => Promise<void>;
  /** The latest guest status request is still pending. */
  guestStatusPending: Ref<boolean>;
  /** Reading or saving receipts in this tab is independent of checking link status. */
  guestStorageFailed: ComputedRef<boolean>;
  guestReadFailed: Ref<boolean>;
  guestDismissFailed: Ref<boolean>;
  retryGuestSave: () => void;
  /** Refresh the current receipt list or guest statuses. */
  refreshStatuses: (options?: { silent?: boolean }) => Promise<void>;
  /**
   * Refresh for a timer or a tab-visibility change. Silent, and for a signed-in
   * user the request is declared passive so it does not count as session
   * activity. Never call it from a click or from navigation.
   */
  refreshInBackground: () => Promise<void>;
  /** Clear all records */
  clear: () => void;
  /** Update memo for a record (local mode only for now) */
  updateMemo: (id: string, memo: string) => void;
  /** Workspace mode toggle state (local mode only, always false for API mode) */
  workspaceMode: ComputedRef<boolean>;
  /** Toggle workspace mode (no-op for API mode) */
  toggleWorkspaceMode: () => void;
  /** Whether using authenticated API source */
  isAuthenticated: ComputedRef<boolean>;
  /** Current scope being displayed (org, domain, or undefined for customer) */
  currentScope: ComputedRef<FetchListOptions['scope']>;
  /** Label for the current scope (org name or domain name) */
  scopeLabel: ComputedRef<string | null>;
}

/**
 * The receipt page for a record, or null when its identifier was withheld or
 * the receipt page is turned off (ui.capabilities.receipt).
 */
export function receiptRouteFor(record: Pick<RecentSecretRecord, 'extid'>): string | null {
  return record.extid && receiptPageEnabled() ? `/receipt/${record.extid}` : null;
}

/**
 * Transform a LocalReceipt (local storage) to unified RecentSecretRecord
 */
function transformLocalRecord(receipt: LocalReceipt, now: number): RecentSecretRecord {
  const isPreviewed = receipt.isPreviewed ?? false;
  const isRevealed = receipt.isRevealed ?? false;
  const isBurned = receipt.isBurned ?? false;
  const deadline = receipt.createdAt + receipt.ttl * 1000;
  // A known reveal or burn remains the outcome after the original deadline.
  const ttl =
    isRevealed || isBurned ? receipt.ttl : Math.max(0, Math.ceil((deadline - now) / 1000));
  const isExpired = !isRevealed && !isBurned && ttl === 0;
  // isDestroyed means the secret is no longer accessible (revealed, burned, or expired)
  const isDestroyed = isRevealed || isBurned || isExpired;

  return {
    id: receipt.id,
    extid: receipt.receiptExtid,
    guestReceiptNumber: receipt.receiptNumber,
    fromEarlierForm: receipt.fromEarlierForm,
    // Display uses secretShortid (the secret's ID) for user-facing links,
    // while receiptExtid (the receipt's ID) is used for API lookups.
    // This intentional mismatch allows showing the secret link while tracking via receipt.
    shortid: receipt.secretShortid,
    secretExtid: receipt.secretExtid,
    hasPassphrase: receipt.hasPassphrase,
    ttl,
    terminalAt: isExpired ? new Date(deadline) : undefined,
    createdAt: new Date(receipt.createdAt),
    shareDomain: receipt.shareDomain ?? undefined,
    isPreviewed,
    isRevealed,
    isBurned,
    isExpired,
    isDestroyed,
    source: 'local',
    originalRecord: receipt,
    memo: receipt.memo,
  };
}

/**
 * Extract identifier fields from API record with defaults
 */
function extractApiRecordIds(record: ReceiptList) {
  // Use full identifier for API operations, shortid for display
  const id = record.identifier ?? record.shortid ?? '';
  // A short id opens neither the secret nor the receipt, so a withheld
  // identifier stays absent instead of falling back to one.
  const secretId = record.secret_identifier || undefined;
  const extid = usableReceiptIdentifier(record);
  const shortid = record.secret_shortid ?? '';
  return { id, secretId, extid, shortid };
}

/**
 * Transform a ReceiptList (API) to unified RecentSecretRecord
 */
function transformApiRecord(record: ReceiptList): RecentSecretRecord {
  const { id, secretId, extid, shortid } = extractApiRecordIds(record);
  const createdAt = record.created instanceof Date ? record.created : new Date();
  // NOTE: is_destroyed is true for revealed, burned, expired, or orphaned states.
  // Use is_burned specifically for the burned state - don't combine with is_destroyed.
  const isBurned = Boolean(record.is_burned);
  const isDestroyed = Boolean(record.is_destroyed);

  return {
    id,
    extid,
    shortid,
    secretExtid: secretId,
    hasPassphrase: record.has_passphrase ?? false,
    ttl: record.secret_ttl ?? 0,
    createdAt,
    terminalAt: receiptEventTime(record),
    shareDomain: record.share_domain ?? undefined,
    isPreviewed: record.is_previewed ?? false,
    isRevealed: record.is_revealed ?? false,
    isBurned,
    isExpired: record.is_expired ?? false,
    isDestroyed,
    source: 'api',
    originalRecord: record,
    memo: record.memo ?? undefined,
  };
}

// One timer for the guest list. Update by the minute, then by the second in
// the last minute. Re-read wall time after a sleeping tab becomes visible.
function useGuestReceiptClock(receipts: Ref<LocalReceipt[]>) {
  const now = ref(Date.now());
  if (!getCurrentScope()) return now;

  const visibility = useDocumentVisibility();
  watchEffect((onCleanup) => {
    if (visibility.value === 'hidden') return;
    const deadlines = receipts.value
      .filter((receipt) => !receipt.isRevealed && !receipt.isBurned)
      .map((receipt) => receipt.createdAt + receipt.ttl * 1000);
    let timer: ReturnType<typeof setTimeout>;
    const tick = () => {
      const time = Date.now();
      now.value = time;
      const next = Math.min(...deadlines.filter((deadline) => deadline > time));
      if (!Number.isFinite(next)) return;

      const remaining = next - time;
      const interval = remaining <= 60_000 ? 1000 : 60_000;
      timer = setTimeout(tick, remaining % interval || interval);
    };
    tick();
    onCleanup(() => clearTimeout(timer));
  });
  return now;
}

/**
 * Internal composable for local storage source (guests/unauthenticated users)
 */
function useLocalRecentSecrets() {
  const store = useLocalReceiptStore();
  const {
    localReceipts,
    workspaceMode,
    hasReceipts,
    statusCheckPending,
    saveFailed,
    dismissFailed,
    storageReadPending,
  } = storeToRefs(store);

  const now = useGuestReceiptClock(localReceipts);
  const records = computed<RecentSecretRecord[]>(() =>
    localReceipts.value.map((receipt) => {
      const record = transformLocalRecord(receipt, now.value);
      // Until the earlier list loads, a guessed number could point to another receipt.
      if (store.storageReadPending) {
        record.receiptReference = `${receipt.receiptShortid}-${receipt.receiptNumber}`;
      }
      if (!record.isDestroyed && store.uncheckedIds?.has(record.id)) record.statusUnknown = true;
      if (!record.isDestroyed && store.uncertainBurnIds?.has(record.id)) {
        record.statusUnknown = true;
        record.secretExtid = undefined;
      }
      return record;
    })
  );

  const hasRecords = computed(() => hasReceipts.value);

  const fetch = async (_options: FetchListOptions = {}) => {
    // Local storage is synchronous, no fetch needed
    // Initialize store if not already done
    // Note: options.silent has no effect for local storage (no network calls)
    if (!store.isInitialized) {
      store.init();
    }
  };

  const clear = () => {
    store.clearReceipts({ dismiss: true });
  };

  const toggleWorkspaceMode = () => {
    store.toggleWorkspaceMode();
  };

  const updateMemo = (id: string, memo: string) => {
    store.updateMemo(id, memo);
  };

  const refreshStatuses = async (_options: { silent?: boolean } = {}) => {
    await store.refreshReceiptStatuses();
  };

  return {
    records,
    hasRecords,
    workspaceMode,
    fetch,
    statusCheckPending,
    saveFailed,
    dismissFailed,
    storageReadPending,
    retrySave: store.retrySave,
    refreshStatuses,
    clear,
    toggleWorkspaceMode,
    updateMemo,
  };
}

function useMemoRefresh() {
  // Memo writes also toggle isLoading. Only a list read can check for edits
  // from another tab, and an older read must not release a newer one.
  const memoRefresh = ref<RecentSecretRecord['memoRefresh']>();
  let latestRead = 0;

  const checkMemos = async (load: () => Promise<unknown>) => {
    const read = ++latestRead;
    memoRefresh.value = 'pending';
    let refreshed = false;
    try {
      refreshed = !!(await load());
    } finally {
      if (read === latestRead) memoRefresh.value = refreshed ? undefined : 'failed';
    }
  };

  return { memoRefresh, checkMemos };
}

/**
 * Internal composable for API source (authenticated users)
 */
function useApiRecentSecrets(
  wrap: <T>(operation: () => Promise<T>) => Promise<T | undefined>,
  wrapSilent: <T>(operation: () => Promise<T>) => Promise<T | undefined>
) {
  const store = useReceiptListStore();
  const localStore = useLocalReceiptStore();
  const { records: storeRecords, listLoadFailed, currentScope, scopeLabel } = storeToRefs(store);
  const { workspaceMode } = storeToRefs(localStore);

  const { memoRefresh, checkMemos } = useMemoRefresh();

  // Transform API records to unified format
  // Filter out records with missing secret_shortid to prevent broken share links
  const records = computed<RecentSecretRecord[]>(() => {
    if (!storeRecords.value) return [];
    // A filtered row still appears in Recent Secrets and can share a short ID.
    const references = receiptReferences(storeRecords.value);
    return storeRecords.value
      .filter((record) => !!record.secret_shortid)
      .map((record) => {
        const recent = transformApiRecord(record);
        recent.receiptReference = references.get(record);
        recent.memoRefresh = memoRefresh.value;
        recent.pendingMemo = store.pendingMemoFor(recent.id);
        recent.memoSave = store.memoSaveFor(recent.id);
        recent.failedMemo = store.failedMemoFor(recent.id);
        return recent;
      });
  });

  const hasRecords = computed(() => records.value.length > 0);

  const fetch = (options: FetchListOptions = {}) => {
    const wrapper = options.silent ? wrapSilent : wrap;
    return checkMemos(() => wrapper(() => store.fetchList(options)));
  };

  const fetchOnWorkspaceEntry = () =>
    checkMemos(() =>
      wrap(async () => {
        // The shared entry read returns void. A validated list replaces the
        // array, while a malformed response leaves the cached rows in place.
        const previous = storeRecords.value;
        await store.refreshOnWorkspaceEntry(true);
        return storeRecords.value !== previous;
      })
    );

  const clear = () => {
    store.$reset();
  };

  const toggleWorkspaceMode = () => {
    localStore.toggleWorkspaceMode();
  };

  const updateMemo = async (id: string, memo: string) => {
    await wrap(async () => {
      await store.updateMemo(id, memo);
    });
  };

  const refreshStatuses = async (options: { silent?: boolean } = {}) => {
    // For API mode, re-fetch fresh data from the server
    await fetch({ silent: options.silent });
  };

  return {
    records,
    hasRecords,
    workspaceMode,
    fetch,
    fetchOnWorkspaceEntry,
    refreshStatuses,
    clear,
    toggleWorkspaceMode,
    updateMemo,
    listLoadFailed,
    currentScope,
    scopeLabel,
  };
}

/**
 * Composable for managing recent secrets display.
 *
 * Abstracts the data source based on authentication state:
 * - Guest users: Uses sessionStorage via localReceiptStore
 * - Authenticated users: Uses API via receiptListStore
 *
 * Security: When authenticated, data is always fetched from the API.
 * This is more secure than local storage as the server enforces access controls.
 *
 * @example
 * ```ts
 * const {
 *   records,
 *   isLoading,
 *   hasRecords,
 *   fetch,
 *   clear,
 *   workspaceMode,
 *   toggleWorkspaceMode,
 * } = useRecentSecrets();
 *
 * // Fetch on mount
 * onMounted(() => fetch());
 *
 * // Use in template
 * // <div v-for="record in records" :key="record.id">
 * //   {{ record.extid }}
 * // </div>
 * ```
 */
// eslint-disable-next-line max-lines-per-function
export function useRecentSecrets(): UseRecentSecretsReturn {
  const authStore = useAuthStore();
  const notifications = useNotificationsStore();

  // Local state for async handling
  const isLoading = ref(false);
  const error = ref<ApplicationError | null>(null);

  const defaultAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: (message, severity) => notifications.show(message, severity, 'top'),
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => (error.value = err),
  };

  // Silent handler for background refreshes - no notifications
  const silentAsyncHandlerOptions: AsyncHandlerOptions = {
    notify: false,
    setLoading: (loading) => (isLoading.value = loading),
    onError: (err) => (error.value = err),
  };

  const { wrap } = useAsyncHandler(defaultAsyncHandlerOptions);
  const { wrap: wrapSilent } = useAsyncHandler(silentAsyncHandlerOptions);

  // Determine authentication state
  const isAuthenticated = computed(() => authStore.isFullyAuthenticated);

  // Initialize both internal composables
  // Only one will be active based on auth state
  const local = useLocalRecentSecrets();
  const api = useApiRecentSecrets(wrap, wrapSilent);

  // Guest receipts are cleared by localReceiptStore when the user becomes
  // fully authenticated, whether or not this composable is mounted
  // (RISK-2026-08-14-M10). Nothing is recorded locally while signed in, so
  // sign-out has nothing to clear.

  // Unified interface that switches based on auth state
  const records = computed<RecentSecretRecord[]>(() =>
    isAuthenticated.value ? api.records.value : local.records.value
  );

  const hasRecords = computed(() =>
    isAuthenticated.value ? api.hasRecords.value : local.hasRecords.value
  );

  const workspaceMode = computed(() =>
    isAuthenticated.value ? api.workspaceMode.value : local.workspaceMode.value
  );

  const fetch = async (options: FetchListOptions = {}) => {
    error.value = null;
    if (isAuthenticated.value) {
      await api.fetch(options);
    } else {
      await local.fetch();
    }
  };

  const fetchOnWorkspaceEntry = async () => {
    if (!isAuthenticated.value) return fetch();
    error.value = null;
    await api.fetchOnWorkspaceEntry();
  };

  const clear = () => {
    if (isAuthenticated.value) {
      api.clear();
    } else {
      local.clear();
    }
  };

  const toggleWorkspaceMode = () => {
    if (isAuthenticated.value) {
      api.toggleWorkspaceMode();
    } else {
      local.toggleWorkspaceMode();
    }
  };

  const updateMemo = (id: string, memo: string) => {
    if (isAuthenticated.value) {
      api.updateMemo(id, memo);
    } else {
      local.updateMemo(id, memo);
    }
  };

  const refreshStatuses = async (options: { silent?: boolean } = {}) => {
    if (isAuthenticated.value) {
      await api.refreshStatuses(options);
    } else {
      await local.refreshStatuses(options);
    }
  };

  // Nobody asked for this refresh (timer, tab became visible). Signed in, it is
  // a passive GET. A guest's status refresh is an anonymous POST: there is no
  // signed-in session to keep alive, and the server reads the declaration on
  // GET and HEAD only.
  const refreshInBackground = async () => {
    if (isAuthenticated.value) {
      await fetch({ silent: true, passive: true });
    } else {
      await local.refreshStatuses({ silent: true });
    }
  };

  // Scope properties (only relevant for authenticated users)
  const currentScope = computed(() =>
    isAuthenticated.value ? api.currentScope.value : undefined
  );

  const scopeLabel = computed(() =>
    isAuthenticated.value ? api.scopeLabel.value : null
  );

  return {
    records,
    isLoading,
    error,
    listLoadFailed: api.listLoadFailed,
    hasRecords,
    fetch,
    fetchOnWorkspaceEntry,
    refreshStatuses,
    guestStatusPending: local.statusCheckPending,
    guestStorageFailed: computed(
      () =>
        !isAuthenticated.value &&
        (local.storageReadPending.value || local.saveFailed.value || local.dismissFailed.value)
    ),
    guestReadFailed: local.storageReadPending,
    guestDismissFailed: local.dismissFailed,
    retryGuestSave: local.retrySave,
    refreshInBackground,
    clear,
    updateMemo,
    workspaceMode,
    toggleWorkspaceMode,
    isAuthenticated,
    currentScope,
    scopeLabel,
  };
}

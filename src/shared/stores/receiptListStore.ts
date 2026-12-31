// src/shared/stores/receiptListStore.ts

import { responseSchemas } from '@/schemas/api/v3/responses';
import type { Receipt, ReceiptList, ReceiptListDetails } from '@/schemas/shapes/v3/receipt';
import { useApi } from '@/shared/composables/useApi';
import { gracefulParse } from '@/utils/schemaValidation';
import { createEventHook } from '@vueuse/core';
import { isAxiosError, type AxiosRequestConfig } from 'axios';
import { defineStore, PiniaCustomProperties } from 'pinia';
import { computed, inject, ref, shallowReactive, type Ref } from 'vue';
import { routerKey, type RouteLocationNormalizedLoaded } from 'vue-router';

/**
 * Options for filtering receipt list queries.
 */
export interface FetchListOptions {
  /**
   * Scope of the query: 'org' for organization, 'domain' for custom domain,
   * or undefined for customer
   */
  scope?: 'org' | 'domain';
  /** Required when scope is 'domain' - the external ID of the custom domain */
  domainExtid?: string;
  /** If true, errors will not trigger user notifications (for background refreshes) */
  silent?: boolean;
  /**
   * True when no person caused this fetch (a timer or a tab-visibility
   * refresh). The request is then declared passive and does not count as
   * session activity. Never set it for navigation or a user action.
   */
  passive?: boolean;
}

export type MemoSave = {
  text: string;
  failed: boolean;
  /** Last memo confirmed by a write since this draft was submitted. */
  confirmed?: string;
  /** Present while an unsent draft needs a decision, even across row remounts. */
  dismissReview?: () => void;
};

/**
 * Type definition for ReceiptListStore.
 */
export type ReceiptListStore = {
  // State
  _initialized: boolean;
  records: ReceiptList[];
  details: ReceiptListDetails | null;
  count: number | null;
  listLoadFailed: boolean;
  currentScope: FetchListOptions['scope'];
  scopeLabel: string | null;

  // Getters
  recordCount: number;
  isLoaded: boolean;

  // Actions
  fetchList: (options?: FetchListOptions) => Promise<void>;
  refreshRecords: (force?: boolean, options?: FetchListOptions) => Promise<void>;
  refreshOnWorkspaceEntry: (force?: boolean) => Promise<void>;
  refreshForWorkspaceLayout: () => Promise<void>;
  updateMemo: (id: string, memo: string) => Promise<void>;
  onLateCreation: (listener: (id: string) => void) => void;
  trackLateCreation: () => (id: string) => void;
  trackBurn: (id: string) => (receipt: Receipt) => void;
  pendingMemoFor: (id: string) => string | undefined;
  memoSaveFor: (id: string) => Readonly<MemoSave> | undefined;
  failedMemoFor: (id: string) => string | undefined;
  $reset: () => void;
} & PiniaCustomProperties;

/**
 * Store for managing receipt records and their related operations.
 * Handles fetching, caching, and state management of receipt listings.
 */

type BurnUpdate = Pick<
  ReceiptList,
  'identifier' | 'state' | 'burned' | 'is_burned' | 'is_destroyed' | 'secret_ttl' | 'secret_identifier'
>;
interface PendingListUpdates {
  memos: Map<string, ReceiptMemo>;
  burns: BurnUpdate[];
}

type ReceiptMemo = Pick<ReceiptList, 'memo'>;
type ReceiptMemoUpdate = Pick<ReceiptList, 'identifier' | 'key' | 'memo'>;

// Read only the fields needed to confirm this edit. Changes to unrelated
// receipt fields should not turn a successful save into a retry.
const memoUpdateSchema = responseSchemas.updateReceipt.shape.record
  .pick({ identifier: true, key: true, memo: true })
  .strip();

function confirmedMemo(record: unknown, id: string, submitted: string) {
  const result = memoUpdateSchema.safeParse(record);
  // The server returns the receipt identifier under both names. It can
  // normalize text and represent a clear as either null or an empty string.
  if (
    !result.success ||
    result.data.identifier !== id ||
    result.data.key !== id ||
    Boolean(result.data.memo) !== Boolean(submitted)
  ) {
    throw new Error('Missing or inconsistent receipt memo confirmation');
  }
  return result.data;
}

function conflictingMemo(error: unknown): string | undefined {
  if (!isAxiosError(error) || error.response?.status !== 422) return;
  const data = error.response.data;
  if (data?.field === 'memo' && data.error_type === 'conflict' && typeof data.details?.memo === 'string') {
    return data.details.memo;
  }
}

function matchesSubmittedMemo(current: string | undefined, sent: string, confirmed: ReceiptMemo) {
  // The API collapses ASCII whitespace. Require both the normalized
  // submission and the reply to agree before attributing a refresh to us.
  return current === sent ||
    (current === confirmed.memo && current === sent.replace(/[ \t\r\n\f\v]+/g, ' '));
}

function receiptListRequestConfig(options: FetchListOptions): AxiosRequestConfig {
  const params: Record<string, string> = {};
  if (options.scope) params.scope = options.scope;
  if (options.domainExtid) params.domain_extid = options.domainExtid;
  const config: AxiosRequestConfig = { params };
  if (options.passive === true) config.passive = true;
  return config;
}

function mergeSavedMemos(receipts: ReceiptList[], savedMemos: ReadonlyMap<string, ReceiptMemo>) {
  if (savedMemos.size === 0) return receipts;
  return receipts.map((receipt) => {
    const saved = savedMemos.get(`id:${receipt.identifier}`) ?? savedMemos.get(`key:${receipt.key}`);
    return saved ? { ...receipt, memo: saved.memo } : receipt;
  });
}

function mergeDetailMemos(
  details: ReceiptListDetails,
  savedMemos: ReadonlyMap<string, ReceiptMemo>
) {
  if (savedMemos.size === 0) return details;
  const merged = { ...details };
  for (const group of ['pending_receipts', 'revealed_receipts'] as const) {
    const receipts = details[group];
    if (receipts) merged[group] = mergeSavedMemos(receipts, savedMemos);
  }
  return merged;
}

function updateCachedMemo(receipts: ReceiptList[] | null | undefined, update: ReceiptMemoUpdate) {
  const receipt = receipts?.find((row) =>
    row.identifier === update.identifier || row.key === update.key
  );
  if (receipt) receipt.memo = update.memo;
}

// The compact list reads records. The full list reads the two groups in
// details, partitioned by is_destroyed. Keep both views of the same row in sync.
function applyBurns(
  records: ReceiptList[] | null,
  details: ReceiptListDetails | null,
  burns: BurnUpdate[]
) {
  for (const burn of burns) {
    const matches = (row: ReceiptList) => row.identifier === burn.identifier;
    const row = records?.find(matches);
    if (row) Object.assign(row, burn);

    const pending = details?.pending_receipts;
    const index = pending?.findIndex(matches) ?? -1;
    if (details && pending && index !== -1) {
      const [item] = pending.splice(index, 1);
      (details.revealed_receipts ??= []).unshift({ ...item, ...burn });
    }
  }
}

/* eslint max-lines-per-function: off */
export const useReceiptListStore = defineStore('receiptList', () => {
  const $api = useApi();
  const router = inject(routerKey, null);
  let lastListRequestId = 0;
  const listWriteCutoff = ref(0);
  const lastFailedRead = ref(0);
  let pendingListUpdates = new Set<PendingListUpdates>();
  // A form can finish after Back has mounted a different dashboard. Notify
  // only current listeners, and never carry an ID across an account reset.
  const lateCreation = createEventHook<string>();
  function trackLateCreation() {
    const pendingLists = pendingListUpdates;
    return (id: string) => {
      if (pendingLists === pendingListUpdates) void lateCreation.trigger(id);
    };
  }

  // Keep dispatched saves ordered even when the receipt cache is reset.
  const memoSaveTails = new Map<string, Promise<unknown>>();
  // A reopened editor can keep the save it started from even after success
  // removes it from the list. A failure keeps the draft available for retry.
  const memoSaves = shallowReactive(new Map<string, MemoSave>());

  // State
  const _initialized = ref(false);
  const records: Ref<ReceiptList[] | null> = ref(null);
  const details: Ref<ReceiptListDetails | null> = ref(null);
  const count = ref<number | null>(null);
  // An older snapshot can still supply rows, but an empty response from
  // before creation cannot clear a failed read made after creation.
  const listLoadFailed = computed(() => lastFailedRead.value > listWriteCutoff.value);
  const currentScope = ref<FetchListOptions['scope']>(undefined);
  const scopeLabel = ref<string | null>(null);
  // `shared` turns true when a second caller joins the request.
  let workspaceEntryRefresh:
    | {
        route: RouteLocationNormalizedLoaded | undefined;
        promise: Promise<void>;
        shared: boolean;
      }
    | undefined;

  // Getters
  // Whether the list has been fetched. Not "init() has run": the auto-init
  // plugin runs init() at store creation, before anything is loaded.
  const isLoaded = computed(() => records.value !== null);
  const recordCount = () => count.value ?? 0;


  function init() {
    if (_initialized.value) return { isLoaded };

    _initialized.value = true;
    return { isLoaded };
  }

  async function loadList(options: FetchListOptions, shouldApply = () => true) {
    const requestId = ++lastListRequestId;
    const config = receiptListRequestConfig(options);
    const markFailed = () => {
      if (!options.silent && shouldApply()) {
        lastFailedRead.value = Math.max(lastFailedRead.value, requestId);
      }
    };

    const pendingLists = pendingListUpdates;
    const updates: PendingListUpdates = { memos: new Map(), burns: [] };
    pendingLists.add(updates);
    let response;
    try {
      response = await $api.get('/api/v3/receipt/recent', config);
    } catch (error) {
      markFailed();
      throw error;
    } finally {
      pendingLists.delete(updates);
    }
    if (!shouldApply()) return;

    const result = gracefulParse(
      responseSchemas.receiptList,
      response.data,
      'ReceiptListResponse'
    );

    // A newer validated snapshot or a reset has already superseded this read.
    if (requestId <= listWriteCutoff.value) return result.ok ? result.data : null;

    if (!result.ok) {
      markFailed();
      // Keep existing rows. On first load the empty fallback lets consumers
      // leave their loading state, but does not confirm an empty list.
      if (records.value === null) {
        records.value = [];
        details.value = {} as ReceiptListDetails;
        count.value = 0;
      }
      return null;
    }

    const validated = result.data;
    listWriteCutoff.value = requestId;
    const rows = mergeSavedMemos(validated.records ?? [], updates.memos);
    const groups = mergeDetailMemos((validated.details ?? {}) as ReceiptListDetails, updates.memos);
    applyBurns(rows, groups, updates.burns);
    records.value = rows;
    details.value = groups;
    count.value = validated.count ?? 0;
    currentScope.value = options.scope;
    scopeLabel.value = validated.details?.scope_label ?? null;

    return validated;
  }

  function fetchList(options: FetchListOptions = {}) {
    return loadList(options);
  }

  /**
   * Load the list unless it is already loaded; `force` reloads it.
   *
   * Gated on `isLoaded`, never on "init() has run": gating on that made this
   * a no-op in the running app (a direct visit to /recent showed an empty list).
   */
  async function refreshRecords(force = false, options: FetchListOptions = {}) {
    if (!force && isLoaded.value) return;

    await fetchList(options);
  }

  // The layout and receipt view can mount in the same navigation. The router
  // supplies a new route object on each navigation, even on a return visit.
  function refreshOnWorkspaceEntry(force = false): Promise<void> {
    if (!force && isLoaded.value) return Promise.resolve();

    const route = router?.currentRoute.value;
    if (workspaceEntryRefresh && workspaceEntryRefresh.route === route) {
      workspaceEntryRefresh.shared = true;
      return workspaceEntryRefresh.promise;
    }

    // A response from an earlier entry must not replace this entry's list.
    const isCurrent = () => workspaceEntryRefresh?.promise === pending;
    const pending: Promise<void> = loadList({}, isCurrent)
      .then(() => undefined)
      .finally(() => {
        if (isCurrent()) workspaceEntryRefresh = undefined;
      });
    workspaceEntryRefresh = { route, promise: pending, shared: false };
    return pending;
  }

  /**
   * The workspace layout's own read of the list, for the header and footer.
   *
   * A list view on the same page shares the request and reports its failure
   * where the person is looking. This call then resolves, so that one failed
   * read is logged and shown once. It rejects when no view shares the request.
   */
  async function refreshForWorkspaceLayout(): Promise<void> {
    const request = refreshOnWorkspaceEntry(true);
    const entry = workspaceEntryRefresh;
    try {
      await request;
    } catch (error) {
      if (!entry?.shared) throw error;
    }
  }

  // Bind a submitted burn to this list's lifetime, independently of the
  // receipt page. A reset (e.g. sign-out) also retires its pending reads.
  function trackBurn(id: string) {
    const pendingLists = pendingListUpdates;
    return (receipt: Receipt) => {
      if (pendingLists !== pendingListUpdates) return;
      const burn: BurnUpdate = {
        identifier: id,
        state: receipt.state,
        burned: receipt.burned,
        is_burned: true,
        is_destroyed: true,
        secret_ttl: receipt.secret_ttl,
        secret_identifier: null,
      };
      for (const updates of pendingLists) updates.burns.push(burn);
      applyBurns(records.value, details.value, [burn]);
    };
  }

  function memoSaveFor(id: string): Readonly<MemoSave> | undefined {
    return memoSaves.get(id);
  }

  function pendingMemoFor(id: string) {
    const edit = memoSaveFor(id);
    return edit?.failed ? undefined : edit?.text;
  }

  function failedMemoFor(id: string) {
    const edit = memoSaveFor(id);
    return edit?.failed ? edit.text : undefined;
  }

  function cachedMemo(id: string) {
    const row = records.value?.find((item) => item.identifier === id || item.key === id);
    return row ? row.memo ?? '' : undefined;
  }

  function updateMemo(id: string, memo: string) {
    const pendingLists = pendingListUpdates;
    const baseline = cachedMemo(id);
    const edit = shallowReactive<MemoSave>({ text: memo, failed: false });
    memoSaves.set(id, edit);
    const dismissReview = () => {
      if (memoSaves.get(id) === edit) memoSaves.delete(id);
    };
    const handleConflict = (error: unknown, current: string | undefined) => {
      const saved = conflictingMemo(error);
      if (saved === undefined) throw error;
      if (pendingLists !== pendingListUpdates) return;

      // A refresh matching the draft cannot confirm a rejected write.
      // Show the conflict without advancing a queued draft's confirmation
      // or replacing a different edit already visible in the list.
      const refreshed = cachedMemo(id);
      if (refreshed === current || refreshed === memo) {
        applyMemo(id, { identifier: id, key: id, memo: saved });
      }
      if (cachedMemo(id) !== memo) edit.dismissReview = dismissReview;
    };
    const save = async () => {
      if (pendingLists !== pendingListUpdates) return;

      // Earlier writes in this queue can advance the baseline (including a
      // normalized memo or a clear). A refresh needs the sender's review.
      const expected = memoSaves.get(id)?.confirmed ?? baseline;
      const current = cachedMemo(id);
      // If the refresh matches this draft, still send it in order. The
      // preceding write may have reached the server after that snapshot.
      if (baseline !== undefined && current !== expected && current !== memo) {
        edit.dismissReview = dismissReview;
        return;
      }

      let response;
      try {
        response = await $api.patch(`/api/v3/receipt/${id}`, { memo, expected_memo: expected });
      } catch (error) {
        return handleConflict(error, current);
      }
      const { data } = response;
      if (pendingLists !== pendingListUpdates) return data;
      const updated = confirmedMemo(data?.record, id, memo);

      // An independent edit may have arrived while this reply was in flight.
      // Only propagate the reply if the list is unchanged or saw our write.
      const refreshed = cachedMemo(id);
      if (refreshed === current || matchesSubmittedMemo(refreshed, memo, updated)) {
        applySavedMemo(id, updated);
      }
      return data;
    };
    const previous = memoSaveTails.get(id);
    const next = previous ? previous.then(save, save) : save();

    memoSaveTails.set(id, next);
    // Only the last save for a receipt settles its state: newer text has
    // already replaced an earlier save, whether that one fails or not.
    const settle = (failed: boolean) => {
      if (memoSaveTails.get(id) !== next) return;
      memoSaveTails.delete(id);
      // After a reset there is no row left to hand the text back to.
      if (failed && pendingLists === pendingListUpdates) edit.failed = true;
      else memoSaves.delete(id);
    };
    return next.then(
      (data) => {
        // Reopen an unsent draft through the usual retry path, without
        // reporting a network failure. The editor compares it to the new memo.
        settle(!!edit.dismissReview);
        return data;
      },
      (error: unknown) => {
        settle(true);
        throw error;
      }
    );
  }

  function applySavedMemo(id: string, updatedRecord: ReceiptMemoUpdate) {
    const latest = memoSaves.get(id);
    if (latest) latest.confirmed = updatedRecord.memo ?? '';
    applyMemo(id, updatedRecord);
  }

  function applyMemo(id: string, updatedRecord: ReceiptMemoUpdate) {
    // Carry the server's memo into list reads that were already pending.
    const savedMemo = { memo: updatedRecord.memo };
    for (const { memos: savedMemos } of pendingListUpdates) {
      savedMemos.set(`id:${id}`, savedMemo);
      savedMemos.set(`key:${id}`, savedMemo);
    }

    updateCachedMemo(records.value, updatedRecord);
    updateCachedMemo(details.value?.pending_receipts, updatedRecord);
    updateCachedMemo(details.value?.revealed_receipts, updatedRecord);
  }

  /**
   * Reset store state to initial values.
   * Implementation of $reset() for setup stores since it's not automatically available.
   */
  function $reset() {
    pendingListUpdates = new Set();
    listWriteCutoff.value = lastListRequestId;
    memoSaves.clear();
    workspaceEntryRefresh = undefined;
    records.value = null;
    details.value = null;
    count.value = null;
    currentScope.value = undefined;
    scopeLabel.value = null;
  }

  return {
    init,

    // State
    records,
    details,
    count,
    listLoadFailed,
    currentScope,
    scopeLabel,

    // Getters
    recordCount,
    isLoaded,

    // Actions
    fetchList,
    refreshRecords,
    refreshOnWorkspaceEntry,
    refreshForWorkspaceLayout,
    updateMemo,
    onLateCreation: lateCreation.on,
    trackLateCreation,
    trackBurn,
    pendingMemoFor,
    memoSaveFor,
    failedMemoFor,
    $reset,
  };
});

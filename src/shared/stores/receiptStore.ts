// src/shared/stores/receiptStore.ts

import { responseSchemas } from '@/schemas/api/v3/responses';
import type { Receipt, ReceiptDetails } from '@/schemas/shapes/v3/receipt';
import { loggingService } from '@/services/logging.service';
import { useApi } from '@/shared/composables/useApi';
import { createError } from '@/shared/composables/useAsyncHandler';
import { useLocalReceiptStore } from '@/shared/stores/localReceiptStore';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import { gracefulParse } from '@/utils/schemaValidation';
import { defineStore, PiniaCustomProperties } from 'pinia';
import { computed, ref } from 'vue';

/**
 * API mode for endpoint selection.
 * - 'authenticated': Uses /api/v3/receipt/* endpoints (requires session)
 * - 'public': Uses /api/v3/guest/receipt/* endpoints (no auth required)
 */
export type ApiMode = 'authenticated' | 'public';

/**
 * Receipt status constants
 *
 * STATE TERMINOLOGY MIGRATION:
 *   'viewed'   -> 'previewed'  (link accessed, confirmation shown)
 *   'received' -> 'revealed'   (secret content decrypted/consumed)
 *
 * Legacy values retained for backward compatibility.
 * @deprecated VIEWED, RECEIVED - use PREVIEWED, REVEALED instead
 */
export const RECEIPT_STATUS = {
  NEW: 'new',
  SHARED: 'shared',
  RECEIVED: 'received',     // @deprecated - use REVEALED
  REVEALED: 'revealed',     // NEW: secret content was revealed
  BURNED: 'burned',
  VIEWED: 'viewed',         // @deprecated - use PREVIEWED
  PREVIEWED: 'previewed',   // NEW: link was accessed
  ORPHANED: 'orphaned',
} as const;


/**
 * Longest a receipt read waits for a burn of the same receipt that is still
 * in flight. The API client sets no request timeout, so without a limit a
 * burn that never answers would keep the receipt page loading.
 */
export const PENDING_BURN_WAIT_MS = 5000;

/** Resolves to true once `settled` does, or to false when the time is up first. */
function settledWithin(settled: Promise<unknown>, ms: number): Promise<boolean> {
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(false), ms);
    void settled.then(() => {
      clearTimeout(timer);
      resolve(true);
    });
  });
}

/**
 * A burn request that failed after its view was left (a later fetch or a
 * reset). The store keeps the newer view's state untouched; the caller still
 * learns that the burn may not have happened. `cause` is the request's error.
 */
export class SupersededBurnError extends Error {
  constructor(cause: unknown) {
    super('The burn request failed after its view was left', { cause });
    this.name = 'SupersededBurnError';
  }
}

function confirmsBurn(key: string, row: Receipt) {
  return (
    !!key &&
    row.identifier === key &&
    row.key === key &&
    row.state === RECEIPT_STATUS.BURNED &&
    row.is_burned &&
    row.is_destroyed
  );
}

/**
 * The receipt after a burn that the server confirmed with no receipt in its
 * answer. Only the values that a burn changes are new. The answer gives no
 * time for the burn, so the time of the answer is used.
 */
function asBurned(row: Receipt): Receipt {
  return {
    ...row,
    state: RECEIPT_STATUS.BURNED,
    // The receipt of a live secret has the state of that secret. The status
    // badge reads it before `state`.
    secret_state: null,
    burned: new Date(),
    is_burned: true,
    is_destroyed: true,
    secret_identifier: null,
    share_path: null,
    share_url: null,
  };
}

/**
 * Reads the answer to a burn. Throws when the answer has no known form, and
 * when an answer with no receipt does not confirm the burn: such an answer
 * has only `success` to do so.
 */
function readBurnAnswer(data: unknown) {
  const result = gracefulParse(responseSchemas.burnSecret, data, 'BurnSecretResponse');
  if (!result.ok) throw new Error('Unable to burn secret. Please try again.');
  const answer = result.data;
  if (!('record' in answer) && !answer.success) {
    throw new Error('Unable to burn secret. Please try again.');
  }
  return answer;
}

/** A burn answer with no receipt: the outcome of the burn and no more. */
type BurnOutcome = Exclude<ReturnType<typeof readBurnAnswer>, { record: unknown }>;

/**
 * Options of a burn.
 */
export interface BurnOptions {
  /**
   * The view has no receipt: the server refuses the receipt to this guest.
   * The store then checks no state before the request, and the server alone
   * decides if the burn is permitted.
   */
  unseen?: boolean;
}

/**
 * Type definition for ReceiptStore.
 */
export type ReceiptStore = {
  // State
  record: Receipt | null;
  details: ReceiptDetails | null;
  apiMode: ApiMode;
  _initialized: boolean;

  // Getters
  isInitialized: boolean;
  canBurn: boolean;

  // Actions
  init: () => { isInitialized: boolean };
  fetch: (key: string) => Promise<void>;
  refreshOutcome: (key: string, options: { passive: boolean }) => Promise<void>;
  burn: (key: string, passphrase?: string, options?: BurnOptions) => Promise<void>;
  setApiMode: (mode: ApiMode) => void;
  $reset: () => void;
} & PiniaCustomProperties;

// Store definition naturally groups related functionality.
// eslint-disable-next-line max-lines-per-function
export const useReceiptStore = defineStore('receipt', () => {
  const $api = useApi();

  // State
  const record = ref<Receipt | null>(null);
  const details = ref<ReceiptDetails | null>(null);
  const _initialized = ref(false);
  const apiMode = ref<ApiMode>('authenticated');
  // The routed views share this store. A later GET or a reset supersedes
  // pending reads and burn responses, even on a remount of the same receipt.
  let fetchVersion = 0;
  // A reset discards the view, but a submitted burn can still change the
  // receipt on the server. Track those requests until they settle.
  const pendingBurns = new Map<string, Set<Promise<unknown>>>();

  /**
   * Returns the appropriate endpoint path based on current API mode.
   * @param path - The path suffix (e.g., '/receipt/abc123')
   * @returns Full endpoint path with correct prefix
   */
  function getEndpoint(path: string): string {
    const prefix = apiMode.value === 'public' ? '/api/v3/guest' : '/api/v3';
    return `${prefix}${path}`;
  }

  /**
   * Sets the API mode for endpoint selection.
   * @param mode - 'authenticated' for /api/v3/receipt/*, 'public' for /api/v3/guest/receipt/*
   */
  function setApiMode(mode: ApiMode) {
    apiMode.value = mode;
  }

  // Getters
  const isInitialized = computed(() => _initialized.value);

  /**
   * Initializes the receipt store.
   * Idempotent - subsequent calls have no effect if already initialized.
   *
   * @returns Object containing initialization status
   */
  function init() {
    if (_initialized.value) return { isInitialized };


    _initialized.value = true;
    return { isInitialized };
  }

  const canBurn = computed((): boolean => {
    if (!record.value) return false;

    // States where secret can still be burned (not yet revealed/consumed)
    const validStates = [
      RECEIPT_STATUS.NEW,
      RECEIPT_STATUS.SHARED,
      RECEIPT_STATUS.VIEWED,     // @deprecated - use PREVIEWED
      RECEIPT_STATUS.PREVIEWED,  // NEW canonical state
    ] as const;

    if (
      record.value.burned ||
      !validStates.includes(record.value.state as (typeof validStates)[number])
    ) {
      return false;
    }

    return true;
  });

  /**
   * Reads a receipt and puts it in the store. Does neither when `isCurrent`
   * says at the time of the answer that the store has moved on.
   */
  async function read(endpoint: string, isCurrent: () => boolean) {
    let response;
    try {
      response = await $api.get(endpoint);
    } catch (error) {
      if (!isCurrent()) return;
      throw error;
    }
    if (!isCurrent()) return;

    // Axios can return a proxy's HTML or plain text as a string on a 2xx.
    // Offer a retry without reporting it as a receipt schema mismatch.
    const result =
      typeof response.data === 'string'
        ? null
        : gracefulParse(responseSchemas.receipt, response.data, 'ReceiptResponse');

    if (!result?.ok) {
      throw new Error('Unable to load receipt. Please try again.');
    }

    record.value = result.data.record;
    details.value = result.data.details ?? null;
    return result.data;
  }

  /**
   * Fetches receipt for given key from API.
   * Validates response against receipt schema using Zod.
   * Updates store state with validated response.
   *
   * @param key - Receipt identifier
   * @throws {ZodError} When response fails schema validation (dev/test only)
   * @throws In production, throws generic error on schema failure after logging
   * @throws {AxiosError} When request fails
   */
  async function fetch(key: string) {
    const endpoint = getEndpoint(`/receipt/${key}`);
    const version = ++fetchVersion;
    const isCurrent = () => version === fetchVersion;

    const pending = pendingBurns.get(key);
    if (!pending) return read(endpoint, isCurrent);

    // Returning to the same receipt before its burn completes could read a
    // still-active link. Wait for the burn, even if it fails, but only for
    // PENDING_BURN_WAIT_MS: after that the read goes ahead and may show the
    // receipt as it was before the burn.
    const burnEnded = Promise.allSettled(pending);
    const inTime = await settledWithin(burnEnded, PENDING_BURN_WAIT_MS);
    if (!isCurrent()) return;

    const result = await read(endpoint, isCurrent);
    if (!inTime && isCurrent()) void readAgainAfter(burnEnded, endpoint, isCurrent);
    return result;
  }

  // Check the outcome without replacing the details: a generated value on
  // screen is absent from subsequent responses. Do not supersede a burn,
  // a navigation or a newer read while waiting for the server.
  async function refreshOutcome(key: string, { passive }: { passive: boolean }) {
    const shown = record.value;
    if (!shown) return;
    const version = fetchVersion;
    const response = await $api
      .get(getEndpoint(`/receipt/${key}`), { timeout: 5000, passive })
      .catch(() => null);
    if (!response || version !== fetchVersion || record.value !== shown) return;

    const result = responseSchemas.receipt.safeParse(response.data);
    if (!result.success) return;
    const latest = result.data.record;
    if (latest.identifier !== shown.identifier) return;
    if (latest.is_revealed || latest.is_burned || latest.is_expired || latest.is_orphaned) {
      record.value = latest;
    }
  }

  /**
   * Reads the receipt once more when a burn that outlasted the wait has ended.
   * The view already shows the receipt, so a failure here is logged and what
   * is on screen stays. A record that changed in the meantime, by a burn from
   * the current view, is newer than this read and stays too.
   */
  async function readAgainAfter(
    burnEnded: Promise<unknown>,
    endpoint: string,
    isCurrent: () => boolean
  ) {
    const shown = record.value;
    const stillShown = () => isCurrent() && record.value === shown;

    await burnEnded;
    if (!stillShown()) return;
    try {
      await read(endpoint, stillShown);
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      loggingService.warn('[ReceiptStore] Receipt not read again after its burn', { reason });
    }
  }

  function trackListBurn(key: string) {
    if (apiMode.value === 'public') {
      const local = useLocalReceiptStore();
      return {
        updateList: () => local.markReceiptBurned(key),
        recheck: () => local.recheckBurn(key),
      };
    }
    // The account's list takes its values from the receipt of the burn.
    const track = useReceiptListStore().trackBurn(key);
    return {
      updateList(row?: Receipt) {
        if (row) track(row);
      },
    };
  }

  /**
   * Takes a burn answer with no receipt: the secret is burned. The view keeps
   * the receipt that it read before, as burned, and takes the details from
   * the answer. An unseen burn has no receipt to keep, and it is not about a
   * receipt that the store may have.
   *
   * @returns The answer, or undefined after another fetch or reset
   */
  function takeBurnOutcome(
    answer: BurnOutcome,
    view: { current: boolean; unseen: boolean },
    updateList: (row?: Receipt) => void
  ) {
    const shown = view.current && !view.unseen ? record.value : null;
    const row = shown ? asBurned(shown) : undefined;
    updateList(row);
    if (row) {
      record.value = row;
      details.value = answer.details;
      return answer;
    }

    return view.current && view.unseen ? answer : undefined;
  }

  /**
   * Burns (destroys) receipt identified by key.
   * Validates current state allows burning via canBurn.
   * Updates store state with validated response.
   *
   * @param key - Receipt identifier
   * @param passphrase - Optional passphrase required for some secrets
   * @param options - `unseen` for a view with no receipt (see BurnOptions)
   * @returns The parsed response, or undefined when the burn succeeded after
   *   another fetch or reset. The response has no `record` for a guest while
   *   the guest receipt route is off: the store then keeps the receipt that
   *   it has, as burned. An `unseen` burn has no receipt to keep.
   * @throws {ApplicationError} When receipt cannot be burned
   * @throws {SupersededBurnError} When the request fails after another fetch
   *   or reset. Its `cause` is the request's error.
   * @throws {ZodError} When response fails schema validation (dev/test only)
   * @throws In production, throws generic error on schema failure after logging
   * @throws {AxiosError} When request fails
   */
  async function burn(key: string, passphrase?: string, options: BurnOptions = {}) {
    if (!options.unseen && !canBurn.value) {
      throw createError('Cannot burn this receipt', 'human', 'error');
    }

    // The POST may still take effect after navigation. Only the view that
    // submitted it should receive its result. A failure is different: the
    // secret may still be active, so it is reported as a SupersededBurnError
    // without changing the state the newer view reads.
    const version = fetchVersion;
    const { updateList, recheck } = trackListBurn(key);
    const request = $api.post(getEndpoint(`/receipt/${key}/burn`), {
      passphrase,
      continue: true,
    });
    const pending = pendingBurns.get(key) ?? new Set<Promise<unknown>>();
    pending.add(request);
    pendingBurns.set(key, pending);
    let answer;
    try {
      answer = readBurnAnswer((await request).data);
    } catch (error) {
      if (version !== fetchVersion) {
        // Back may have refreshed the list before the server handled the POST.
        recheck?.();
        throw new SupersededBurnError(error);
      }
      throw error;
    } finally {
      pending.delete(request);
      if (!pending.size) pendingBurns.delete(key);
    }

    // The answer has no receipt for a guest while the guest receipt route is
    // off. The secret is burned.
    if (!('record' in answer)) {
      const view = { current: version === fetchVersion, unseen: !!options.unseen };
      return takeBurnOutcome(answer, view, updateList);
    }

    // A confirmed burn still belongs to the list after Back. Never write
    // the response into a different receipt page or trust a 2xx alone.
    const row = answer.record;
    if (confirmsBurn(key, row)) updateList(row);
    if (version !== fetchVersion) return;

    record.value = row;
    details.value = answer.details ?? null;

    return answer;
  }

  /**
   * Resets store state to initial values.
   * apiMode is intentionally preserved: it's set by the consuming
   * composable based on auth state, and resetting it here causes a
   * race condition when Vue processes new component setup before
   * old component unmount.
   */
  function $reset() {
    fetchVersion++;
    record.value = null;
    details.value = null;
    _initialized.value = false;
  }

  return {
    // State
    record,
    details,
    apiMode,

    // Getters
    canBurn,

    // Actions
    init,
    fetch,
    refreshOutcome,
    burn,
    setApiMode,
    $reset,
  };
});

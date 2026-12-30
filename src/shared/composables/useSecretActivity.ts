// src/shared/composables/useSecretActivity.ts

/**
 * Offset/limit pager over GET /api/organizations/:extid/secret-activity — the
 * org's secret-access audit trail (#3637).
 *
 * `error` and `validationError` are deliberately kept apart and must NOT
 * collapse into one state:
 *
 *   - error           the request threw (network/HTTP) → error banner + retry.
 *   - validationError the response ARRIVED but failed Zod. Degrading that to
 *                     an empty list would render as the ordinary "no activity
 *                     yet" empty state — on an audit log that is the worst
 *                     possible lie: a broken read contract reads as "nobody
 *                     touched anything". Callers must render it as its own
 *                     contract-mismatch state.
 *
 * They are mutually exclusive by construction — every fetch OUTCOME sets
 * exactly one and clears the other. Deliberately NOT cleared on fetch entry:
 * the current state (error banner, mismatch notice) must stay mounted while a
 * retry is in flight, so the Retry button keeps keyboard focus instead of
 * being unmounted the instant it is clicked (#3637 a11y review).
 */

import {
  secretActivityResponseSchema,
  type SecretActivityActorsMap,
  type SecretActivityEvent,
  type SecretActivityRetention,
} from '@/schemas/api/organizations';
import { classifyError } from '@/schemas/errors';
import { useApi } from '@/shared/composables/useApi';
import { getSecretActivityMaxEvents } from '@/utils/features';
import { gracefulParse } from '@/utils/schemaValidation';
import { computed, ref, type Ref } from 'vue';

/** Server default page size (list_secret_activity.rb DEFAULT_LIMIT). */
const DEFAULT_LIMIT = 50;

/* eslint-disable max-lines-per-function */
export function useSecretActivity(orgExtid: Ref<string>) {
  const $api = useApi();

  const records = ref<SecretActivityEvent[]>([]);
  /**
   * Read-time identity resolution for the current page (details.actors),
   * keyed by full actor objid. Missing key = unresolved actor (removed
   * member / out-of-org) — callers render the bare objid. Defaults to {}
   * so older backend responses without the map still work.
   */
  const actors = ref<SecretActivityActorsMap>({});
  const isLoading = ref(false);
  /** Network/HTTP failure message; null when the last fetch succeeded. */
  const error = ref<string | null>(null);
  /** True when the response arrived but failed schema validation. */
  const validationError = ref(false);
  const offset = ref(0);
  const limit = ref(DEFAULT_LIMIT);
  const total = ref(0);
  /** details.retention from the last response; null for older backends. */
  const retention = ref<SecretActivityRetention | null>(null);

  // Keep the last request separate from the offset of the rows still on screen.
  let requestedOffset = 0;
  let abortController: AbortController | null = null;

  const count = computed(() => records.value.length);
  const hasNext = computed(() => offset.value + count.value < total.value);
  const hasPrev = computed(() => offset.value > 0);
  // Whether older events have been trimmed. The server reports it per
  // partition (details.retention.trimmed): members and guests each have
  // their own cap, so `total` can pass one cap without anything being
  // trimmed. Older backends send no retention; for them, `total` reaching
  // the bootstrap cap (features.secret_activity.max_events, #3990) is the
  // signal. Either way the UI says so rather than imply a complete history.
  const isCapped = computed(
    () => retention.value?.trimmed ?? total.value >= getSecretActivityMaxEvents()
  );

  /** Abort the in-flight request, if any. */
  function abort() {
    if (abortController) {
      abortController.abort();
      abortController = null;
      // The aborted fetch's finally can no longer match its controller, so
      // clear the flag here — otherwise abort-on-unmount leaves it stuck true.
      isLoading.value = false;
    }
  }

  /**
   * Fetch one page at `targetOffset`. Aborts any in-flight request first so
   * rapid paging can't interleave stale responses.
   */
  async function fetchPage(targetOffset: number = offset.value): Promise<void> {
    abort();
    const controller = new AbortController();
    abortController = controller;
    isLoading.value = true;

    try {
      requestedOffset = Math.max(0, targetOffset);
      const url = `/api/organizations/${orgExtid.value}/secret-activity`;
      const params = { offset: requestedOffset, limit: limit.value };
      const readPage = () => $api.get(url, { params, signal: controller.signal });
      const parsePage = (data: unknown) =>
        gracefulParse(secretActivityResponseSchema, data, 'SecretActivityResponse');

      // Check cancellation before parsing, which reports malformed responses.
      let response = await readPage();
      if (controller.signal.aborted) return;
      let result = parsePage(response.data);

      // A concurrent trim can remove the last row between lookup and hydration.
      // Retry once under the same controller before replacing the visible page.
      if (result.ok && result.data.records.length === 0 && result.data.total > 0) {
        response = await readPage();
        if (controller.signal.aborted) return;
        result = parsePage(response.data);
      }

      if (!result.ok) {
        // Contract mismatch: do NOT degrade to an empty list (see header note).
        records.value = [];
        actors.value = {};
        retention.value = null;
        validationError.value = true;
        error.value = null;
        return;
      }

      records.value = result.data.records;
      actors.value = result.data.details.actors ?? {};
      retention.value = result.data.details.retention ?? null;
      total.value = result.data.total;
      // Echo the server's clamped paging values so the range display and
      // next/prev math always agree with what was actually returned.
      offset.value = result.data.details.offset;
      limit.value = result.data.details.limit;
      error.value = null;
      validationError.value = false;
    } catch (err) {
      // A superseded request aborting is not an error state.
      if (controller.signal.aborted) return;
      const classified = classifyError(err);
      error.value = classified.message;
      validationError.value = false;
    } finally {
      if (abortController === controller) {
        abortController = null;
        isLoading.value = false;
      }
    }
  }

  const next = () => fetchPage(offset.value + limit.value);
  const prev = () => fetchPage(Math.max(0, offset.value - limit.value));
  const refresh = () =>
    fetchPage(error.value || validationError.value ? requestedOffset : offset.value);

  return {
    // State
    records,
    actors,
    isLoading,
    error,
    validationError,
    offset,
    limit,
    total,
    count,
    retention,

    // Derived
    hasNext,
    hasPrev,
    isCapped,

    // Actions
    fetchPage,
    next,
    prev,
    refresh,
    abort,
  };
}

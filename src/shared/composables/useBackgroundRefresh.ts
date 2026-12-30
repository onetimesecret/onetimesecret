// src/shared/composables/useBackgroundRefresh.ts

import { loggingService } from '@/services/logging.service';
import { onBeforeUnmount, onMounted } from 'vue';

/** How often a visible tab refreshes on its own. */
export const BACKGROUND_REFRESH_INTERVAL_MS = 5 * 60 * 1000;

/** Minimum gap between two background refreshes (rapid tab switching). */
export const BACKGROUND_REFRESH_THROTTLE_MS = 5000;

export interface BackgroundRefreshOptions {
  intervalMs?: number;
  throttleMs?: number;
}

/**
 * Keeps a list fresh while nobody is touching it: every `intervalMs` while the
 * tab is visible, and once when the tab becomes visible again. A hidden tab
 * sends nothing; the visibility change catches it up.
 *
 * Neither trigger is a person acting in the app, so `refresh` MUST make its
 * request passive (`{ passive: true }`, see src/types/declarations/axios.d.ts)
 * or the refreshes keep an unattended session alive (RISK-2026-09-19-04). The
 * callers' `refreshInBackground()` helpers do that; pass one of those, never
 * the function a button calls.
 *
 * Failures are swallowed: nobody initiated the request, so there is nothing to
 * tell them. A session that ended is handled by the API client, not here.
 *
 * Call `start()` once the initial, user-initiated load is done. If the user
 * returned during that load or a background read, refresh once when the
 * request and throttle window have both finished, if still visible.
 * Once `stop()` has run (explicitly or via
 * `onBeforeUnmount`), any subsequent `start()` is a no-op: this protects
 * callers whose `onMounted` awaits complete after the component has been
 * torn down (Vue does not await async `onMounted` before unmount).
 */
export function useBackgroundRefresh(
  refresh: () => Promise<unknown>,
  options: BackgroundRefreshOptions = {}
) {
  const intervalMs = options.intervalMs ?? BACKGROUND_REFRESH_INTERVAL_MS;
  const throttleMs = options.throttleMs ?? BACKGROUND_REFRESH_THROTTLE_MS;

  let timer: number | null = null;
  let pendingReturn = false;
  let returnTimer: number | null = null;
  let lastRun = 0;
  // A refresh may outlast the throttle window (slow network, backpressure).
  // Without this guard a visibility-change or a second interval tick could
  // start a second request while the first is still open; if their responses
  // arrive out of order, the older one would overwrite newer data.
  let inFlight = false;
  // Once stopped (explicitly or via onBeforeUnmount), a later start() or an
  // in-flight run() continuation must not resurrect the interval/listener or
  // mutate caller state. This guards async `onMounted` callers that call
  // start() after the component has already unmounted.
  let stopped = false;

  const run = async () => {
    if (stopped || timer === null || inFlight || document.visibilityState !== 'visible') return;

    const now = Date.now();
    const remaining = throttleMs - (now - lastRun);
    if (remaining > 0) {
      // Only a tab return needs a follow-up. Never queue missed interval ticks.
      if (pendingReturn && returnTimer === null) {
        returnTimer = window.setTimeout(() => {
          returnTimer = null;
          if (pendingReturn) void run();
        }, remaining);
      }
      return;
    }
    pendingReturn = false;
    lastRun = now;

    inFlight = true;
    try {
      await refresh();
    } catch (error) {
      loggingService.debug('[useBackgroundRefresh] refresh failed', { error });
    } finally {
      inFlight = false;
      if (pendingReturn) void run();
    }
  };

  const onVisibilityChange = () => {
    pendingReturn = document.visibilityState === 'visible';
    if (pendingReturn) void run();
  };

  const stop = () => {
    if (timer !== null) {
      window.clearInterval(timer);
      timer = null;
    }
    if (returnTimer !== null) window.clearTimeout(returnTimer);
    document.removeEventListener('visibilitychange', onVisibilityChange);
    stopped = true;
  };

  const start = () => {
    if (stopped) return;
    if (timer !== null) window.clearInterval(timer);
    timer = window.setInterval(run, intervalMs);
    if (pendingReturn) void run();
  };

  onMounted(() => {
    if (!stopped) document.addEventListener('visibilitychange', onVisibilityChange);
  });
  onBeforeUnmount(stop);

  return { start, stop };
}

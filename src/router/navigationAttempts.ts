import type { RouteLocation, RouteLocationNormalized, Router } from 'vue-router';

interface NavigationState {
  sequence: number;
  pending: WeakSet<RouteLocation> | null;
}
const attempts = new WeakMap<Router, NavigationState>();

/** An action started during a navigation cannot own a later redirect. */
export function navigationAttempt(router: Router): number | null {
  const state = attempts.get(router);
  return state?.pending ? null : state?.sequence ?? 0;
}

/**
 * Observe navigation before an async guard can delay the route change.
 * A redirect from an earlier action must yield even if that change is cancelled.
 */
export function watchNavigationAttempts(router: Router): void {
  if (attempts.has(router)) return;
  const state: NavigationState = { sequence: 0, pending: null };
  attempts.set(router, state);

  router.beforeEach(to => {
    state.sequence++;
    // A redirect back to the current location can finish without another
    // beforeEach. Match the original attempt without retaining its URL.
    state.pending = new WeakSet([to.redirectedFrom ?? to]);
  });
  const settle = (to: RouteLocationNormalized) => {
    if (state.pending?.has(to.redirectedFrom ?? to)) state.pending = null;
  };
  router.afterEach(settle);
  router.onError((_error, to) => settle(to));
}

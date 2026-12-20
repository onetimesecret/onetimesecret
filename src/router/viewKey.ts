// src/router/viewKey.ts

import type { RouteLocationNormalizedLoaded } from 'vue-router';

type ViewKeyRoute = Pick<
  RouteLocationNormalizedLoaded,
  'fullPath' | 'hash' | 'matched' | 'meta' | 'params' | 'query'
>;

/**
 * Key for the routed view in App.vue.
 *
 * By default the key is the route's fullPath, so every navigation mounts a
 * fresh component instance (App.vue avoids keep-alive for the same reason).
 * A route can name params in `meta.keepMountedAcrossParams`. Those params are
 * left out of the key, so a navigation that changes only them keeps the
 * mounted instance. That instance must then react to the change itself
 * (watch route.params). Route guards still run on such a navigation; only
 * the remount is skipped. A route can also select the query keys that
 * require a remount with `meta.viewKeyQuery`, ignoring hash changes.
 */
export function routeViewKey(route: ViewKeyRoute): string {
  const kept = route.meta?.keepMountedAcrossParams;
  const queryKeys = route.meta?.viewKeyQuery;
  if (!kept?.length && !queryKeys) return route.fullPath;

  const params = Object.fromEntries(
    Object.entries(route.params).filter(([name]) => !kept?.includes(name))
  );
  const query = queryKeys
    ? Object.fromEntries(queryKeys.map(name => [name, route.query[name]]))
    : route.query;
  return JSON.stringify([
    route.matched.map((record) => record.path),
    params,
    query,
    queryKeys ? '' : route.hash,
  ]);
}

/**
 * True when a navigation changes the URL but keeps the routed view mounted,
 * i.e. only URL parts excluded from the view key changed.
 */
export function keepsRoutedView(to: ViewKeyRoute, from: ViewKeyRoute): boolean {
  return to.fullPath !== from.fullPath && routeViewKey(to) === routeViewKey(from);
}

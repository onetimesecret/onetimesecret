// src/utils/url.ts

import type { RouterHistory } from 'vue-router';

/**
 * Infer if a URL is external based on scheme.
 * Returns true for http:// and https:// URLs, false for relative paths and other schemes.
 */
export const isExternalUrl = (url: string): boolean => /^https?:\/\//i.test(url);

/**
 * `location` (a path with its query and hash, as the router writes it)
 * without the named query param. Null when it carries no such param.
 *
 * Split by hand, not with `new URL(location, origin)`: a path that begins
 * with `//` would be read as a host there.
 */
const withoutQueryParam = (location: string, name: string): string | null => {
  const hashAt = location.indexOf('#');
  const hash = hashAt === -1 ? '' : location.slice(hashAt);
  const beforeHash = hashAt === -1 ? location : location.slice(0, hashAt);
  const queryAt = beforeHash.indexOf('?');
  if (queryAt === -1) return null;

  const params = new URLSearchParams(beforeHash.slice(queryAt + 1));
  if (!params.has(name)) return null;
  params.delete(name);

  const search = params.toString();
  return `${beforeHash.slice(0, queryAt)}${search ? `?${search}` : ''}${hash}`;
};

/**
 * Removes one query param from the current history entry, in place.
 *
 * For a param the page has already read and that should not stay visible or
 * be acted on again: a one-shot notice, or a key that works as a credential.
 * The caller keeps the value in memory if it still needs it.
 *
 * Not a router navigation (router.replace): App.vue keys <router-view> by
 * $route.fullPath, so a navigation that drops the param would remount the
 * view and discard the state it built from it. The route object is left as
 * it is.
 *
 * The param is taken out of three places:
 * - the router's history (`router.options.history`). It keeps its own copy
 *   of the current location and, on the next push, writes that copy into the
 *   new entry's state as `back`. On web history its `replace` also rewrites
 *   the address bar and the entry's state;
 * - the address bar, where the router's history does not own it (memory
 *   history, or a location the two disagree on);
 * - `state.current` of the entry, which Vue Router writes back as the
 *   entry's URL when it saves the entry on the next push.
 */
export const stripQueryParam = (name: string, routerHistory: RouterHistory): void => {
  if (typeof window === 'undefined') return;

  const routerLocation = withoutQueryParam(routerHistory.location, name);
  if (routerLocation !== null) routerHistory.replace(routerLocation);

  const url = new URL(window.location.href);
  if (!url.searchParams.has(name)) return;
  url.searchParams.delete(name);

  let state = window.history.state;
  if (typeof state?.current === 'string' && state.current.startsWith('/')) {
    const current = withoutQueryParam(state.current, name);
    if (current !== null) state = { ...state, current };
  }

  window.history.replaceState(state, '', `${url.pathname}${url.search}${url.hash}`);
};

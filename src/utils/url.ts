// src/utils/url.ts

/**
 * Infer if a URL is external based on scheme.
 * Returns true for http:// and https:// URLs, false for relative paths and other schemes.
 */
export const isExternalUrl = (url: string): boolean => /^https?:\/\//i.test(url);

/**
 * Removes one query param from the address bar, in place.
 *
 * For a param the page has already read and that should not stay visible or
 * be acted on again: a one-shot notice, or a key that works as a credential.
 * The caller keeps the value in memory if it still needs it.
 *
 * Uses window.history.replaceState and not router.replace: App.vue keys
 * <router-view> by $route.fullPath, so a router navigation that drops the
 * param would remount the view and discard the state it built from it. The
 * route object is left as it is.
 */
export const stripQueryParam = (name: string): void => {
  if (typeof window === 'undefined') return;

  const url = new URL(window.location.href);
  if (!url.searchParams.has(name)) return;
  url.searchParams.delete(name);

  // Vue Router writes state.current back as this entry's URL when it saves the
  // entry on the next push. Clean that copy too, or Back would bring the
  // param back.
  let state = window.history.state;
  if (typeof state?.current === 'string' && state.current.startsWith('/')) {
    const current = new URL(state.current, url.origin);
    current.searchParams.delete(name);
    state = { ...state, current: `${current.pathname}${current.search}${current.hash}` };
  }

  window.history.replaceState(state, '', `${url.pathname}${url.search}${url.hash}`);
};

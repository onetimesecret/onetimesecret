// src/tests/utils/failedChunk.ts

import { handlePreloadError } from '@/utils/preloadError';

/**
 * A lazy route component whose file is missing, as after a deployment. Vite's
 * helper dispatches `vite:preloadError`, which goes through the app's own
 * handler here, and then rejects the import with the error on the event.
 * `reload` stands in for window.location.reload().
 *
 * The handler reloads once per minute per tab: clear sessionStorage before
 * each test that expects a reload, or its absence.
 */
export function failedChunk(reload: () => void): () => Promise<never> {
  return () => {
    const error = new TypeError('Failed to fetch dynamically imported module');
    const event = new Event('vite:preloadError', { cancelable: true });
    handlePreloadError(Object.assign(event, { payload: error }), { reload });
    return Promise.reject(error);
  };
}

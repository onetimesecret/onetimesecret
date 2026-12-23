// src/shared/utils/confirmationPage.ts

import { withoutChunkReload } from '@/utils/preloadError';
import type { RouteLocationRaw, Router } from 'vue-router';

/**
 * Opens the page that confirms a submission, and answers whether it opened.
 * When it did not (its file is missing after a deployment, a guard failed or
 * redirected, or the sender went to another page meanwhile) the caller has to
 * say that the submission succeeded: by then the form is empty, and a sender
 * who is not told may submit again. For the same reason a missing file does
 * not reload the form here.
 */
export async function openConfirmationPage(
  router: Router,
  page: RouteLocationRaw
): Promise<boolean> {
  try {
    const failure = await withoutChunkReload(() => router.push(page));
    // A guard that redirects opens another page, and the router reports no failure.
    return !failure && !router.currentRoute.value.redirectedFrom;
  } catch {
    // The router reports the navigation error; the submission did not fail.
    return false;
  }
}

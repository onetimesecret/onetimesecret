// src/shared/composables/useDomainNotFoundRedirect.ts

import { getCurrentScope } from 'vue';
import { useRouter } from 'vue-router';

// Capture the editor's scope during setup. A request can finish after the
// user leaves the editor and starts a draft on another page.
export function useDomainNotFoundRedirect() {
  const scope = getCurrentScope();
  const router = useRouter();

  return () => {
    if (scope?.active === false) return;
    return router.push({ name: 'NotFound' });
  };
}

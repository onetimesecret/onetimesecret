// src/shared/composables/useAuthRegions.ts

import { useProductIdentity } from '@/shared/stores/identityStore';
import { useJurisdictionDisplayNames, useJurisdictionStore } from '@/shared/stores/jurisdictionStore';
import { computed } from 'vue';

/** Offer regional account navigation only on a multi-region site's own domain. */
export function useAuthRegions() {
  const identity = useProductIdentity();
  const store = useJurisdictionStore();
  const { currentJurisdictionWithDisplayName, jurisdictionsWithDisplayName } =
    useJurisdictionDisplayNames();

  return computed(() => {
    const current = currentJurisdictionWithDisplayName.value;
    if (!store.enabled || identity.isCustom || !current || current.enabled === false) return null;

    const others = jurisdictionsWithDisplayName.value.filter(
      (region) =>
        region.enabled !== false &&
        region.identifier !== current.identifier &&
        region.domain &&
        region.domain !== current.domain
    );

    // Older US visitors may have signed up on the EU site automatically.
    if (current.identifier.toUpperCase() === 'US') {
      const eu = others.findIndex((region) => region.identifier.toUpperCase() === 'EU');
      if (eu > 0) others.unshift(...others.splice(eu, 1));
    }

    return others.length ? { current, others } : null;
  });
}

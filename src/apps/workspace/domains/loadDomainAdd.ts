// src/apps/workspace/domains/loadDomainAdd.ts

export const loadDomainAdd = () => import('./DomainAdd.vue');

export function preloadDomainAdd(): void {
  // Navigation owns error handling and can retry a failed speculative load.
  void loadDomainAdd().catch(() => undefined);
}

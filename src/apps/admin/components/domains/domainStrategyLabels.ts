// src/apps/admin/components/domains/domainStrategyLabels.ts

/**
 * i18n keys for the human names of the domain validation strategies, keyed by
 * the canonical name the server sends (`Features::STRATEGY_ALIASES` values).
 * Returns a key rather than a string, like `verifyOutcomeNotice`, so callers
 * translate with their own `t` and an unknown name can fall back to itself.
 */
const STRATEGY_LABEL_KEYS: ReadonlyMap<string, string> = new Map([
  ['approximated', 'web.admin.domains.validation.strategies.approximated'],
  ['caddy_on_demand', 'web.admin.domains.validation.strategies.caddy_on_demand'],
  ['passthrough', 'web.admin.domains.validation.strategies.passthrough'],
]);

/** The label key for a canonical strategy name, or null for an unknown one. */
export function strategyLabelKey(name: string | null | undefined): string | null {
  if (!name) return null;
  return STRATEGY_LABEL_KEYS.get(name) ?? null;
}

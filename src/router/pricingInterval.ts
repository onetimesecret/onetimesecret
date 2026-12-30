import type { RouteLocationNormalized } from 'vue-router';

/** The public cards and the signed-in Plans redirect must agree on deep links. */
export function pricingInterval(route: RouteLocationNormalized) {
  const raw = route.params.interval ?? route.query.interval;
  const interval = Array.isArray(raw) ? raw[0] : raw;
  if (!interval) return undefined;

  return ['year', 'yearly', 'annual'].includes(interval.toLowerCase()) ? 'yearly' : 'monthly';
}

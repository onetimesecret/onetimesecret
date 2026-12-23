// src/apps/admin/utils/verifyOutcomeNotice.ts

import type { ColonelDomainVerifyDetails } from '@/schemas/api/internal/responses/colonel-domains';

/**
 * The operator notification for a colonel domain verify, chosen once here
 * instead of at each of the three call sites (domains list, org panel, domain
 * detail).
 *
 * `current_state` alone misleads for the TXT outcomes below, so `dns_outcome`
 * wins when it names one of them. The first two leave `verified` untouched;
 * the third withdraws it without the DNS check ever having failed:
 *
 *   - `indeterminate`         the DNS check produced no answer
 *   - `override_held`         the TXT check failed but an operator override holds
 *   - `confirmation_expired`  no answer for longer than the confirmation window
 *
 * `skipped` comes before those: a domain without an organization is not
 * checked, and running the check again does not change that. Next is
 * `persisted: false`: the result was not saved, so neither the outcome nor the
 * state says where the domain stands.
 *
 * Everything else maps from the post-verify state; unknown states fall back to
 * `done`.
 */
const STATE_MESSAGE_KEYS: Record<string, string> = {
  verified: 'web.admin.domains.verify.success.verified',
  resolving: 'web.admin.domains.verify.success.resolving',
  pending: 'web.admin.domains.verify.success.pending',
  unverified: 'web.admin.domains.verify.success.unverified',
};

const OUTCOME_MESSAGE_KEYS: Record<string, string> = {
  indeterminate: 'web.admin.domains.verify.success.indeterminate',
  override_held: 'web.admin.domains.verify.success.overrideHeld',
  confirmation_expired: 'web.admin.domains.verify.success.confirmationExpired',
};

export interface VerifyOutcomeNotice {
  messageKey: string;
  severity: 'success' | 'info' | 'warning';
}

export function verifyOutcomeNotice(
  details: ColonelDomainVerifyDetails | null | undefined
): VerifyOutcomeNotice {
  if (details?.dns_outcome === 'skipped') {
    return { messageKey: 'web.admin.domains.verify.success.skipped', severity: 'warning' };
  }

  if (details?.persisted === false) {
    return { messageKey: 'web.admin.domains.verify.success.notSaved', severity: 'warning' };
  }

  const outcomeKey = OUTCOME_MESSAGE_KEYS[details?.dns_outcome ?? ''];
  if (outcomeKey) return { messageKey: outcomeKey, severity: 'warning' };

  const state = details?.current_state ?? '';
  return {
    messageKey: STATE_MESSAGE_KEYS[state] ?? 'web.admin.domains.verify.success.done',
    severity: state === 'verified' ? 'success' : 'info',
  };
}

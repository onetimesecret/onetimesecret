// src/tests/shared/utils/domainVerifyNotice.spec.ts

import { customDomainDetailsSchema as domainsApiDetailsSchema } from '@/schemas/api/domains/responses/domains';
import { customDomainDetailsSchema } from '@/schemas/api/v3/responses/domains';
import { domainVerifyNotice, noticeOutdatedBy } from '@/shared/utils/domainVerifyNotice';
import { describe, expect, it } from 'vitest';

const COMPLETED = {
  messageKey: 'web.domains.verify_outcome.check_complete',
  severity: 'success',
};
const INCOMPLETE = { messageKey: 'web.domains.verify_outcome.indeterminate', severity: 'warning' };
const RECORD_NOT_FOUND = {
  messageKey: 'web.domains.verify_outcome.record_not_found',
  severity: 'info',
};

const ACTIVE = { messageKey: 'web.domains.verify_outcome.active', severity: 'success' };
const OWNERSHIP_VERIFIED = {
  messageKey: 'web.domains.verify_outcome.ownership_verified',
  severity: 'info',
};
const ROUTING_PENDING = {
  messageKey: 'web.domains.verify_outcome.routing_pending',
  severity: 'info',
};

describe('domainVerifyNotice', () => {
  // Green only for a live domain. Ownership alone is info, so the notice does
  // not contradict a "DNS incorrect" badge or an inactive certificate.
  it.each([
    [true, true, true, ACTIVE],
    [true, true, false, OWNERSHIP_VERIFIED],
    [true, false, true, ROUTING_PENDING],
    [true, false, false, ROUTING_PENDING],
    [false, true, true, OWNERSHIP_VERIFIED],
    [false, false, false, ROUTING_PENDING],
  ])('reports verified=%s, resolving=%s and TLS=%s as %o', (verified, resolving, has_ssl, expected) => {
    const domain = { verified, resolving, vhost: { has_ssl } };
    expect(domainVerifyNotice({ dns_outcome: 'validated' }, domain)).toEqual(expected);
  });

  // The rc2 report: the TXT record matched, the domain does not point at us
  // yet. The notice says so instead of reading as finished.
  it('ownership verified while routing is pending: says routing is pending, not success', () => {
    const domain = { verified: true, resolving: false, vhost: null };
    const notice = domainVerifyNotice({ dns_outcome: 'validated' }, domain);

    expect(notice).toEqual(ROUTING_PENDING);
    expect(notice.severity).not.toBe('success');
  });

  it('a validated outcome without a record says only that ownership is verified', () => {
    expect(domainVerifyNotice({ dns_outcome: 'validated' })).toEqual(OWNERSHIP_VERIFIED);
  });

  // has_ssl can be carried from an earlier probe while the current one could
  // not confirm TLS. Ownership is what this check confirmed.
  it('a carried certificate with an inconclusive probe reads as ownership verified', () => {
    const domain = { verified: true, resolving: true, vhost: { has_ssl: true, ssl_inconclusive: true } };
    expect(domainVerifyNotice({ dns_outcome: 'validated' }, domain)).toEqual(OWNERSHIP_VERIFIED);
  });

  it('a failed status fetch cannot confirm TLS using the previously stored certificate', () => {
    const domain = {
      verified: true,
      resolving: true,
      vhost: { has_ssl: true },
      vhost_fetch_failed_at: 1765692010,
    };

    expect(domainVerifyNotice({ dns_outcome: 'validated' }, domain)).toEqual({
      messageKey: 'web.domains.verify_outcome.ownership_verified',
      severity: 'success',
    });
  });

  it.each(['indeterminate', 'confirmation_expired'])(
    '%s reads as "could not complete the check", not as a missing record',
    (dns_outcome) => {
      const notice = domainVerifyNotice({ dns_outcome, dns_indeterminate: true });

      expect(notice).toEqual(INCOMPLETE);
      expect(notice).not.toEqual(RECORD_NOT_FOUND);
    }
  );

  it.each(['failed', 'override_held'])('%s reads as "record not found"', (dns_outcome) => {
    expect(domainVerifyNotice({ dns_outcome, dns_indeterminate: false })).toEqual(
      RECORD_NOT_FOUND
    );
  });

  it('an outcome this client does not know still honours dns_indeterminate', () => {
    expect(domainVerifyNotice({ dns_outcome: 'something_new', dns_indeterminate: true })).toEqual(
      INCOMPLETE
    );
  });

  it.each([null, undefined, {}])('falls back to the neutral text without an outcome (%s)', (d) => {
    expect(domainVerifyNotice(d)).toEqual(COMPLETED);
  });
});

// The background monitor keeps checking after a manual verify; a notice that
// says the domain is not live yet goes out of date when it becomes live.
describe('noticeOutdatedBy', () => {
  const live = { verified: true, resolving: true, vhost: { has_ssl: true } };
  const resolvingNoTls = { verified: true, resolving: true, vhost: { has_ssl: false } };
  const notResolving = { verified: true, resolving: false, vhost: null };

  it.each([
    ['routing pending', ROUTING_PENDING, notResolving, false],
    ['routing pending', ROUTING_PENDING, resolvingNoTls, true],
    ['routing pending', ROUTING_PENDING, live, true],
    ['ownership verified', OWNERSHIP_VERIFIED, resolvingNoTls, false],
    ['ownership verified', OWNERSHIP_VERIFIED, live, true],
    ['record not found', RECORD_NOT_FOUND, live, false],
    ['could not tell', INCOMPLETE, live, false],
    ['active', ACTIVE, live, false],
  ])('%s against %o: %s', (_label, notice, domain, expected) => {
    expect(noticeOutdatedBy(notice as never, domain)).toBe(expected);
  });

  it('nothing to judge without a notice or a domain', () => {
    expect(noticeOutdatedBy(null, live)).toBe(false);
    expect(noticeOutdatedBy(ROUTING_PENDING as never, null)).toBe(false);
  });
});

// The verify response is parsed with these schemas before it reaches the
// notice; a stripped field would silently turn every outcome into the fallback.
describe.each([
  ['v3', customDomainDetailsSchema],
  ['domains API', domainsApiDetailsSchema],
])('customDomainDetailsSchema (%s)', (_label, schema) => {
  it('keeps the TXT outcome fields', () => {
    const parsed = schema.parse({
      cluster: { type: 'caddy_on_demand', validation_strategy: 'caddy_on_demand' },
      dns_outcome: 'indeterminate',
      dns_indeterminate: true,
    });

    expect(parsed.dns_outcome).toBe('indeterminate');
    expect(parsed.dns_indeterminate).toBe(true);
  });

  it('keeps the dns_target fields of the cluster', () => {
    const parsed = schema.parse({
      cluster: {
        type: 'caddy_on_demand',
        validation_strategy: 'caddy_on_demand',
        dns_target_host: 'edge.example.net',
        dns_target_ip: '198.51.100.7',
      },
    });

    expect(parsed.cluster?.dns_target_host).toBe('edge.example.net');
    expect(parsed.cluster?.dns_target_ip).toBe('198.51.100.7');
  });

  it('keeps the issuance event status', () => {
    expect(schema.parse({ certificate_obtained_since_probe: true })).toEqual({
      certificate_obtained_since_probe: true,
    });
  });

  it.each([1765692010, null])('keeps the TXT confirmation time (%s)', (confirmedAt) => {
    expect(schema.parse({ txt_ownership_confirmed_at: confirmedAt })).toEqual({
      txt_ownership_confirmed_at: confirmedAt,
    });
  });

  it('accepts a response without them (GET and list responses)', () => {
    const parsed = schema.parse({ cluster: null });

    expect(parsed.dns_outcome).toBeUndefined();
    expect(parsed.dns_indeterminate).toBeUndefined();
  });

  it('does not reject an outcome added server-side', () => {
    expect(schema.safeParse({ dns_outcome: 'something_new' }).success).toBe(true);
  });
});

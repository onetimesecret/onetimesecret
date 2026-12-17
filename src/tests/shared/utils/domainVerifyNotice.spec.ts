// src/tests/shared/utils/domainVerifyNotice.spec.ts

import { customDomainDetailsSchema as domainsApiDetailsSchema } from '@/schemas/api/domains/responses/domains';
import { customDomainDetailsSchema } from '@/schemas/api/v3/responses/domains';
import { domainVerifyNotice } from '@/shared/utils/domainVerifyNotice';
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

describe('domainVerifyNotice', () => {
  it.each([
    [true, true, true, 'active'],
    [true, true, false, 'ownership_verified'],
    [true, false, true, 'ownership_verified'],
    [false, true, true, 'ownership_verified'],
  ])('reports verified=%s, resolving=%s and TLS=%s as %s', (verified, resolving, has_ssl, outcome) => {
    const domain = { verified, resolving, vhost: { has_ssl } };
    expect(domainVerifyNotice({ dns_outcome: 'validated' }, domain)).toEqual({
      messageKey: `web.domains.verify_outcome.${outcome}`,
      severity: 'success',
    });
  });

  // has_ssl can be carried from an earlier probe while the current one could
  // not confirm TLS. Ownership is what this check confirmed.
  it('a carried certificate with an inconclusive probe reads as ownership verified', () => {
    const domain = { verified: true, resolving: true, vhost: { has_ssl: true, ssl_inconclusive: true } };
    expect(domainVerifyNotice({ dns_outcome: 'validated' }, domain)).toEqual({
      messageKey: 'web.domains.verify_outcome.ownership_verified',
      severity: 'success',
    });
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

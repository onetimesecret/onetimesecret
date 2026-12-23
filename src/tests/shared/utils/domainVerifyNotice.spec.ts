// src/tests/shared/utils/domainVerifyNotice.spec.ts

import { customDomainDetailsSchema as domainsApiDetailsSchema } from '@/schemas/api/domains/responses/domains';
import { customDomainDetailsSchema } from '@/schemas/api/v3/responses/domains';
import { domainVerifyNotice, noticeOutdatedBy } from '@/shared/utils/domainVerifyNotice';
import { formatDisplayDateTime } from '@/utils/format';
import { describe, expect, it } from 'vitest';

const COMPLETED = {
  messageKey: 'web.domains.verify_outcome.check_complete',
  severity: 'success',
};
const INCOMPLETE = { messageKey: 'web.domains.verify_outcome.indeterminate', severity: 'warning' };
const NOT_SAVED = { messageKey: 'web.domains.verify_outcome.not_saved', severity: 'warning' };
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
  toastKey: 'web.domains.verify_outcome.routing_pending_short',
  severity: 'info',
};
const CERTIFICATE_PENDING = {
  messageKey: 'web.domains.verify_outcome.certificate_pending',
  toastKey: 'web.domains.verify_outcome.certificate_pending_short',
  severity: 'info',
};

const validated = { dns_outcome: 'validated' };
const nowSeconds = () => Math.floor(Date.now() / 1000);

// The states the status badge (useDomainStatus) shows for a verified domain.
const live = { verified: true, vhost: { status: 'ACTIVE_SSL', has_ssl: true, is_resolving: true } };
const proxied = {
  verified: true,
  vhost: { status: 'ACTIVE_SSL_PROXIED', has_ssl: true, is_resolving: false },
};
const dnsIncorrect = {
  verified: true,
  vhost: { status: 'DNS_INCORRECT', has_ssl: false, is_resolving: false },
};
const pendingSsl = {
  verified: true,
  vhost: { status: 'PENDING_SSL', has_ssl: false, is_resolving: true },
};
const certificateFailed = {
  ...pendingSsl,
  certificate_issuance_failure: { reason: 'caa', failed_at: nowSeconds() },
};
const noStatusYet = { verified: true, vhost: null };
const probeFailed = {
  verified: true,
  vhost: { status: 'DNS_INCORRECT', has_ssl: false, is_resolving: false },
  vhost_fetch_failed_at: nowSeconds() - 60,
};
const inconclusiveSsl = {
  verified: true,
  vhost: { status: 'ACTIVE_SSL', has_ssl: true, ssl_inconclusive: true, is_resolving: true },
};
const unverifiedButServing = { verified: false, vhost: { status: 'ACTIVE_SSL', has_ssl: true } };

describe('domainVerifyNotice', () => {
  // A validated TXT record proves ownership; the rest of the notice follows the
  // same signals as the badge, so the two never disagree. Green only for live.
  it.each([
    ['live', live, ACTIVE],
    ['live behind another proxy', proxied, ACTIVE],
    ['DNS incorrect', dnsIncorrect, ROUTING_PENDING],
    ['certificate pending', pendingSsl, CERTIFICATE_PENDING],
    ['certificate issuance failed', certificateFailed, OWNERSHIP_VERIFIED],
    ['no status yet', noStatusYet, OWNERSHIP_VERIFIED],
    ['status fetch failed recently', probeFailed, OWNERSHIP_VERIFIED],
    ['TLS not confirmed by the current probe', inconclusiveSsl, OWNERSHIP_VERIFIED],
    ['serving but not verified', unverifiedButServing, OWNERSHIP_VERIFIED],
  ])('%s', (_label, domain, expected) => {
    expect(domainVerifyNotice(validated, domain as never)).toEqual(expected);
  });

  // The rc2 report: the TXT record matched, the domain does not point at us
  // yet. The notice says so instead of reading as finished.
  it('ownership verified while DNS is incorrect: says routing is pending, not success', () => {
    const notice = domainVerifyNotice(validated, dnsIncorrect as never);

    expect(notice).toEqual(ROUTING_PENDING);
    expect(notice.severity).not.toBe('success');
  });

  // A host fronted by another proxy does not resolve to us directly; that is
  // its normal live state, not a DNS problem.
  it('a proxied live domain is not told to fix its DNS', () => {
    expect(domainVerifyNotice(validated, proxied as never)).toEqual(ACTIVE);
  });

  // A status fetch that failed is "could not tell"; it never says to change DNS.
  it('a status fetch that failed outside the freshness window no longer counts', () => {
    const old = { ...probeFailed, vhost_fetch_failed_at: nowSeconds() - 7 * 60 * 60 };
    expect(domainVerifyNotice(validated, old as never)).toEqual(ROUTING_PENDING);
  });

  it('a validated outcome without a record says only that ownership is verified', () => {
    expect(domainVerifyNotice(validated)).toEqual(OWNERSHIP_VERIFIED);
  });

  it('a failed status fetch cannot confirm TLS using the previously stored certificate', () => {
    const domain = {
      verified: true,
      resolving: true,
      vhost: { status: 'ACTIVE_SSL', has_ssl: true },
      vhost_fetch_failed_at: nowSeconds() - 60,
    };

    expect(domainVerifyNotice({ dns_outcome: 'validated' }, domain)).toEqual(OWNERSHIP_VERIFIED);
  });

  // Within the cooldown after a failed first issuance the check makes no TLS
  // handshake, so it asks for no new certificate.
  describe('a check that left the TLS handshake out', () => {
    const retryAt = 1_800_000_720;
    const skipped = { ...validated, tls_probe_skipped: true, tls_probe_retry_at: retryAt };

    it('says so, and when a check runs it again', () => {
      expect(domainVerifyNotice(skipped, certificateFailed as never)).toEqual({
        messageKey: 'web.domains.verify_outcome.certificate_check_skipped',
        toastKey: 'web.domains.verify_outcome.certificate_check_skipped_short',
        severity: 'info',
        params: { time: formatDisplayDateTime(new Date(retryAt * 1000)) },
      });
    });

    it('a domain that does not point at us is told that first', () => {
      expect(domainVerifyNotice(skipped, dnsIncorrect as never)).toEqual(ROUTING_PENDING);
    });

    it('says nothing about it when the handshake ran', () => {
      const ran = { ...validated, tls_probe_skipped: false, tls_probe_retry_at: null };

      expect(domainVerifyNotice(ran, certificateFailed as never)).toEqual(OWNERSHIP_VERIFIED);
    });

    // The badge's signals do not know about the skipped handshake: a newer check
    // that finds the same failed certificate changes nothing the notice says.
    // The time in it counts from the failure the check saw.
    const failedLater = {
      ...certificateFailed,
      certificate_issuance_failure: {
        ...certificateFailed.certificate_issuance_failure,
        failed_at: certificateFailed.certificate_issuance_failure.failed_at + 60,
      },
    };
    it.each([
      ['the same failed certificate', certificateFailed, false],
      ['a later failed certificate request', failedLater, true],
      ['no failure, and no current status', { ...pendingSsl, vhost_fetch_failed_at: nowSeconds() }, true],
      ['a certificate on its way', pendingSsl, true],
      ['a domain that does not point at us', dnsIncorrect, true],
      ['a live domain', live, true],
      ['a domain no longer verified', { ...certificateFailed, verified: false }, true],
    ])('against a newer read with %s', (_label, domain, expected) => {
      const notice = domainVerifyNotice(skipped, certificateFailed as never);

      expect(noticeOutdatedBy(notice, domain as never, certificateFailed as never)).toBe(expected);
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
    expect(domainVerifyNotice({ dns_outcome, dns_indeterminate: false })).toEqual(RECORD_NOT_FOUND);
  });

  it('an outcome this client does not know still honours dns_indeterminate', () => {
    expect(domainVerifyNotice({ dns_outcome: 'something_new', dns_indeterminate: true })).toEqual(
      INCOMPLETE
    );
  });

  // What the lookup found does not say how the domain is stored.
  it.each(['validated', 'indeterminate', 'failed', 'something_new'])(
    'a result that was not saved says so, whatever the outcome (%s)',
    (dns_outcome) => {
      expect(domainVerifyNotice({ dns_outcome, persisted: false }, live as never)).toEqual(NOT_SAVED);
    }
  );

  it('a saved result, and a server that does not say, read by outcome', () => {
    expect(domainVerifyNotice({ dns_outcome: 'validated', persisted: true }, live as never)).toEqual(
      ACTIVE
    );
    expect(domainVerifyNotice({ dns_outcome: 'validated' }, live as never)).toEqual(ACTIVE);
  });

  it.each([null, undefined, {}])('falls back to the neutral text without an outcome (%s)', (d) => {
    expect(domainVerifyNotice(d)).toEqual(COMPLETED);
  });
});

// The background monitor keeps checking after a manual verify; a notice that
// says the domain is not live yet goes out of date when it moves on.
describe('noticeOutdatedBy', () => {
  it.each([
    ['routing pending', ROUTING_PENDING, dnsIncorrect, false],
    ['routing pending', ROUTING_PENDING, pendingSsl, true],
    ['routing pending', ROUTING_PENDING, live, true],
    ['routing pending', ROUTING_PENDING, probeFailed, true],
    ['certificate pending', CERTIFICATE_PENDING, pendingSsl, false],
    ['certificate pending', CERTIFICATE_PENDING, live, true],
    ['ownership verified', OWNERSHIP_VERIFIED, noStatusYet, false],
    ['ownership verified', OWNERSHIP_VERIFIED, pendingSsl, true],
    ['ownership verified', OWNERSHIP_VERIFIED, live, true],
    ['routing pending', ROUTING_PENDING, { ...dnsIncorrect, verified: false }, true],
    ['ownership verified', OWNERSHIP_VERIFIED, unverifiedButServing, true],
    ['record not found', RECORD_NOT_FOUND, live, false],
    ['could not tell', INCOMPLETE, live, false],
    ['active', ACTIVE, live, false],
  ])('%s against %o: %s', (_label, notice, domain, expected) => {
    expect(noticeOutdatedBy(notice as never, domain as never, null)).toBe(expected);
  });

  it('nothing to judge without a notice or a domain', () => {
    expect(noticeOutdatedBy(null, live as never, null)).toBe(false);
    expect(noticeOutdatedBy(ROUTING_PENDING as never, null, null)).toBe(false);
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
      persisted: false,
      tls_probe_skipped: true,
      tls_probe_retry_at: 1_800_000_720,
    });

    expect(parsed.tls_probe_skipped).toBe(true);
    expect(parsed.tls_probe_retry_at).toBe(1_800_000_720);
    expect(parsed.dns_outcome).toBe('indeterminate');
    expect(parsed.dns_indeterminate).toBe(true);
    expect(parsed.persisted).toBe(false);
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

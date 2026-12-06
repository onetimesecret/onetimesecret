// src/tests/composables/useDomainStatus.spec.ts

import { describe, it, expect, vi, beforeEach } from 'vitest';
import { ref, nextTick } from 'vue';
import { useDomainStatus } from '@/shared/composables/useDomainStatus';
import type { CustomDomain } from '@/schemas/shapes/v3';

vi.mock('vue-i18n', () => ({
  useI18n: () => ({
    t: (key: string) => {
      const translations: Record<string, string> = {
        'web.STATUS.active': 'Active',
        'web.STATUS.inactive': 'Inactive',
        'web.STATUS.dns_incorrect': 'DNS Incorrect',
        'web.STATUS.unverified': 'Unverified',
        'web.STATUS.pending_ssl': 'Certificate pending',
        'web.STATUS.certificate_failed': 'Certificate failed',
        'web.domains.pending_verification': 'Pending Verification',
      };
      return translations[key] ?? key;
    },
  }),
}));

describe('useDomainStatus', () => {
  // CustomDomain (V3 shape) carries parsed values, not wire primitives:
  // created/updated and vhost.last_monitored_unix are Date, not epoch numbers.
  const MOCK_DATE = new Date(1700000000000);

  // Built as a fully-typed base object (no spread) so TS checks it directly
  // against CustomDomain; merging `overrides` on a separately-typed variable
  // avoids a spurious TS2719 "unrelated types" error that vue-tsc raises when
  // an inline object literal spreads Partial<CustomDomain> directly into a
  // return position typed as CustomDomain.
  const createMockDomain = (overrides: Partial<CustomDomain> = {}): CustomDomain => {
    const base: CustomDomain = {
      domainid: 'domain-uuid-123',
      extid: 'domain-123',
      custid: 'cust-456',
      display_domain: 'example.com',
      base_domain: 'example.com',
      subdomain: '',
      trd: '',
      tld: 'com',
      sld: 'example',
      is_apex: true,
      txt_validation_host: '_onetime-challenge.example.com',
      txt_validation_value: 'validation-value-abc123',
      verified: true,
      resolving: true,
      status: 'pending',
      brand: null,
      created: MOCK_DATE,
      updated: MOCK_DATE,
      vhost: {
        status: 'PENDING',
      },
      vhost_fetch_failed_at: null,
    };
    return { ...base, ...overrides };
  };

  beforeEach(() => {
    vi.clearAllMocks();
    // Reset Date.now mock if any
    vi.useRealTimers();
  });

  describe('isActive', () => {
    it('returns true for ACTIVE status', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE } }));
      const { isActive } = useDomainStatus(domain);
      expect(isActive.value).toBe(true);
    });

    it('returns true for ACTIVE_SSL status', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'ACTIVE_SSL', last_monitored_unix: MOCK_DATE } }));
      const { isActive } = useDomainStatus(domain);
      expect(isActive.value).toBe(true);
    });

    it('returns true for ACTIVE_SSL_PROXIED status', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'ACTIVE_SSL_PROXIED', last_monitored_unix: MOCK_DATE } }));
      const { isActive } = useDomainStatus(domain);
      expect(isActive.value).toBe(true);
    });

    it('returns false for PENDING status', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'PENDING' } }));
      const { isActive } = useDomainStatus(domain);
      expect(isActive.value).toBe(false);
    });

    it('returns false for null domain', () => {
      const domain = ref<CustomDomain | null>(null);
      const { isActive } = useDomainStatus(domain);
      expect(isActive.value).toBe(false);
    });
  });

  describe('isWarning', () => {
    it('returns true for DNS_INCORRECT status', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'DNS_INCORRECT' } }));
      const { isWarning } = useDomainStatus(domain);
      expect(isWarning.value).toBe(true);
    });

    it('returns false for other statuses', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE } }));
      const { isWarning } = useDomainStatus(domain);
      expect(isWarning.value).toBe(false);
    });
  });

  describe('isError', () => {
    it('returns true when domain exists but is neither active nor warning', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'PENDING' } }));
      const { isError } = useDomainStatus(domain);
      expect(isError.value).toBe(true);
    });

    it('returns false when domain is active', () => {
      const domain = ref(createMockDomain({ vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE } }));
      const { isError } = useDomainStatus(domain);
      expect(isError.value).toBe(false);
    });

    it('returns false when domain is null', () => {
      const domain = ref<CustomDomain | null>(null);
      const { isError } = useDomainStatus(domain);
      expect(isError.value).toBe(false);
    });
  });

  describe('isStale', () => {
    const STALE_WINDOW_SECONDS = 6 * 60 * 60; // 6 hours

    it('returns false when vhost_fetch_failed_at is null', () => {
      const domain = ref(createMockDomain({ vhost_fetch_failed_at: null }));
      const { isStale } = useDomainStatus(domain);
      expect(isStale.value).toBe(false);
    });

    it('returns true when failure is within stale window', () => {
      const now = Date.now() / 1000;
      const recentFailure = now - 60; // 1 minute ago
      const domain = ref(createMockDomain({ vhost_fetch_failed_at: recentFailure }));
      const { isStale } = useDomainStatus(domain);
      expect(isStale.value).toBe(true);
    });

    it('returns false when failure is older than stale window', () => {
      const now = Date.now() / 1000;
      const oldFailure = now - STALE_WINDOW_SECONDS - 1; // Just past window
      const domain = ref(createMockDomain({ vhost_fetch_failed_at: oldFailure }));
      const { isStale } = useDomainStatus(domain);
      expect(isStale.value).toBe(false);
    });

    it('returns false when failure timestamp is in the future', () => {
      const now = Date.now() / 1000;
      const futureFailure = now + 3600; // 1 hour in future
      const domain = ref(createMockDomain({ vhost_fetch_failed_at: futureFailure }));
      const { isStale } = useDomainStatus(domain);
      expect(isStale.value).toBe(false);
    });
  });

  describe('displayStatus', () => {
    it('returns empty string for null domain', () => {
      const domain = ref<CustomDomain | null>(null);
      const { displayStatus } = useDomainStatus(domain);
      expect(displayStatus.value).toBe('');
    });

    it('returns "Unverified" when stale', () => {
      const now = Date.now() / 1000;
      const domain = ref(createMockDomain({
        vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE },
        vhost_fetch_failed_at: now - 60,
      }));
      const { displayStatus } = useDomainStatus(domain);
      expect(displayStatus.value).toBe('Unverified');
    });

    it('returns "Active" for active domain', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE },
        vhost_fetch_failed_at: null,
      }));
      const { displayStatus } = useDomainStatus(domain);
      expect(displayStatus.value).toBe('Active');
    });

    it('returns "DNS Incorrect" for warning status', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'DNS_INCORRECT' },
        vhost_fetch_failed_at: null,
      }));
      const { displayStatus } = useDomainStatus(domain);
      expect(displayStatus.value).toBe('DNS Incorrect');
    });

    it('returns "Inactive" for error status', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'PENDING' },
        vhost_fetch_failed_at: null,
      }));
      const { displayStatus } = useDomainStatus(domain);
      expect(displayStatus.value).toBe('Inactive');
    });
  });

  describe('statusIcon', () => {
    it('returns help-circle for stale domain', () => {
      const now = Date.now() / 1000;
      const domain = ref(createMockDomain({ vhost_fetch_failed_at: now - 60 }));
      const { statusIcon } = useDomainStatus(domain);
      expect(statusIcon.value).toBe('help-circle');
    });

    it('returns check-circle for active domain', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE },
        vhost_fetch_failed_at: null,
      }));
      const { statusIcon } = useDomainStatus(domain);
      expect(statusIcon.value).toBe('check-circle');
    });

    it('returns alert-circle for warning status', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'DNS_INCORRECT' },
        vhost_fetch_failed_at: null,
      }));
      const { statusIcon } = useDomainStatus(domain);
      expect(statusIcon.value).toBe('alert-circle');
    });

    it('returns close-circle for error status', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'PENDING' },
        vhost_fetch_failed_at: null,
      }));
      const { statusIcon } = useDomainStatus(domain);
      expect(statusIcon.value).toBe('close-circle');
    });
  });

  describe('statusColor', () => {
    it('returns amber classes for stale domain', () => {
      const now = Date.now() / 1000;
      const domain = ref(createMockDomain({ vhost_fetch_failed_at: now - 60 }));
      const { statusColor } = useDomainStatus(domain);
      expect(statusColor.value).toBe('text-amber-500 dark:text-amber-400');
    });

    it('returns emerald classes for active domain', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE },
        vhost_fetch_failed_at: null,
      }));
      const { statusColor } = useDomainStatus(domain);
      expect(statusColor.value).toBe('text-emerald-600 dark:text-emerald-400');
    });

    it('returns amber classes for warning status', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'DNS_INCORRECT' },
        vhost_fetch_failed_at: null,
      }));
      const { statusColor } = useDomainStatus(domain);
      expect(statusColor.value).toBe('text-amber-500 dark:text-amber-400');
    });

    it('returns rose classes for error status', () => {
      const domain = ref(createMockDomain({
        vhost: { status: 'PENDING' },
        vhost_fetch_failed_at: null,
      }));
      const { statusColor } = useDomainStatus(domain);
      expect(statusColor.value).toBe('text-rose-600 dark:text-rose-500');
    });
  });

  // PENDING_SSL is written by the caddy_on_demand status probe: the name
  // resolves, no certificate seen. What it means depends on `verified`,
  // because Caddy may only obtain a certificate after the TXT check passed.
  describe('PENDING_SSL (caddy_on_demand probe)', () => {
    const pending = (overrides: Partial<CustomDomain> = {}) =>
      ref(
        createMockDomain({
          vhost: { status: 'PENDING_SSL', last_monitored_unix: MOCK_DATE },
          ...overrides,
        })
      );

    describe('verified domain awaiting its first certificate', () => {
      it('is not an error and needs no attention', () => {
        const status = useDomainStatus(pending({ verified: true }));

        expect(status.isAwaitingCertificate.value).toBe(true);
        expect(status.isError.value).toBe(false);
        expect(status.isWarning.value).toBe(false);
        expect(status.isActive.value).toBe(false);
        expect(status.needsOwnershipCheck.value).toBe(false);
        expect(status.needsAttention.value).toBe(false);
      });

      it('reads "Certificate pending", not "Inactive"', () => {
        const status = useDomainStatus(pending({ verified: true }));

        expect(status.displayStatus.value).toBe('Certificate pending');
        expect(status.statusIcon.value).toBe('timer-outline');
        expect(status.statusColor.value).toBe('text-sky-600 dark:text-sky-400');
      });
    });

    // Caddy reported that its last attempt to get the certificate failed
    // (cert_failed event, CustomDomain::CertificateIssuance).
    describe('verified domain whose certificate issuance failed', () => {
      const failure = {
        failed_at: 1700000000,
        reason: 'caa' as const,
        renewal: false,
        failures: 3,
      };

      it('reads "Certificate failed" and needs attention', () => {
        const status = useDomainStatus(
          pending({ verified: true, certificate_issuance_failure: failure })
        );

        expect(status.isCertificateFailed.value).toBe(true);
        expect(status.certificateFailure.value).toEqual(failure);
        expect(status.needsAttention.value).toBe(true);
        expect(status.displayStatus.value).toBe('Certificate failed');
        expect(status.statusIcon.value).toBe('alert-circle');
        expect(status.statusColor.value).toBe('text-rose-600 dark:text-rose-500');
      });

      it('keeps "Certificate pending" when no failure is current', () => {
        const status = useDomainStatus(
          pending({ verified: true, certificate_issuance_failure: null })
        );

        expect(status.isCertificateFailed.value).toBe(false);
        expect(status.displayStatus.value).toBe('Certificate pending');
      });

      it('does not change an active domain whose renewal failed', () => {
        const status = useDomainStatus(
          ref(
            createMockDomain({
              vhost: { status: 'ACTIVE_SSL', last_monitored_unix: MOCK_DATE },
              certificate_issuance_failure: { ...failure, renewal: true },
            })
          )
        );

        expect(status.isCertificateFailed.value).toBe(false);
        expect(status.displayStatus.value).toBe('Active');
        expect(status.certificateFailure.value).toMatchObject({ renewal: true });
      });

      // The event can arrive before the first probe writes a status blob.
      it('reads "Certificate failed" before the first probe, not "Inactive"', () => {
        const status = useDomainStatus(
          ref(
            createMockDomain({
              verified: true,
              vhost: null,
              certificate_issuance_failure: failure,
            })
          )
        );

        expect(status.isCertificateFailed.value).toBe(true);
        expect(status.isError.value).toBe(false);
        expect(status.displayStatus.value).toBe('Certificate failed');
        expect(status.statusIcon.value).toBe('alert-circle');
      });

      it('leaves a DNS-incorrect domain as it is', () => {
        const status = useDomainStatus(
          ref(
            createMockDomain({
              verified: true,
              vhost: { status: 'DNS_INCORRECT', last_monitored_unix: MOCK_DATE },
              certificate_issuance_failure: failure,
            })
          )
        );

        expect(status.isCertificateFailed.value).toBe(false);
        expect(status.displayStatus.value).toBe('DNS Incorrect');
      });
    });

    describe('domain whose TXT check has not passed', () => {
      it('needs attention without being an error', () => {
        const status = useDomainStatus(pending({ verified: false }));

        expect(status.needsOwnershipCheck.value).toBe(true);
        expect(status.needsAttention.value).toBe(true);
        expect(status.isAwaitingCertificate.value).toBe(false);
        expect(status.isError.value).toBe(false);
      });

      // Not "Unverified": that text belongs to a failed status check
      // ("could not tell"); this is a "no" the customer has to act on.
      it('reads "Pending Verification" in the warning colour', () => {
        const status = useDomainStatus(pending({ verified: false }));

        expect(status.displayStatus.value).toBe('Pending Verification');
        expect(status.statusIcon.value).toBe('alert-circle');
        expect(status.statusColor.value).toBe('text-amber-500 dark:text-amber-400');
      });
    });

    it('lets a failed last check win over the pending label', () => {
      const status = useDomainStatus(
        pending({ verified: true, vhost_fetch_failed_at: Date.now() / 1000 - 60 })
      );

      expect(status.isStale.value).toBe(true);
      expect(status.displayStatus.value).toBe('Unverified');
      expect(status.statusIcon.value).toBe('help-circle');
      expect(status.needsAttention.value).toBe(true);
    });
  });

  // Under approximated the virtual host is created by verification once
  // ownership is verified, so a domain that was just added has no blob. That
  // is the ownership check outstanding, not an error.
  describe('domain with no status blob', () => {
    const noBlob = (overrides: Partial<CustomDomain> = {}) =>
      ref(createMockDomain({ vhost: null, vhost_fetch_failed_at: null, ...overrides }));

    it('needs the ownership check when not verified, without being an error', () => {
      const status = useDomainStatus(noBlob({ verified: false }));

      expect(status.needsOwnershipCheck.value).toBe(true);
      expect(status.needsAttention.value).toBe(true);
      expect(status.isError.value).toBe(false);
      expect(status.displayStatus.value).toBe('Pending Verification');
      expect(status.statusIcon.value).toBe('alert-circle');
    });

    it('is an error, not an outstanding ownership check, when verified', () => {
      const status = useDomainStatus(noBlob({ verified: true }));

      expect(status.needsOwnershipCheck.value).toBe(false);
      expect(status.isError.value).toBe(true);
      expect(status.displayStatus.value).toBe('Inactive');
    });

    it('keeps the DNS warning for an unverified domain', () => {
      const status = useDomainStatus(
        ref(createMockDomain({ vhost: { status: 'DNS_INCORRECT' }, verified: false }))
      );

      expect(status.needsOwnershipCheck.value).toBe(false);
      expect(status.isWarning.value).toBe(true);
      expect(status.displayStatus.value).toBe('DNS Incorrect');
    });
  });

  // The blob says what is on the network; `verified` says whether ownership
  // is confirmed. After a demotion under caddy_on_demand the certificate
  // issued earlier keeps serving, so the probe keeps writing ACTIVE_SSL while
  // verified is false. The badge must not read "Active" then.
  describe('active blob status without a passing ownership check', () => {
    const activeBlob = (status: string, overrides: Partial<CustomDomain> = {}) =>
      ref(
        createMockDomain({
          vhost: { status, last_monitored_unix: MOCK_DATE },
          verified: false,
          ...overrides,
        })
      );

    it.each(['ACTIVE', 'ACTIVE_SSL', 'ACTIVE_SSL_PROXIED'])(
      'is not active and needs the ownership check for %s',
      (blobStatus) => {
        const status = useDomainStatus(activeBlob(blobStatus));

        expect(status.isActive.value).toBe(false);
        expect(status.needsOwnershipCheck.value).toBe(true);
        expect(status.needsAttention.value).toBe(true);
        expect(status.isError.value).toBe(false);
        expect(status.isWarning.value).toBe(false);
        expect(status.isAwaitingCertificate.value).toBe(false);
      }
    );

    it('reads "Pending Verification" in the warning colour, not "Active"', () => {
      const status = useDomainStatus(activeBlob('ACTIVE_SSL'));

      expect(status.displayStatus.value).toBe('Pending Verification');
      expect(status.statusIcon.value).toBe('alert-circle');
      expect(status.statusColor.value).toBe('text-amber-500 dark:text-amber-400');
    });

    it('treats a missing verified value like false', () => {
      const status = useDomainStatus(
        activeBlob('ACTIVE_SSL', { verified: undefined as unknown as boolean })
      );

      expect(status.isActive.value).toBe(false);
      expect(status.needsOwnershipCheck.value).toBe(true);
    });

    it('leaves a verified domain exactly as before', () => {
      const status = useDomainStatus(activeBlob('ACTIVE_SSL', { verified: true }));

      expect(status.isActive.value).toBe(true);
      expect(status.needsOwnershipCheck.value).toBe(false);
      expect(status.needsAttention.value).toBe(false);
      expect(status.displayStatus.value).toBe('Active');
      expect(status.statusIcon.value).toBe('check-circle');
      expect(status.statusColor.value).toBe('text-emerald-600 dark:text-emerald-400');
    });

    it('does not flag an unverified domain whose blob is not resolving as an ownership case', () => {
      const dnsIncorrect = useDomainStatus(activeBlob('DNS_INCORRECT'));
      const inactive = useDomainStatus(activeBlob('PENDING'));

      expect(dnsIncorrect.needsOwnershipCheck.value).toBe(false);
      expect(dnsIncorrect.displayStatus.value).toBe('DNS Incorrect');
      expect(inactive.needsOwnershipCheck.value).toBe(false);
      expect(inactive.displayStatus.value).toBe('Inactive');
    });

    it('keeps "could not tell" and "not verified" as different labels', () => {
      const stale = useDomainStatus(
        activeBlob('ACTIVE_SSL', { verified: true, vhost_fetch_failed_at: Date.now() / 1000 - 60 })
      );
      const unverified = useDomainStatus(activeBlob('ACTIVE_SSL'));

      expect(stale.displayStatus.value).toBe('Unverified');
      expect(unverified.displayStatus.value).toBe('Pending Verification');
      expect(stale.statusIcon.value).not.toBe(unverified.statusIcon.value);
    });
  });

  describe('needsAttention', () => {
    it('is false for an active domain', () => {
      const domain = ref(
        createMockDomain({ vhost: { status: 'ACTIVE_SSL', last_monitored_unix: MOCK_DATE } })
      );
      expect(useDomainStatus(domain).needsAttention.value).toBe(false);
    });

    it('is true for DNS_INCORRECT and for an inactive domain', () => {
      const warning = ref(createMockDomain({ vhost: { status: 'DNS_INCORRECT' } }));
      const inactive = ref(createMockDomain({ vhost: { status: 'PENDING' } }));

      expect(useDomainStatus(warning).needsAttention.value).toBe(true);
      expect(useDomainStatus(inactive).needsAttention.value).toBe(true);
    });

    it('is false when there is no domain', () => {
      expect(useDomainStatus(ref<CustomDomain | null>(null)).needsAttention.value).toBe(false);
    });
  });

  describe('reactivity', () => {
    it('updates computed values when domain changes', async () => {
      const domain = ref<CustomDomain | null>(createMockDomain({
        vhost: { status: 'PENDING' },
      }));
      const { isActive, displayStatus, statusColor } = useDomainStatus(domain);

      expect(isActive.value).toBe(false);
      expect(displayStatus.value).toBe('Inactive');
      expect(statusColor.value).toBe('text-rose-600 dark:text-rose-500');

      // Update domain status
      domain.value = createMockDomain({
        vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE },
      });
      await nextTick();

      expect(isActive.value).toBe(true);
      expect(displayStatus.value).toBe('Active');
      expect(statusColor.value).toBe('text-emerald-600 dark:text-emerald-400');
    });

    it('handles domain becoming null', async () => {
      const domain = ref<CustomDomain | null>(createMockDomain({
        vhost: { status: 'ACTIVE', last_monitored_unix: MOCK_DATE },
      }));
      const { isActive, displayStatus, isError } = useDomainStatus(domain);

      expect(isActive.value).toBe(true);

      domain.value = null;
      await nextTick();

      expect(isActive.value).toBe(false);
      expect(displayStatus.value).toBe('');
      expect(isError.value).toBe(false);
    });
  });
});

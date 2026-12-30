// src/tests/apps/workspace/components/domains/VerifyDomainDetails.spec.ts

import VerifyDomainDetails from '@/apps/workspace/components/domains/VerifyDomainDetails.vue';
import { createTestI18n } from '@tests/setup';
import { setDomainValidationStrategy } from '@tests/support/domainValidationStrategy';
import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ref } from 'vue';

const mockVerifyDomain = vi.fn();
const mockIsLoading = ref(false);
const mockError = ref<{ message: string } | null>(null);

vi.mock('@/shared/composables/useDomainsManager', () => ({
  useDomainsManager: () => ({
    verifyDomain: mockVerifyDomain,
    isLoading: mockIsLoading,
    error: mockError,
  }),
}));

const mockCanonicalDomain = ref('secrets.example.com');
const mockSiteHost = ref('secrets.example.com');

vi.mock('@/shared/stores/bootstrapStore', () => ({
  useBootstrapStore: () => ({
    canonical_domain: mockCanonicalDomain,
    site_host: mockSiteHost,
  }),
}));

vi.mock('pinia', async (importOriginal) => ({
  ...(await importOriginal<typeof import('pinia')>()),
  storeToRefs: (store: Record<string, unknown>) => store,
}));

vi.mock('@/utils/features', async (importOriginal) => {
  const { featuresForStrategy } = await import('@tests/support/domainValidationStrategy');
  return featuresForStrategy(await importOriginal<typeof import('@/utils/features')>());
});

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name'],
  },
}));

// i18n pass-through: keys render as-is (ADR-014).
const i18n = createTestI18n();

const createDomain = (overrides = {}) => ({
  extid: 'dm-test-extid',
  display_domain: 'test.example.com',
  base_domain: 'example.com',
  trd: 'test',
  is_apex: false,
  verified: false,
  txt_validation_host: '_onetime-challenge-abc123.test',
  txt_validation_value: 'f00dfeed',
  vhost: null,
  ...overrides,
});

const clusters = {
  approximated: {
    type: 'approximated',
    validation_strategy: 'approximated',
    proxy_ip: '192.0.2.10',
    proxy_host: 'proxy.approximated.example',
    proxy_name: 'Approximated',
  },
  // Features.safe_dump with no Approximated proxy configured.
  caddy_on_demand: {
    type: 'caddy_on_demand',
    validation_strategy: 'caddy_on_demand',
    proxy_ip: null,
    proxy_host: null,
    proxy_name: null,
  },
  passthrough: {
    type: 'passthrough',
    validation_strategy: 'passthrough',
    proxy_ip: null,
    proxy_host: null,
    proxy_name: null,
  },
};

const mountComponent = (props: Record<string, unknown> = {}) =>
  mount(VerifyDomainDetails, {
    props: {
      domain: createDomain(),
      cluster: clusters.caddy_on_demand,
      withVerifyCTA: true,
      ...props,
    } as never,
    global: { plugins: [i18n] },
  });

interface FieldRow {
  label: string;
  value: string;
  appendix: string | undefined;
}

/** The DetailField rows inside `root`, as their label / value / appendix props. */
const fieldsOf = (root: Pick<VueWrapper, 'findAllComponents'>): FieldRow[] =>
  root.findAllComponents({ name: 'DetailField' }).map((f) => ({
    label: f.props('label') as string,
    value: f.props('value') as string,
    appendix: f.props('appendix') as string | undefined,
  }));

describe('VerifyDomainDetails', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockIsLoading.value = false;
    mockError.value = null;
    mockCanonicalDomain.value = 'secrets.example.com';
    mockSiteHost.value = 'secrets.example.com';
    setDomainValidationStrategy('caddy_on_demand');
  });

  describe.each(Object.keys(clusters) as (keyof typeof clusters)[])('under %s', (strategy) => {
    it('renders the TXT record host and value', () => {
      const wrapper = mountComponent({ cluster: clusters[strategy] });

      expect(fieldsOf(wrapper).slice(0, 3)).toEqual([
        { label: 'web.COMMON.type', value: 'TXT', appendix: undefined },
        {
          label: 'web.COMMON.host',
          value: '_onetime-challenge-abc123.test',
          appendix: '.example.com',
        },
        { label: 'web.COMMON.value', value: 'f00dfeed', appendix: undefined },
      ]);
    });

    // A domain whose TXT record is later not found stops being served.
    it('says the TXT record must stay in place', () => {
      const wrapper = mountComponent({ cluster: clusters[strategy] });

      expect(wrapper.find('[data-testid="txt-record-keep"]').text()).toBe(
        'web.domains.dns.keep_txt_record'
      );
    });

    it('renders the verify button', () => {
      const wrapper = mountComponent({ cluster: clusters[strategy] });

      expect(wrapper.find('[data-testid="verify-domain-details-button"]').exists()).toBe(true);
    });
  });

  describe('address record (step 2)', () => {
    const addressFields = (wrapper: ReturnType<typeof mountComponent>) =>
      fieldsOf(wrapper.find('[data-testid="verify-address-record"]'));

    it('approximated subdomain: CNAME to the proxy host', () => {
      const wrapper = mountComponent({ cluster: clusters.approximated });

      expect(wrapper.text()).toContain('web.domains.2_create_the_cname_record');
      expect(addressFields(wrapper)).toEqual([
        { label: 'web.COMMON.type', value: 'CNAME', appendix: undefined },
        { label: 'web.COMMON.host', value: 'test', appendix: '.example.com' },
        { label: 'web.COMMON.value', value: 'proxy.approximated.example', appendix: undefined },
      ]);
    });

    it('approximated apex: A record to the proxy IP', () => {
      const wrapper = mountComponent({
        cluster: clusters.approximated,
        domain: createDomain({ is_apex: true, trd: '' }),
      });

      expect(wrapper.text()).toContain('web.domains.2_create_the_a_record');
      expect(addressFields(wrapper)).toEqual([
        { label: 'web.COMMON.type', value: 'A', appendix: undefined },
        { label: 'web.COMMON.host', value: '@', appendix: 'example.com' },
        { label: 'web.COMMON.value', value: '192.0.2.10', appendix: undefined },
      ]);
      expect(wrapper.text()).not.toContain('web.domains.dns.apex_notice');
    });

    it('caddy_on_demand subdomain: CNAME to the canonical domain', () => {
      const wrapper = mountComponent();

      expect(wrapper.text()).toContain('web.domains.2_create_the_cname_record');
      expect(addressFields(wrapper)).toEqual([
        { label: 'web.COMMON.type', value: 'CNAME', appendix: undefined },
        { label: 'web.COMMON.host', value: 'test', appendix: '.example.com' },
        { label: 'web.COMMON.value', value: 'secrets.example.com', appendix: undefined },
      ]);
    });

    it('caddy_on_demand apex: ALIAS/ANAME to the canonical domain, with the apex notice', () => {
      const wrapper = mountComponent({ domain: createDomain({ is_apex: true, trd: '' }) });

      expect(wrapper.text()).toContain('web.domains.2_create_the_alias_record');
      expect(wrapper.text()).toContain('web.domains.dns.apex_notice');
      expect(addressFields(wrapper)).toEqual([
        { label: 'web.COMMON.type', value: 'ALIAS / ANAME', appendix: undefined },
        { label: 'web.COMMON.host', value: '@', appendix: 'example.com' },
        { label: 'web.COMMON.value', value: 'secrets.example.com', appendix: undefined },
      ]);
    });

    it("caddy_on_demand never shows Approximated's proxy targets, even if they are configured", () => {
      const cluster = {
        ...clusters.caddy_on_demand,
        proxy_ip: '192.0.2.10',
        proxy_host: 'proxy.approximated.example',
      };

      for (const domain of [createDomain(), createDomain({ is_apex: true, trd: '' })]) {
        const wrapper = mountComponent({ cluster, domain });
        const values = fieldsOf(wrapper).map((f) => f.value);

        expect(values).not.toContain('192.0.2.10');
        expect(values).not.toContain('proxy.approximated.example');
      }
    });

    it('uses the bootstrap strategy when the domains API sent no cluster', () => {
      setDomainValidationStrategy('caddy_on_demand');
      const wrapper = mountComponent({ cluster: null });

      expect(addressFields(wrapper)[2].value).toBe('secrets.example.com');
    });
  });

  describe('verify action', () => {
    it('is hidden when withVerifyCTA is false', () => {
      const wrapper = mountComponent({ withVerifyCTA: false });

      expect(wrapper.find('[data-testid="verify-domain-details-button"]').exists()).toBe(false);
    });

    it('runs the check and emits domainVerify with the result', async () => {
      const result = { record: { extid: 'dm-test-extid' } };
      mockVerifyDomain.mockResolvedValueOnce(result);

      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();

      expect(mockVerifyDomain).toHaveBeenCalledWith('dm-test-extid');
      expect(wrapper.emitted('domainVerify')).toEqual([[result]]);
    });

    it('emits nothing when the check returned no result', async () => {
      mockVerifyDomain.mockResolvedValueOnce(null);

      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();

      expect(wrapper.emitted('domainVerify')).toBeUndefined();
    });
  });

  // The refreshed record reads the same after "could not tell" as after "no":
  // an indeterminate TXT check leaves `verified` as it was. The alert is where
  // the customer sees the difference.
  describe('verify outcome alert', () => {
    const outcomeAlert = '[data-testid="verify-outcome-alert"]';

    const live = {
      verified: true,
      resolving: true,
      vhost: { status: 'ACTIVE_SSL', has_ssl: true },
    };
    const dnsIncorrect = { verified: true, resolving: false, vhost: { status: 'DNS_INCORRECT' } };
    const verifyWith = async (
      details: Record<string, unknown> | undefined,
      record: Record<string, unknown> = {}
    ) => {
      mockVerifyDomain.mockResolvedValueOnce({
        record: { extid: 'dm-test-extid', ...record },
        details,
      });
      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();
      return wrapper;
    };

    it('validated on a live domain: the success text, and no outcome alert', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'validated', dns_indeterminate: false },
        live
      );

      expect(wrapper.text()).toContain('web.domains.verify_outcome.active');
      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    // Ownership passed, the domain does not point at us yet: an info alert that
    // says so, not a green success beside the "DNS incorrect" badge.
    it('validated while routing is pending: an info alert, no success text', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'validated', dns_indeterminate: false },
        dnsIncorrect
      );
      const alert = wrapper.find(outcomeAlert);

      expect(alert.text()).toBe('web.domains.verify_outcome.routing_pending');
      expect(alert.attributes('data-severity')).toBe('info');
      expect(alert.classes()).toContain('bg-sky-50');
      expect(wrapper.text()).not.toContain('web.domains.verify_outcome.active');
    });

    it('validated, resolving, certificate pending: says the certificate is on its way, as info', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'validated', dns_indeterminate: false },
        { verified: true, resolving: true, vhost: { status: 'PENDING_SSL', has_ssl: false } }
      );
      const alert = wrapper.find(outcomeAlert);

      expect(alert.text()).toBe('web.domains.verify_outcome.certificate_pending');
      expect(alert.attributes('data-severity')).toBe('info');
    });

    // Behind another proxy the domain does not resolve to us directly; the
    // badge reads Active, so the notice must not ask for a DNS change.
    it('validated on a live domain behind another proxy: the success text', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'validated', dns_indeterminate: false },
        { verified: true, resolving: false, vhost: { status: 'ACTIVE_SSL_PROXIED', has_ssl: true } }
      );

      expect(wrapper.text()).toContain('web.domains.verify_outcome.active');
      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    // A status fetch that failed is "could not tell": no DNS instruction.
    it('validated while the last status fetch failed: ownership verified only', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'validated', dns_indeterminate: false },
        { ...dnsIncorrect, vhost_fetch_failed_at: Math.floor(Date.now() / 1000) - 60 }
      );

      expect(wrapper.find(outcomeAlert).text()).toBe(
        'web.domains.verify_outcome.ownership_verified'
      );
    });

    it.each(['indeterminate', 'confirmation_expired'])(
      '%s: a warning that the check could not be completed, not a success',
      async (dns_outcome) => {
        const wrapper = await verifyWith({ dns_outcome, dns_indeterminate: true });
        const alert = wrapper.find(outcomeAlert);

        expect(alert.text()).toBe('web.domains.verify_outcome.indeterminate');
        expect(alert.attributes('data-severity')).toBe('warning');
        expect(alert.attributes('role')).toBe('status');
        expect(wrapper.text()).not.toContain('web.domains.verify_outcome.ownership_verified');
        expect(wrapper.text()).not.toContain('web.domains.verify_outcome.record_not_found');
      }
    );

    it('failed: the record was not found, not a success', async () => {
      const wrapper = await verifyWith({ dns_outcome: 'failed', dns_indeterminate: false });
      const alert = wrapper.find(outcomeAlert);

      expect(alert.text()).toBe('web.domains.verify_outcome.record_not_found');
      expect(alert.attributes('data-severity')).toBe('info');
      expect(wrapper.text()).not.toContain('web.domains.verify_outcome.ownership_verified');
      expect(wrapper.text()).not.toContain('web.domains.verify_outcome.indeterminate');
    });

    it('validated, TLS check left out after a failed certificate request: says so', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'validated', tls_probe_skipped: true, tls_probe_retry_at: 1_800_000_720 },
        {
          verified: true,
          vhost: { status: 'PENDING_SSL' },
          certificate_issuance_failure: { reason: 'caa', failed_at: 1_800_000_000 },
        }
      );
      const alert = wrapper.find(outcomeAlert);

      expect(alert.text()).toContain('web.domains.verify_outcome.certificate_check_skipped');
      expect(alert.attributes('data-severity')).toBe('info');
    });

    it('not saved: a warning that says so, and the button is there to check again', async () => {
      const wrapper = await verifyWith(
        { dns_outcome: 'indeterminate', dns_indeterminate: true, persisted: false },
        live
      );
      const alert = wrapper.find(outcomeAlert);

      expect(alert.text()).toBe('web.domains.verify_outcome.not_saved');
      expect(alert.attributes('data-severity')).toBe('warning');
      expect(wrapper.text()).not.toContain('web.domains.verify_outcome.active');
      expect(wrapper.find('[data-testid="verify-domain-details-button"]').exists()).toBe(true);
    });

    it('a response without an outcome keeps the neutral success text', async () => {
      const wrapper = await verifyWith(undefined);

      expect(wrapper.text()).toContain('web.domains.verify_outcome.check_complete');
      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    // The page runs the first check itself, on arrival. Its result comes in
    // as a prop and is shown as this component's own check would be.
    describe('a check made by the page (verifyResult)', () => {
      const validated = { dns_outcome: 'validated', dns_indeterminate: false };
      const routingPending = {
        record: { extid: 'dm-test-extid', ...dnsIncorrect },
        details: validated,
      };

      it('shows the outcome without the button being used', () => {
        const wrapper = mountComponent({ verifyResult: routingPending });
        const alert = wrapper.find(outcomeAlert);

        expect(alert.text()).toBe('web.domains.verify_outcome.routing_pending');
        expect(alert.attributes('data-severity')).toBe('info');
        expect(mockVerifyDomain).not.toHaveBeenCalled();
        expect(wrapper.emitted('domainVerify')).toBeUndefined();
      });

      it('shows no alert while the page has no result', () => {
        expect(mountComponent({ verifyResult: null }).find(outcomeAlert).exists()).toBe(false);
        expect(mountComponent().find(outcomeAlert).exists()).toBe(false);
      });

      it('shows a result that arrives after mount', async () => {
        const wrapper = mountComponent();

        await wrapper.setProps({
          verifyResult: { record: { extid: 'dm-test-extid' }, details: { dns_outcome: 'failed' } },
        } as never);

        expect(wrapper.find(outcomeAlert).text()).toBe(
          'web.domains.verify_outcome.record_not_found'
        );
      });

      it('shows the success text for a live domain', () => {
        const wrapper = mountComponent({
          verifyResult: { record: { extid: 'dm-test-extid', ...live }, details: validated },
        });

        expect(wrapper.text()).toContain('web.domains.verify_outcome.active');
        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
      });

      it('is replaced by a check made with the button', async () => {
        mockVerifyDomain.mockResolvedValueOnce({
          record: { extid: 'dm-test-extid', ...live },
          details: validated,
        });
        const wrapper = mountComponent({ verifyResult: routingPending });

        await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
        await flushPromises();

        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
        expect(wrapper.text()).toContain('web.domains.verify_outcome.active');
      });

      // Two checks at once could finish in either order, and the older result
      // would then replace the newer one, or sit beside the newer one's error.
      it('keeps the button from starting a second check while the page\'s runs', async () => {
        const wrapper = mountComponent({ checkInProgress: true });
        const button = wrapper.find('[data-testid="verify-domain-details-button"]');

        expect(button.attributes('disabled')).toBeDefined();
        expect(button.attributes('aria-busy')).toBe('true');
        expect(button.text()).toBe('web.COMMON.processing');
        await button.trigger('click');
        expect(mockVerifyDomain).not.toHaveBeenCalled();

        await wrapper.setProps({ checkInProgress: false, verifyResult: routingPending } as never);

        expect(button.attributes('disabled')).toBeUndefined();
        expect(button.attributes('aria-busy')).toBe('false');
        expect(button.text()).toBe('web.domains.verify_domain');
        await button.trigger('click');
        expect(mockVerifyDomain).toHaveBeenCalledTimes(1);
      });
    });

    it('a later check replaces the earlier alert', async () => {
      vi.useFakeTimers();
      try {
        const wrapper = await verifyWith({ dns_outcome: 'indeterminate', dns_indeterminate: true });
        expect(wrapper.find(outcomeAlert).exists()).toBe(true);

        // The button re-enables 3 seconds after a check.
        await vi.advanceTimersByTimeAsync(3000);
        mockVerifyDomain.mockResolvedValueOnce({
          record: { extid: 'dm-test-extid', ...live },
          details: { dns_outcome: 'validated', dns_indeterminate: false },
        });
        await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
        await flushPromises();

        expect(mockVerifyDomain).toHaveBeenCalledTimes(2);
        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
        expect(wrapper.text()).toContain('web.domains.verify_outcome.active');
      } finally {
        vi.useRealTimers();
      }
    });

    // A check that fails (a rate limit, a network error) returns nothing and
    // sets the error. The outcome of the check before it must not stay on
    // screen beside that error.
    describe('a new check after an earlier outcome', () => {
      const recheck = async (wrapper: VueWrapper) => {
        // The button re-enables 3 seconds after a check.
        await vi.advanceTimersByTimeAsync(3000);
        await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
        await flushPromises();
      };

      beforeEach(() => {
        vi.useFakeTimers();
      });

      afterEach(() => {
        vi.useRealTimers();
      });

      it('removes the earlier alert when the new check fails', async () => {
        const wrapper = await verifyWith({ dns_outcome: 'indeterminate', dns_indeterminate: true });
        expect(wrapper.find(outcomeAlert).exists()).toBe(true);

        mockVerifyDomain.mockImplementationOnce(async () => {
          mockError.value = { message: 'Too many checks. Try again later.' };
          return undefined;
        });
        await recheck(wrapper);

        expect(mockVerifyDomain).toHaveBeenCalledTimes(2);
        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
        expect(wrapper.text()).toContain('Too many checks. Try again later.');
      });

      it('removes the earlier success text when the new check fails', async () => {
        const wrapper = await verifyWith({ dns_outcome: 'validated', dns_indeterminate: false }, live);
        expect(wrapper.text()).toContain('web.domains.verify_outcome.active');

        mockVerifyDomain.mockImplementationOnce(async () => {
          mockError.value = { message: 'Too many checks. Try again later.' };
          return undefined;
        });
        await recheck(wrapper);

        expect(wrapper.text()).not.toContain('web.domains.verify_outcome.active');
        expect(wrapper.text()).toContain('Too many checks. Try again later.');
      });

      it('removes the earlier alert as soon as the new check starts', async () => {
        const wrapper = await verifyWith({ dns_outcome: 'failed', dns_indeterminate: false });
        expect(wrapper.find(outcomeAlert).exists()).toBe(true);

        mockVerifyDomain.mockReturnValueOnce(new Promise(() => {}));
        await recheck(wrapper);

        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
      });
    });
  });

  // The page keeps reading the stored status after a manual check. Caddy or
  // the scheduled checks can verify the domain later; the manual result must
  // not keep telling the customer to change DNS that now works.
  describe('a newer stored check', () => {
    const outcomeAlert = '[data-testid="verify-outcome-alert"]';
    const manualCheck = new Date('2026-12-14T06:00:00Z');
    const laterCheck = new Date('2026-12-14T06:00:10Z');

    const failedCheck = async () => {
      mockVerifyDomain.mockResolvedValueOnce({
        record: createDomain({ verified: false, vhost: { last_monitored_unix: manualCheck } }),
        details: { dns_outcome: 'failed', dns_indeterminate: false },
      });
      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();
      expect(wrapper.find(outcomeAlert).exists()).toBe(true);
      return wrapper;
    };

    it('clears the alert without scrolling back to the focused button on a passive check', async () => {
      const wrapper = await failedCheck();
      const button = wrapper.get<HTMLButtonElement>(
        '[data-testid="verify-domain-details-button"]'
      ).element;
      button.scrollIntoView = vi.fn();
      document.body.appendChild(wrapper.element);
      try {
        // PageDown leaves focus on Verify Domain while the reader moves on.
        button.focus();
        expect(document.activeElement).toBe(button);
        await wrapper.setProps({
          domain: createDomain({
            verified: true,
            resolving: true,
            vhost: { last_monitored_unix: laterCheck, has_ssl: true, status: 'ACTIVE_SSL' },
          }),
        } as never);

        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
        expect(button.scrollIntoView).not.toHaveBeenCalled();
      } finally {
        wrapper.unmount();
      }
    });

    it('clears the alert when ownership passes and the status probe keeps the old timestamp', async () => {
      const wrapper = await failedCheck();

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          updated: laterCheck,
          vhost: { last_monitored_unix: manualCheck },
          vhost_fetch_failed_at: laterCheck.getTime() / 1000,
        }),
        txtOwnershipConfirmedAt: laterCheck.getTime() / 1000,
      } as never);

      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    it('keeps a failed TXT warning after an operator override and a subsequent probe failure', async () => {
      const wrapper = await failedCheck();
      const overridden = createDomain({
        verified: true,
        updated: laterCheck,
        vhost: { last_monitored_unix: manualCheck },
      });

      await wrapper.setProps({ domain: overridden, txtOwnershipConfirmedAt: null } as never);
      expect(wrapper.get(outcomeAlert).text()).toBe('web.domains.verify_outcome.record_not_found');

      await wrapper.setProps({
        domain: { ...overridden, vhost_fetch_failed_at: laterCheck.getTime() / 1000 + 10 },
      } as never);
      expect(wrapper.get(outcomeAlert).text()).toBe('web.domains.verify_outcome.record_not_found');
    });

    const routingPendingCheck = async () => {
      mockVerifyDomain.mockResolvedValueOnce({
        record: createDomain({
          verified: true,
          resolving: false,
          vhost: { last_monitored_unix: manualCheck, status: 'DNS_INCORRECT' },
        }),
        details: { dns_outcome: 'validated', dns_indeterminate: false },
      });
      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();
      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.routing_pending');
      return wrapper;
    };

    it('clears "routing pending" once a later check shows the domain resolving', async () => {
      const wrapper = await routingPendingCheck();

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: laterCheck, status: 'PENDING_SSL' },
        }),
      } as never);

      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    it('keeps "routing pending" when a later TXT confirmation arrives but routing is still wrong', async () => {
      const wrapper = await routingPendingCheck();

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          resolving: false,
          updated: laterCheck,
          vhost: { last_monitored_unix: manualCheck, status: 'DNS_INCORRECT' },
        }),
        txtOwnershipConfirmedAt: laterCheck.getTime() / 1000,
      } as never);

      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.routing_pending');
    });

    it('keeps "routing pending" while later checks find the domain not resolving', async () => {
      const wrapper = await routingPendingCheck();

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          resolving: false,
          vhost: { last_monitored_unix: laterCheck, status: 'DNS_INCORRECT' },
        }),
      } as never);

      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.routing_pending');
    });

    describe('a check that left the certificate check out', () => {
      const failedAt = 1_800_000_000;
      const failedCertificate = {
        verified: true,
        resolving: true,
        vhost: { last_monitored_unix: manualCheck, status: 'PENDING_SSL', has_ssl: false },
        certificate_issuance_failure: {
          failed_at: failedAt,
          reason: 'caa',
          renewal: false,
          failures: 1,
        },
      };

      const skippedCheck = async () => {
        mockVerifyDomain.mockResolvedValueOnce({
          record: createDomain(failedCertificate),
          details: {
            dns_outcome: 'validated',
            tls_probe_skipped: true,
            tls_probe_retry_at: failedAt + 720,
          },
        });
        const wrapper = mountComponent();
        await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
        await flushPromises();
        expect(wrapper.find(outcomeAlert).text()).toContain(
          'web.domains.verify_outcome.certificate_check_skipped'
        );
        return wrapper;
      };

      // The scheduled checks go on during the wait. One that finds the same
      // failed certificate must not take away the time to check again.
      it('keeps the notice while a later check finds the same failed certificate', async () => {
        const wrapper = await skippedCheck();

        await wrapper.setProps({
          domain: createDomain({
            ...failedCertificate,
            vhost: { ...failedCertificate.vhost, last_monitored_unix: laterCheck },
          }),
        } as never);

        expect(wrapper.find(outcomeAlert).text()).toContain(
          'web.domains.verify_outcome.certificate_check_skipped'
        );
      });

      // Caddy's events move neither the probe timestamp nor `updated`. The wait
      // counts from the last failure, so a later one makes the time shown wrong.
      it('clears the notice when a later certificate request failed', async () => {
        const wrapper = await skippedCheck();

        await wrapper.setProps({
          domain: createDomain({
            ...failedCertificate,
            certificate_issuance_failure: {
              ...failedCertificate.certificate_issuance_failure,
              failed_at: failedAt + 300,
              failures: 2,
            },
          }),
        } as never);

        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
      });

      it('clears the notice when the certificate was issued', async () => {
        const wrapper = await skippedCheck();

        await wrapper.setProps({
          domain: createDomain({ ...failedCertificate, certificate_issuance_failure: null }),
        } as never);

        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
      });
    });

    it('clears "ownership verified" once a later check shows the domain live', async () => {
      mockVerifyDomain.mockResolvedValueOnce({
        record: createDomain({ verified: true, vhost: null }),
        details: { dns_outcome: 'validated', dns_indeterminate: false },
      });
      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();
      expect(wrapper.find(outcomeAlert).text()).toBe(
        'web.domains.verify_outcome.ownership_verified'
      );

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: laterCheck, has_ssl: true, status: 'ACTIVE_SSL' },
        }),
      } as never);

      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    // Caddy reports a failed issuance through its own event. It is stored
    // apart from the domain record, so neither the probe timestamp nor
    // `updated` moves when it arrives.
    describe('a certificate issuance failure reported after the check', () => {
      const awaitingCertificate = {
        verified: true,
        resolving: true,
        vhost: { last_monitored_unix: manualCheck, status: 'PENDING_SSL', has_ssl: false },
      };
      const issuanceFailure = {
        failed_at: manualCheck.getTime() / 1000 + 5,
        reason: 'caa',
        renewal: false,
        failures: 1,
      };

      const certificatePendingCheck = async () => {
        mockVerifyDomain.mockResolvedValueOnce({
          record: createDomain(awaitingCertificate),
          details: { dns_outcome: 'validated', dns_indeterminate: false },
        });
        const wrapper = mountComponent();
        await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
        await flushPromises();
        expect(wrapper.find(outcomeAlert).text()).toBe(
          'web.domains.verify_outcome.certificate_pending'
        );
        return wrapper;
      };

      it('clears "certificate pending" although the probe timestamp is unchanged', async () => {
        const wrapper = await certificatePendingCheck();

        await wrapper.setProps({
          domain: createDomain({
            ...awaitingCertificate,
            certificate_issuance_failure: issuanceFailure,
          }),
        } as never);

        expect(wrapper.find(outcomeAlert).exists()).toBe(false);
      });

      it('keeps "certificate pending" for a re-read that reports no failure', async () => {
        const wrapper = await certificatePendingCheck();

        await wrapper.setProps({
          domain: createDomain({ ...awaitingCertificate, certificate_issuance_failure: null }),
        } as never);

        expect(wrapper.find(outcomeAlert).text()).toBe(
          'web.domains.verify_outcome.certificate_pending'
        );
      });

      it('keeps "routing pending": a failure says nothing about where the domain points', async () => {
        const wrapper = await routingPendingCheck();

        await wrapper.setProps({
          domain: createDomain({
            verified: true,
            resolving: false,
            vhost: { last_monitored_unix: manualCheck, status: 'DNS_INCORRECT' },
            certificate_issuance_failure: issuanceFailure,
          }),
        } as never);

        expect(wrapper.find(outcomeAlert).text()).toBe(
          'web.domains.verify_outcome.routing_pending'
        );
      });
    });

    // The same rules apply to a result the page passed in (verifyResult).
    it('keeps the page\'s result for the refetch of that check, and clears it on a newer one', async () => {
      const checked = {
        verified: true,
        resolving: false,
        vhost: { last_monitored_unix: manualCheck, status: 'DNS_INCORRECT' },
      };
      const wrapper = mountComponent({
        verifyResult: {
          record: createDomain(checked),
          details: { dns_outcome: 'validated', dns_indeterminate: false },
        },
      });

      await wrapper.setProps({ domain: createDomain(checked) } as never);
      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.routing_pending');

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: laterCheck, status: 'PENDING_SSL' },
        }),
      } as never);
      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    it('clears "routing pending" once a later check finds the domain unverified', async () => {
      const wrapper = await routingPendingCheck();

      await wrapper.setProps({
        domain: createDomain({
          verified: false,
          vhost: { last_monitored_unix: laterCheck, status: 'DNS_INCORRECT' },
        }),
      } as never);

      expect(wrapper.find(outcomeAlert).exists()).toBe(false);
    });

    it('keeps the alert while later checks still find the domain unverified', async () => {
      const wrapper = await failedCheck();

      await wrapper.setProps({
        domain: createDomain({ verified: false, vhost: { last_monitored_unix: laterCheck } }),
      } as never);

      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.record_not_found');
    });

    it('keeps the alert for the refetch of the same check', async () => {
      mockVerifyDomain.mockResolvedValueOnce({
        record: createDomain({ verified: true, vhost: { last_monitored_unix: manualCheck } }),
        details: { dns_outcome: 'override_held', dns_indeterminate: false },
      });
      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();

      await wrapper.setProps({
        domain: createDomain({ verified: true, vhost: { last_monitored_unix: manualCheck } }),
      } as never);

      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.record_not_found');
    });

    it('keeps the alert when a later check leaves an operator override in place', async () => {
      // The override keeps the domain verified while the TXT record is missing,
      // so a newer verified read does not mean the record was found.
      mockVerifyDomain.mockResolvedValueOnce({
        record: createDomain({ verified: true, vhost: { last_monitored_unix: manualCheck } }),
        details: { dns_outcome: 'override_held', dns_indeterminate: false },
      });
      const wrapper = mountComponent();
      await wrapper.find('[data-testid="verify-domain-details-button"]').trigger('click');
      await flushPromises();

      await wrapper.setProps({
        domain: createDomain({
          verified: true,
          resolving: true,
          vhost: { last_monitored_unix: laterCheck, status: 'PENDING_SSL' },
        }),
      } as never);

      expect(wrapper.find(outcomeAlert).text()).toBe('web.domains.verify_outcome.record_not_found');
    });
  });

  describe('accessibility', () => {
    it('the verify action is a real button with a text label', () => {
      const button = mountComponent().find('[data-testid="verify-domain-details-button"]');

      expect(button.element.tagName).toBe('BUTTON');
      expect(button.attributes('type')).toBe('button');
      expect(button.text()).toBe('web.domains.verify_domain');
      expect(button.attributes('aria-busy')).toBe('false');
      expect(button.find('.o-icon').exists()).toBe(true);
    });

    it('keeps the manual action focusable without accepting another check while busy', async () => {
      const wrapper = mountComponent();
      const button = wrapper.get('[data-testid="verify-domain-details-button"]');
      mockIsLoading.value = true;
      await wrapper.vm.$nextTick();

      expect(button.attributes('disabled')).toBeUndefined();
      expect(button.attributes('aria-busy')).toBe('true');
      expect(button.text()).toBe('web.COMMON.processing');
      expect(button.attributes('aria-disabled')).toBe('true');
      await button.trigger('click');
      expect(mockVerifyDomain).not.toHaveBeenCalled();
    });

    it('a failed attempt cannot shorten the cooldown of a successful retry', async () => {
      vi.useFakeTimers();
      try {
        mockVerifyDomain.mockResolvedValueOnce(undefined).mockResolvedValueOnce({
          record: createDomain(),
          details: { dns_outcome: 'failed' },
        });
        const wrapper = mountComponent();
        const button = wrapper.get('[data-testid="verify-domain-details-button"]');

        await button.trigger('click');
        await vi.advanceTimersByTimeAsync(1000);
        await button.trigger('click');
        await vi.advanceTimersByTimeAsync(2000);
        await button.trigger('click');
        expect(mockVerifyDomain).toHaveBeenCalledTimes(2);
        expect(button.attributes('aria-disabled')).toBe('true');
        expect(wrapper.get('[data-testid="verify-outcome-alert"]').text()).toContain('record_not_found');

        await vi.advanceTimersByTimeAsync(1000);
        await button.trigger('click');
        expect(mockVerifyDomain).toHaveBeenCalledTimes(3);
      } finally {
        vi.useRealTimers();
      }
    });

    it('names each copy button by record and field, including after a successful copy', async () => {
      const writeText = vi.fn().mockResolvedValue(undefined);
      const navigatorSpy = vi.spyOn(window, 'navigator', 'get').mockReturnValue({
        clipboard: { writeText },
      } as unknown as Navigator);
      const wrapper = mountComponent();

      try {
        const rows = wrapper.findAllComponents({ name: 'DetailField' });
        const buttons = rows.map((row) => row.get('button'));
        const contexts = ['TXT', 'CNAME'].flatMap((record) =>
          ['type', 'host', 'value'].map((field) => `${record} web.COMMON.${field}`)
        );
        expect(buttons.map((button) => button.attributes('aria-label'))).toEqual(
          contexts.map((context) => `web.LABELS.copy_to_clipboard – ${context}`)
        );

        await buttons[1].trigger('click');
        await flushPromises();
        expect(writeText).toHaveBeenCalledExactlyOnceWith('_onetime-challenge-abc123.test');
        expect(buttons[1].attributes('aria-label')).toBe('web.STATUS.copied – TXT web.COMMON.host');
      } finally {
        wrapper.unmount();
        navigatorSpy.mockRestore();
      }
    });

    it('uses the current address record type when the domain changes', async () => {
      const wrapper = mountComponent();
      await wrapper.setProps({ domain: createDomain({ is_apex: true, trd: '' }) } as never);
      const step = wrapper.get('[data-testid="verify-address-record"]');
      expect(step.get('button').attributes('aria-label')).toBe(
        'web.LABELS.copy_to_clipboard – ALIAS / ANAME web.COMMON.type'
      );
    });

    it('the TXT value copy button copies the challenge value', () => {
      const wrapper = mountComponent();
      const copyButtons = wrapper.findAllComponents({ name: 'CopyButton' });

      expect(copyButtons[1].props('text')).toBe('_onetime-challenge-abc123.test');
      expect(copyButtons[2].props('text')).toBe('f00dfeed');
    });

    it('steps are an ordered list with a heading each', () => {
      const wrapper = mountComponent();

      expect(wrapper.find('ol').findAll('li')).toHaveLength(3);
      expect(wrapper.find('ol').findAll('li h3')).toHaveLength(3);
    });
  });
});

// Step 1 shows txt_validation_record, the A-label name the server queries,
// as a host relative to the zone; the copy button copies the host.
describe('VerifyDomainDetails TXT record name (step 1)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockIsLoading.value = false;
    mockError.value = null;
    setDomainValidationStrategy('caddy_on_demand');
  });

  const idnDomain = (overrides = {}) =>
    createDomain({
      display_domain: 'bücher.example.com',
      trd: 'bücher',
      txt_validation_host: '_onetime-challenge-abc1234.xn--bcher-kva',
      txt_validation_record: '_onetime-challenge-abc1234.xn--bcher-kva.example.com',
      txt_validation_record_display: '_onetime-challenge-abc1234.bücher.example.com',
      ...overrides,
    });
  const hostField = (wrapper: ReturnType<typeof mountComponent>) => fieldsOf(wrapper)[1];
  const hostCopyText = (wrapper: ReturnType<typeof mountComponent>) =>
    wrapper.findAllComponents({ name: 'CopyButton' })[1].props('text');
  const hint = '[data-testid="txt-record-display-name"]';

  it('Unicode subdomain: the A-label host, copied as shown, with the display spelling as a hint', () => {
    const wrapper = mountComponent({ domain: idnDomain() });

    expect(hostField(wrapper)).toEqual({
      label: 'web.COMMON.host',
      value: '_onetime-challenge-abc1234.xn--bcher-kva',
      appendix: '.example.com',
    });
    expect(hostCopyText(wrapper)).toBe('_onetime-challenge-abc1234.xn--bcher-kva');
    expect(wrapper.find(hint).text()).toContain('web.domains.dns.display_name_hint');
    expect(wrapper.find(`${hint} span`).text()).toBe(
      '_onetime-challenge-abc1234.bücher.example.com'
    );
  });

  it('a host stored as typed by an earlier version: still the A-label host', () => {
    const wrapper = mountComponent({
      domain: idnDomain({ txt_validation_host: '_onetime-challenge-abc1234.bücher' }),
    });

    expect(hostField(wrapper).value).toBe('_onetime-challenge-abc1234.xn--bcher-kva');
    expect(hostCopyText(wrapper)).toBe('_onetime-challenge-abc1234.xn--bcher-kva');
  });

  it('Unicode registrable domain: the zone in A-label form', () => {
    const wrapper = mountComponent({
      domain: idnDomain({
        display_domain: 'bücher.de',
        base_domain: 'bücher.de',
        trd: '',
        is_apex: true,
        txt_validation_host: '_onetime-challenge-abc1234',
        txt_validation_record: '_onetime-challenge-abc1234.xn--bcher-kva.de',
        txt_validation_record_display: '_onetime-challenge-abc1234.bücher.de',
      }),
    });

    expect(hostField(wrapper)).toMatchObject({
      value: '_onetime-challenge-abc1234',
      appendix: '.xn--bcher-kva.de',
    });
  });

  it('ASCII name: no hint', () => {
    const wrapper = mountComponent({
      domain: createDomain({
        txt_validation_record: '_onetime-challenge-abc123.test.example.com',
        txt_validation_record_display: '_onetime-challenge-abc123.test.example.com',
      }),
    });

    expect(hostField(wrapper)).toMatchObject({
      value: '_onetime-challenge-abc123.test',
      appendix: '.example.com',
    });
    expect(wrapper.find(hint).exists()).toBe(false);
  });

  it('no txt_validation_record: the stored host and base domain, no hint', () => {
    const wrapper = mountComponent({
      domain: idnDomain({
        txt_validation_host: '_onetime-challenge-abc1234.bücher',
        txt_validation_record: null,
      }),
    });

    expect(hostField(wrapper)).toMatchObject({
      value: '_onetime-challenge-abc1234.bücher',
      appendix: '.example.com',
    });
    expect(wrapper.find(hint).exists()).toBe(false);
  });
});

// Step 2 shows the address record name in A-label form (display_domain_ascii)
// as a host relative to the zone; the copy button copies the host.
describe('VerifyDomainDetails address record name (step 2)', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockIsLoading.value = false;
    mockError.value = null;
    setDomainValidationStrategy('caddy_on_demand');
  });

  const addressRow = (wrapper: ReturnType<typeof mountComponent>) =>
    wrapper.find('[data-testid="verify-address-record"]');
  const hostField = (wrapper: ReturnType<typeof mountComponent>) =>
    fieldsOf(addressRow(wrapper))[1];
  const hostCopyText = (wrapper: ReturnType<typeof mountComponent>) =>
    addressRow(wrapper).findAllComponents({ name: 'CopyButton' })[1].props('text');
  const hint = '[data-testid="address-record-display-name"]';

  it('Unicode subdomain: the A-label host, copied as shown, with the typed spelling as a hint', () => {
    const wrapper = mountComponent({
      domain: createDomain({
        display_domain: 'bücher.example.com',
        display_domain_ascii: 'xn--bcher-kva.example.com',
        trd: 'bücher',
      }),
    });

    expect(hostField(wrapper)).toEqual({
      label: 'web.COMMON.host',
      value: 'xn--bcher-kva',
      appendix: '.example.com',
    });
    expect(hostCopyText(wrapper)).toBe('xn--bcher-kva');
    expect(addressRow(wrapper).find(hint).text()).toContain('web.domains.dns.display_name_hint');
    expect(addressRow(wrapper).find(`${hint} span`).text()).toBe('bücher.example.com');
  });

  it("Unicode apex: '@' and the A-label zone", () => {
    const wrapper = mountComponent({
      domain: createDomain({
        display_domain: 'bücher.de',
        display_domain_ascii: 'xn--bcher-kva.de',
        base_domain: 'bücher.de',
        trd: '',
        is_apex: true,
      }),
    });

    expect(hostField(wrapper)).toMatchObject({ value: '@', appendix: 'xn--bcher-kva.de' });
    expect(addressRow(wrapper).find(`${hint} span`).text()).toBe('bücher.de');
  });

  it('ASCII name: no hint', () => {
    const wrapper = mountComponent({
      domain: createDomain({ display_domain_ascii: 'test.example.com' }),
    });

    expect(hostField(wrapper)).toMatchObject({ value: 'test', appendix: '.example.com' });
    expect(wrapper.find(hint).exists()).toBe(false);
  });

  it('no display_domain_ascii: the typed trd and base domain, no hint', () => {
    const wrapper = mountComponent({
      domain: createDomain({
        display_domain: 'bücher.example.com',
        display_domain_ascii: null,
        trd: 'bücher',
      }),
    });

    expect(hostField(wrapper)).toMatchObject({ value: 'bücher', appendix: '.example.com' });
    expect(wrapper.find(hint).exists()).toBe(false);
  });
});

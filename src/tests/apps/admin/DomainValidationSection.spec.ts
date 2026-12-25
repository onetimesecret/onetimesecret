// src/tests/apps/admin/DomainValidationSection.spec.ts

import { flushPromises, mount, VueWrapper } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

const mockApi = {
  get: vi.fn(),
  post: vi.fn(),
  put: vi.fn(),
  delete: vi.fn(),
};
vi.mock('@/shared/composables/useApi', () => ({ useApi: () => mockApi }));

// Deterministic, bootstrap-free date rendering.
vi.mock('@/utils/format', () => ({
  formatDisplayDateTime: (d: Date) => `DT:${d.toISOString()}`,
}));

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: {
    name: 'OIcon',
    template: '<span class="o-icon" :data-name="name" />',
    props: ['collection', 'name', 'class', 'size', 'aria-label'],
  },
}));

import DomainValidationSection from '@/apps/admin/components/domains/DomainValidationSection.vue';
import { createTestI18n } from '@tests/setup';
import { captureConsole } from '@tests/utils/appLogs';

const i18n = createTestI18n();

const EXTID = 'cd_abc123';
const STRATEGY_URL = `/api/colonel/domains/${EXTID}/strategy`;

function record(overrides: Record<string, unknown> = {}) {
  return {
    domain_id: 'cd1',
    extid: EXTID,
    display_domain: 'secrets.example.com',
    verification_state: 'verified',
    verified: true,
    resolving: true,
    ready: true,
    txt_validation_record_display: '_onetime-challenge-abc.secrets.example.com',
    certificate_issuance_failure: null,
    ...overrides,
  };
}

function validation(
  parts: {
    strategy?: Record<string, unknown>;
    ownership?: Record<string, unknown>;
    routing?: Record<string, unknown>;
    certificate?: Record<string, unknown>;
  } = {}
) {
  return {
    strategy: {
      effective: 'approximated',
      source: 'install',
      override: null,
      stored: null,
      stored_ignored: false,
      install: 'approximated',
      install_allows_override: true,
      choices: ['approximated', 'caddy_on_demand'],
      ...parts.strategy,
    },
    ownership: {
      verified: true,
      by_override: false,
      txt_pass_at: 1700000000,
      unconfirmed_since: null,
      ...parts.ownership,
    },
    routing: {
      resolving: true,
      vhost_status: null,
      vhost_status_message: null,
      vhost_source: null,
      vhost_fetch_failed_at: null,
      ...parts.routing,
    },
    certificate: {
      ready: true,
      has_ssl: true,
      certificate_obtained_since_probe: null,
      ...parts.certificate,
    },
  };
}

function strategyAck(details: Record<string, unknown> = {}) {
  return {
    data: {
      shrimp: '',
      record: record(),
      details: {
        status: 'planned',
        refused: false,
        previous: null,
        requested: 'caddy_on_demand',
        effective_before: 'approximated',
        effective_after: 'caddy_on_demand',
        install_strategy: 'approximated',
        dry_run: true,
        ...details,
      },
    },
  };
}

describe('DomainValidationSection', () => {
  let wrapper: VueWrapper;

  const mountSection = (props: Record<string, unknown> = {}) =>
    mount(DomainValidationSection, {
      props: { extid: EXTID, record: record(), validation: validation(), ...props },
      global: { plugins: [i18n] },
    });

  const find = (testid: string) => wrapper.find(`[data-testid="${testid}"]`);

  async function preview(choice: string): Promise<void> {
    await find('strategy-select').setValue(choice);
    await find('strategy-preview').trigger('click');
    await flushPromises();
  }

  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });
  afterEach(() => wrapper?.unmount());

  describe('summary', () => {
    it('says the read-out is unavailable when the server sent none', () => {
      wrapper = mountSection({ validation: null });

      expect(find('validation-unavailable').exists()).toBe(true);
      expect(find('strategy-change').exists()).toBe(false);
    });

    it('shows the strategy in effect and where it comes from', () => {
      wrapper = mountSection({
        validation: validation({
          strategy: { effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand' },
        }),
      });

      expect(find('validation-effective').text()).toContain(
        'web.admin.domains.validation.strategies.caddy_on_demand'
      );
      expect(find('validation-effective').text()).toContain('caddy_on_demand');
      expect(find('validation-source').text()).toBe(
        'web.admin.domains.validation.summary.sourceDomain'
      );
      expect(find('validation-install').text()).toBe(
        'web.admin.domains.validation.strategies.approximated'
      );
    });

    it('flags a stored strategy the install ignores', () => {
      wrapper = mountSection({
        validation: validation({ strategy: { stored: 'passthrough', stored_ignored: true } }),
      });

      expect(find('validation-stored-ignored').text()).toContain(
        'web.admin.domains.validation.summary.storedIgnoredInvalid'
      );
    });

    it('offers no change control when the install allows no per-domain strategy', () => {
      wrapper = mountSection({
        validation: validation({
          strategy: {
            effective: 'passthrough',
            install: 'passthrough',
            install_allows_override: false,
          },
        }),
      });

      expect(find('validation-no-override').exists()).toBe(true);
      expect(find('strategy-select').exists()).toBe(false);
      expect(find('strategy-preview').exists()).toBe(false);
    });

    it('offers to clear a stored strategy that an install without overrides ignores', async () => {
      mockApi.post.mockResolvedValue(
        strategyAck({
          previous: 'caddy_on_demand',
          requested: null,
          effective_before: 'passthrough',
          effective_after: 'passthrough',
          install_strategy: 'passthrough',
        })
      );
      wrapper = mountSection({
        validation: validation({
          strategy: {
            effective: 'passthrough',
            install: 'passthrough',
            install_allows_override: false,
            stored: 'caddy_on_demand',
            stored_ignored: true,
          },
        }),
      });

      expect(find('validation-no-override').exists()).toBe(true);
      expect(find('strategy-select').exists()).toBe(false);
      expect(find('strategy-clear-stored').exists()).toBe(true);

      await find('strategy-preview').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenCalledWith(
        STRATEGY_URL,
        { strategy: null, dry_run: true },
        undefined
      );
      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.plannedStored'
      );
      await find('strategy-apply').trigger('click');
      expect(wrapper.emitted('apply')).toEqual([
        [{ strategy: null, allowUnconfirmed: false, from: 'passthrough', to: 'passthrough' }],
      ]);
    });
  });

  describe('change control', () => {
    it('starts from the domain own strategy, with the install default as a choice', () => {
      wrapper = mountSection({
        validation: validation({
          strategy: { effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand' },
        }),
      });

      const select = find('strategy-select').element as HTMLSelectElement;
      expect(select.value).toBe('caddy_on_demand');
      expect(Array.from(select.options).map((o) => o.value)).toEqual([
        '',
        'approximated',
        'caddy_on_demand',
      ]);
      // The hint tells "follow the install" from "pin this domain".
      expect(find('strategy-select-hint').text()).toBe(
        'web.admin.domains.validation.change.selectHint'
      );
      expect(select.getAttribute('aria-describedby')).toBe(`domain-strategy-hint-${EXTID}`);
    });

    it('previews with dry_run=true and offers the apply only for a planned change', async () => {
      mockApi.post.mockResolvedValue(strategyAck());
      wrapper = mountSection();
      expect(find('strategy-apply').exists()).toBe(false);

      await preview('caddy_on_demand');

      expect(mockApi.post).toHaveBeenCalledWith(
        STRATEGY_URL,
        { strategy: 'caddy_on_demand', dry_run: true },
        undefined
      );
      expect(find('strategy-plan-status').text()).toBe('planned');
      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.planned'
      );
      expect(find('strategy-apply').exists()).toBe(true);
    });

    it('sends a null strategy to reset to the install default', async () => {
      mockApi.post.mockResolvedValue(strategyAck({ previous: 'caddy_on_demand', requested: null }));
      wrapper = mountSection({
        validation: validation({
          strategy: { effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand' },
        }),
      });

      await preview('');

      expect(mockApi.post).toHaveBeenCalledWith(
        STRATEGY_URL,
        { strategy: null, dry_run: true },
        undefined
      );
    });

    it('emits the previewed change for the page to confirm and apply', async () => {
      mockApi.post.mockResolvedValue(strategyAck());
      wrapper = mountSection();

      await preview('caddy_on_demand');
      await find('strategy-apply').trigger('click');

      expect(wrapper.emitted('apply')).toEqual([
        [
          {
            strategy: 'caddy_on_demand',
            allowUnconfirmed: false,
            from: 'approximated',
            to: 'caddy_on_demand',
          },
        ],
      ]);
      // The section never applies on its own: only the dry run was posted.
      expect(mockApi.post).toHaveBeenCalledTimes(1);
    });

    it('says only the stored value changes when the strategy in effect stays', async () => {
      mockApi.post.mockResolvedValue(
        strategyAck({ requested: 'approximated', effective_after: 'approximated' })
      );
      wrapper = mountSection();

      await preview('approximated');

      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.plannedStored'
      );
      expect(find('strategy-apply').exists()).toBe(true);
    });

    it('locks the inputs while a preview is in flight', async () => {
      let resolve!: (value: unknown) => void;
      mockApi.post.mockReturnValue(
        new Promise((r) => {
          resolve = r;
        })
      );
      wrapper = mountSection();

      await preview('caddy_on_demand');

      expect(find('strategy-select').attributes('disabled')).toBeDefined();
      expect(find('strategy-preview').attributes('disabled')).toBeDefined();

      resolve(strategyAck());
      await flushPromises();

      expect(find('strategy-select').attributes('disabled')).toBeUndefined();
      expect(find('strategy-apply').exists()).toBe(true);
    });

    it('drops a preview answer for a choice a refresh has since replaced', async () => {
      let resolve!: (value: unknown) => void;
      mockApi.post.mockReturnValue(
        new Promise((r) => {
          resolve = r;
        })
      );
      wrapper = mountSection();

      await preview('caddy_on_demand');
      // A refresh shows the domain pinned to approximated; the choice follows.
      await wrapper.setProps({
        validation: validation({ strategy: { source: 'domain', override: 'approximated' } }),
      });
      expect((find('strategy-select').element as HTMLSelectElement).value).toBe('approximated');

      resolve(strategyAck());
      await flushPromises();

      // The caddy_on_demand plan answers a request no longer on screen.
      expect(find('strategy-plan').exists()).toBe(false);
      expect(find('strategy-apply').exists()).toBe(false);
      expect(wrapper.emitted('apply')).toBeUndefined();
    });

    it('does not apply while the page is busy', async () => {
      mockApi.post.mockResolvedValue(strategyAck());
      wrapper = mountSection();

      await preview('caddy_on_demand');
      await wrapper.setProps({ busy: true });
      await find('strategy-apply').trigger('click');

      expect(wrapper.emitted('apply')).toBeUndefined();
    });

    it('says nothing changes for an unchanged preview and offers no apply', async () => {
      mockApi.post.mockResolvedValue(strategyAck({ status: 'unchanged' }));
      wrapper = mountSection();

      await preview('approximated');

      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.unchanged'
      );
      expect(find('strategy-apply').exists()).toBe(false);
    });

    it('explains an unconfirmed refusal and lets the operator allow it', async () => {
      mockApi.post.mockResolvedValueOnce(strategyAck({ status: 'unconfirmed', refused: true }));
      wrapper = mountSection();

      await preview('caddy_on_demand');

      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.refusal.unconfirmed'
      );
      expect(find('strategy-apply').exists()).toBe(false);
      expect(find('strategy-allow-unconfirmed').exists()).toBe(true);

      await find('strategy-allow-unconfirmed-input').setValue(true);
      // A changed request makes the old plan stale.
      expect(find('strategy-plan').exists()).toBe(false);

      mockApi.post.mockResolvedValueOnce(strategyAck());
      await find('strategy-preview').trigger('click');
      await flushPromises();

      expect(mockApi.post).toHaveBeenLastCalledWith(
        STRATEGY_URL,
        { strategy: 'caddy_on_demand', dry_run: true, allow_unconfirmed: true },
        undefined
      );
      await find('strategy-apply').trigger('click');
      expect(wrapper.emitted('apply')?.[0]?.[0]).toMatchObject({ allowUnconfirmed: true });
    });

    it('names other refusals by their own sentence', async () => {
      mockApi.post.mockResolvedValue(strategyAck({ status: 'invalid_strategy', refused: true }));
      wrapper = mountSection();

      await preview('caddy_on_demand');

      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.refusal.invalid_strategy'
      );
      expect(find('strategy-allow-unconfirmed').exists()).toBe(false);
    });

    it('reports a preview whose answer fails the contract', async () => {
      const consoleError = captureConsole('error');
      mockApi.post.mockResolvedValue({ data: { shrimp: '', record: record(), details: {} } });
      wrapper = mountSection();

      await preview('caddy_on_demand');

      expect(find('strategy-preview-error').text()).toBe(
        'web.admin.domains.validation.change.degraded'
      );
      expect(find('strategy-plan').exists()).toBe(false);
      expect(consoleError).toHaveBeenCalledWith(
        expect.stringContaining('Schema validation failed for ColonelDomainStrategyResponse'),
        expect.anything()
      );
    });

    it('confirms a changed strategy and offers to verify now', async () => {
      wrapper = mountSection({
        appliedChange: strategyAck({ status: 'changed', dry_run: false }).data.details,
      });

      expect(find('strategy-changed').text()).toContain(
        'web.admin.domains.validation.change.changed'
      );
      await find('strategy-verify-now').trigger('click');
      expect(wrapper.emitted('verify')).toHaveLength(1);
    });

    it('says only the stored value changed when the strategy in effect stayed', () => {
      wrapper = mountSection({
        appliedChange: strategyAck({
          status: 'changed',
          dry_run: false,
          requested: 'approximated',
          effective_after: 'approximated',
        }).data.details,
      });

      expect(find('strategy-changed').text()).toContain(
        'web.admin.domains.validation.change.changedStored'
      );
    });

    it('keeps a refused apply on screen with its reason, and no changed notice', async () => {
      mockApi.post.mockResolvedValue(strategyAck());
      wrapper = mountSection();
      await preview('caddy_on_demand');

      await wrapper.setProps({
        appliedChange: strategyAck({ status: 'unconfirmed', refused: true, dry_run: false }).data
          .details,
      });

      expect(find('strategy-changed').exists()).toBe(false);
      expect(find('strategy-plan-message').text()).toBe(
        'web.admin.domains.validation.change.refusal.unconfirmed'
      );
      expect(find('strategy-allow-unconfirmed').exists()).toBe(true);
      expect(find('strategy-apply').exists()).toBe(false);
    });
  });

  describe('validation steps', () => {
    it('lists ownership, routing and certificate in order', () => {
      wrapper = mountSection();

      const steps = wrapper.findAll('[data-testid^="validation-step-"][data-state]');
      expect(steps.map((s) => s.attributes('data-testid'))).toEqual([
        'validation-step-ownership',
        'validation-step-routing',
        'validation-step-certificate',
      ]);
      expect(steps.map((s) => s.attributes('data-state'))).toEqual(['passed', 'passed', 'passed']);
      expect(find('validation-step-ownership').text()).toContain(
        'web.admin.domains.validation.steps.ownership.lastPass'
      );
    });

    it('marks ownership held by an operator override', () => {
      wrapper = mountSection({
        validation: validation({ ownership: { by_override: true, txt_pass_at: null } }),
      });

      expect(find('validation-step-ownership').attributes('data-state')).toBe('override');
      expect(find('validation-step-ownership').text()).toContain(
        'web.admin.domains.validation.steps.ownership.noPass'
      );
      expect(find('validation-step-ownership').text()).not.toContain(
        'web.admin.domains.validation.steps.ownership.unconfirmedSince'
      );
    });

    it('warns while TXT checks have been inconclusive since the last pass', () => {
      wrapper = mountSection({
        validation: validation({ ownership: { unconfirmed_since: 1700000500 } }),
      });

      expect(find('validation-step-ownership').attributes('data-state')).toBe('warning');
      expect(find('validation-step-ownership').text()).toContain(
        'web.admin.domains.validation.steps.ownership.unconfirmedSince'
      );
    });

    it('warns about a verified domain with no TXT pass under caddy_on_demand only', async () => {
      wrapper = mountSection({
        validation: validation({
          strategy: { effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand' },
          ownership: { txt_pass_at: null },
        }),
      });

      expect(find('validation-step-ownership').attributes('data-state')).toBe('warning');
      expect(find('validation-step-ownership').text()).toContain(
        'web.admin.domains.validation.steps.ownership.noPassRisk'
      );

      await wrapper.setProps({ validation: validation({ ownership: { txt_pass_at: null } }) });

      expect(find('validation-step-ownership').attributes('data-state')).toBe('passed');
      expect(find('validation-step-ownership').text()).not.toContain(
        'web.admin.domains.validation.steps.ownership.noPassRisk'
      );
    });

    it('shows the edge status and warns when it could not be read', () => {
      wrapper = mountSection({
        validation: validation({
          routing: {
            vhost_status: 'ACTIVE_SSL',
            vhost_source: 'approximated',
            vhost_fetch_failed_at: 1700000900,
          },
        }),
      });

      expect(find('validation-step-routing').attributes('data-state')).toBe('warning');
      expect(find('validation-step-routing').text()).toContain(
        'web.admin.domains.validation.steps.routing.edgeStatus'
      );
      expect(find('validation-step-routing').text()).toContain(
        'web.admin.domains.validation.steps.routing.fetchFailed'
      );
    });

    it('shows the Caddy probe status under caddy_on_demand', () => {
      wrapper = mountSection({
        validation: validation({
          strategy: { effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand' },
          routing: {
            resolving: false,
            vhost_status: 'DNS_INCORRECT',
            vhost_status_message: 'Points elsewhere',
            vhost_source: 'caddy_on_demand',
          },
        }),
      });

      expect(find('validation-step-routing').attributes('data-state')).toBe('pending');
      expect(find('validation-step-routing').text()).toContain(
        'web.admin.domains.validation.steps.routing.edgeStatus'
      );
      expect(find('validation-step-routing').text()).not.toContain(
        'web.admin.domains.validation.steps.observedEarlier'
      );
    });

    it('flags routing and certificate observed under an earlier strategy', () => {
      wrapper = mountSection({
        validation: validation({
          strategy: { effective: 'caddy_on_demand', source: 'domain', override: 'caddy_on_demand' },
          routing: { vhost_status: 'ACTIVE_SSL', vhost_source: 'approximated' },
        }),
      });

      expect(find('validation-step-routing').text()).toContain(
        'web.admin.domains.validation.steps.routing.edgeStatusEarlier'
      );
      for (const key of ['routing', 'certificate']) {
        expect(find(`validation-step-${key}`).attributes('data-state')).toBe('warning');
        expect(find(`validation-step-${key}`).text()).toContain(
          'web.admin.domains.validation.steps.observedEarlier'
        );
      }
    });

    it('labels an earlier status under passthrough without waiting on a verify', () => {
      wrapper = mountSection({
        validation: validation({
          strategy: {
            effective: 'passthrough',
            install: 'passthrough',
            install_allows_override: false,
          },
          routing: { vhost_status: 'ACTIVE_SSL', vhost_source: 'approximated' },
        }),
      });

      expect(find('validation-step-routing').text()).toContain(
        'web.admin.domains.validation.steps.routing.edgeStatusEarlier'
      );
      expect(find('validation-step-routing').attributes('data-state')).toBe('passed');
      expect(find('validation-step-certificate').attributes('data-state')).toBe('passed');
    });

    it('waits on routing and certificate before the domain resolves', () => {
      wrapper = mountSection({
        validation: validation({
          ownership: { verified: false, txt_pass_at: null },
          routing: { resolving: false },
          certificate: { ready: false, has_ssl: false },
        }),
      });

      expect(find('validation-step-ownership').attributes('data-state')).toBe('pending');
      expect(find('validation-step-routing').attributes('data-state')).toBe('pending');
      expect(find('validation-step-certificate').attributes('data-state')).toBe('pending');
    });

    // `ready` is the domain's lifecycle state (ownership and resolving). The
    // certificate step reads `has_ssl`, the last stored edge observation.
    it('waits on the certificate when a ready domain was last seen without one', () => {
      wrapper = mountSection({
        validation: validation({ certificate: { ready: true, has_ssl: false } }),
      });

      const step = find('validation-step-certificate');
      expect(step.attributes('data-state')).toBe('pending');
      expect(step.text()).toContain('web.admin.domains.validation.steps.certificate.notReady');
      expect(step.text()).not.toContain('web.admin.domains.validation.steps.certificate.ready');
    });

    it.each([
      ['null', { ready: true, has_ssl: null }],
      ['absent (an older server)', { ready: true, has_ssl: undefined }],
    ])('shows the certificate as unknown when has_ssl is %s', (_label, certificate) => {
      wrapper = mountSection({ validation: validation({ certificate }) });

      const step = find('validation-step-certificate');
      expect(step.attributes('data-state')).toBe('unknown');
      expect(step.text()).toContain('web.admin.domains.validation.status.unknown');
      expect(step.text()).toContain('web.admin.domains.validation.steps.certificate.notObserved');
      expect(step.text()).not.toContain('web.admin.domains.validation.steps.certificate.ready');
    });

    it('says a certificate is in place only when one was seen', () => {
      wrapper = mountSection({
        validation: validation({ certificate: { ready: false, has_ssl: true } }),
      });

      const step = find('validation-step-certificate');
      expect(step.attributes('data-state')).toBe('passed');
      expect(step.text()).toContain('web.admin.domains.validation.steps.certificate.ready');
    });

    it('fails the certificate step on a current issuance failure', () => {
      wrapper = mountSection({
        record: record({
          certificate_issuance_failure: {
            reason: 'rate_limited',
            failed_at: 1700000000,
            renewal: false,
            failures: 1,
          },
        }),
        validation: validation({ certificate: { ready: false, has_ssl: false } }),
      });

      expect(find('validation-step-certificate').attributes('data-state')).toBe('failed');
      expect(find('validation-step-certificate').text()).toContain(
        'web.admin.domains.validation.steps.certificate.failure'
      );
    });

    it('only warns on a failed renewal while a certificate is in place', () => {
      wrapper = mountSection({
        record: record({
          certificate_issuance_failure: {
            reason: 'rate_limited',
            failed_at: 1700000000,
            renewal: true,
            failures: 2,
          },
        }),
      });

      expect(find('validation-step-certificate').attributes('data-state')).toBe('warning');
      expect(find('validation-step-certificate').text()).toContain(
        'web.admin.domains.validation.steps.certificate.ready'
      );
    });

    it('fails a failed renewal on a ready domain last seen without a certificate', () => {
      wrapper = mountSection({
        record: record({
          certificate_issuance_failure: {
            reason: 'rate_limited',
            failed_at: 1700000000,
            renewal: true,
            failures: 2,
          },
        }),
        validation: validation({ certificate: { ready: true, has_ssl: false } }),
      });

      expect(find('validation-step-certificate').attributes('data-state')).toBe('failed');
    });
  });

  describe('last check', () => {
    it('stays hidden until the page has run a verify', () => {
      wrapper = mountSection();

      expect(find('validation-last-check').exists()).toBe(false);
    });

    it('shows what the last verify on this page found', () => {
      wrapper = mountSection({
        lastVerify: {
          previous_state: 'verified',
          current_state: 'verified',
          changed: false,
          dns_validated: true,
          dns_indeterminate: false,
          dns_message: 'TXT record validated',
          dns_outcome: 'validated',
          ssl_ready: true,
          is_resolving: null,
          error: null,
          message: 'Domain verification completed',
        },
      });

      expect(find('validation-last-check-outcome').text()).toContain('validated');
      expect(find('validation-last-check-message').text()).toContain('TXT record validated');
      expect(find('validation-last-check-ssl').text()).toContain('web.admin.domains.detail.yes');
      expect(find('validation-last-check-resolving').text()).toContain(
        'web.admin.domains.validation.lastCheck.unknown'
      );
      expect(find('validation-last-check-error').exists()).toBe(false);
      expect(find('validation-last-check-tls').exists()).toBe(false);
    });

    it('says that the TLS check was left out after a failed certificate request', () => {
      wrapper = mountSection({
        lastVerify: {
          previous_state: 'verified',
          current_state: 'verified',
          changed: false,
          dns_validated: true,
          dns_outcome: 'validated',
          ssl_ready: false,
          tls_probe_skipped: true,
          tls_probe_retry_at: 1_800_000_720,
          is_resolving: true,
          error: null,
          message: 'Domain verification completed',
        },
      });

      expect(find('validation-last-check-tls').text()).toContain(
        'web.admin.domains.validation.lastCheck.tlsSkipped'
      );
    });
  });
});

<!-- src/apps/admin/components/domains/DomainValidationSection.vue -->

<script setup lang="ts">
  import { strategyLabelKey } from '@/apps/admin/components/domains/domainStrategyLabels';
  import { useAdminMutation } from '@/apps/admin/composables/useAdminMutation';
  import { useAdminDomains } from '@/apps/admin/stores/useAdminDomains';
  import type {
    ColonelDomainDetailRecord,
    ColonelDomainStrategyDetails,
    ColonelDomainValidation,
    ColonelDomainVerifyDetails,
  } from '@/schemas/api/internal/responses/colonel-domains';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { formatDisplayDateTime } from '@/utils/format';
  import { computed, ref, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  /**
   * "Validation" section for {@link AdminDomainDetail}: which validation
   * strategy serves this domain, a control to set or clear the domain's own
   * strategy (ADR-015), and the validation steps with their status.
   *
   * The PREVIEW (dry run) runs here through the store's `setStrategy` verb: it
   * writes nothing and needs no confirmation. The APPLY is emitted to the page,
   * which runs it behind its shared guarded confirm dialog like repair and
   * transfer, then passes the outcome back as `appliedChange`. Apply is only
   * offered behind a preview whose status is `planned`.
   *
   * Everything shown is the server's read-out (`details.validation`); nothing
   * is inferred here beyond picking an icon and a sentence per state.
   */
  const props = defineProps<{
    /** The domain's public id (extid). */
    extid: string;
    /** The full detail record (TXT record name, certificate failure). */
    record: ColonelDomainDetailRecord;
    /** `details.validation` from the detail read; null on an older server. */
    validation: ColonelDomainValidation | null;
    /** The last verify run on this page, if any. */
    lastVerify?: ColonelDomainVerifyDetails | null;
    /** The outcome of the last applied strategy change on this page, if any. */
    appliedChange?: ColonelDomainStrategyDetails | null;
    /** True while the page's guarded dialog is open or a mutation runs. */
    busy?: boolean;
  }>();

  const emit = defineEmits<{
    /** Apply the previewed change; the page confirms and runs it. */
    (
      e: 'apply',
      payload: { strategy: string | null; allowUnconfirmed: boolean; from: string; to: string }
    ): void;
    /** Run the page's verify action. */
    (e: 'verify'): void;
  }>();

  const { t } = useI18n();
  const store = useAdminDomains();

  /** Human name for a canonical strategy; an unknown name is shown as sent. */
  function strategyName(name: string | null | undefined): string {
    const key = strategyLabelKey(name);
    return key ? t(key) : (name ?? '');
  }

  function formatEpoch(seconds: number | null | undefined): string {
    return seconds ? formatDisplayDateTime(new Date(seconds * 1000)) : '';
  }

  // ---- Strategy summary ------------------------------------------------------

  const strategy = computed(() => props.validation?.strategy ?? null);

  /** Why a stored value is not used: the install allows none, or it is not one. */
  const storedIgnoredReason = computed(() => {
    const s = strategy.value;
    if (!s?.stored_ignored) return '';
    return s.install_allows_override
      ? t('web.admin.domains.validation.summary.storedIgnoredInvalid')
      : t('web.admin.domains.validation.summary.storedIgnoredInstall');
  });

  // ---- Change control (preview here, apply through the page) ----------------

  /** '' stands for "install default": a clear. */
  const currentChoice = computed(() => strategy.value?.override ?? '');
  const selected = ref<string>(currentChoice.value);
  const allowUnconfirmed = ref(false);

  /**
   * The change control is offered when the install honors per-domain
   * strategies, and also, to clear it, when a stored value the install
   * ignores would come back into effect if the install changed. The op
   * allows that clear on any install.
   */
  const changeOffered = computed(
    () => Boolean(strategy.value?.install_allows_override || strategy.value?.stored)
  );

  /** One strategy request, as previewed and as applied. */
  interface StrategyRequest {
    strategy: string | null;
    allowUnconfirmed: boolean;
  }

  function currentRequest(): StrategyRequest {
    return { strategy: selected.value || null, allowUnconfirmed: allowUnconfirmed.value };
  }

  function sameRequest(a: StrategyRequest, b: StrategyRequest): boolean {
    return a.strategy === b.strategy && a.allowUnconfirmed === b.allowUnconfirmed;
  }

  const plan = ref<ColonelDomainStrategyDetails | null>(null);
  /**
   * The request `plan` answers, taken when its preview started. Apply sends
   * this, never the live inputs, so the change confirmed is the change
   * previewed.
   */
  const planRequest = ref<StrategyRequest | null>(null);

  const choices = computed(() => strategy.value?.choices ?? []);

  const {
    loading: previewLoading,
    error: previewError,
    run: runPreview,
    reset: resetPreview,
  } = useAdminMutation(async () => {
    const request = currentRequest();
    const result = await store.setStrategy(props.extid, {
      strategy: request.strategy,
      dryRun: true,
      allowUnconfirmed: request.allowUnconfirmed,
    });
    // The inputs changed while this preview was in flight (a refresh reset
    // the choice): the answer is for a request no longer on screen.
    if (!sameRequest(request, currentRequest())) return;
    if (!result) {
      // A 2xx whose payload failed the Zod contract: say so under the button
      // instead of leaving it looking dead.
      throw new Error(t('web.admin.domains.validation.change.degraded'));
    }
    plan.value = result;
    planRequest.value = request;
  });

  /** The controls stay still while a preview or the page's action runs. */
  const inputsLocked = computed(() => previewLoading.value || Boolean(props.busy));

  function clearPlan(): void {
    plan.value = null;
    planRequest.value = null;
  }

  async function onPreview(): Promise<void> {
    resetPreview();
    clearPlan();
    await runPreview();
  }

  function resetPlan(): void {
    clearPlan();
    allowUnconfirmed.value = false;
    resetPreview();
  }

  // A plan describes one request; any change to the request makes it stale.
  watch([selected, allowUnconfirmed], clearPlan);

  // After a refresh shows a different stored strategy, start from it.
  watch(currentChoice, (choice) => {
    selected.value = choice;
    resetPlan();
  });

  // A new applied outcome means the previewed plan has been used up. A
  // refused apply stays on screen in its place, with its reason (and, for
  // `unconfirmed`, the checkbox that allows it): it answers the same request.
  watch(
    () => props.appliedChange,
    (change) => {
      if (!change) return;
      if (change.refused) {
        plan.value = change;
        return;
      }
      resetPlan();
    }
  );

  const applicable = computed(
    () => plan.value?.status === 'planned' && plan.value.refused === false
  );

  /** Shown once the server refused for want of a TXT pass, and while ticked. */
  const showAllowUnconfirmed = computed(
    () => plan.value?.status === 'unconfirmed' || allowUnconfirmed.value
  );

  const REFUSALS = new Set(['invalid_strategy', 'install_passthrough', 'unconfirmed']);

  /** One plain sentence for the preview outcome. */
  const planMessage = computed(() => {
    const p = plan.value;
    if (!p) return '';
    if (p.status === 'planned') {
      // Clearing an ignored value, pinning the install's own strategy, or
      // normalizing an alias changes the stored value only.
      if (p.effective_before === p.effective_after) {
        return t('web.admin.domains.validation.change.plannedStored', {
          to: strategyName(p.effective_after),
        });
      }
      return t('web.admin.domains.validation.change.planned', {
        from: strategyName(p.effective_before),
        to: strategyName(p.effective_after),
      });
    }
    if (p.status === 'unchanged') return t('web.admin.domains.validation.change.unchanged');
    if (REFUSALS.has(p.status)) {
      return t(`web.admin.domains.validation.change.refusal.${p.status}`);
    }
    return t('web.admin.domains.validation.change.refusal.other', { status: p.status });
  });

  function onApply(): void {
    const p = plan.value;
    const request = planRequest.value;
    if (!p || !request || !applicable.value || props.busy) return;
    emit('apply', {
      strategy: request.strategy,
      allowUnconfirmed: request.allowUnconfirmed,
      from: p.effective_before,
      to: p.effective_after,
    });
  }

  const changedNotice = computed(() => {
    const change = props.appliedChange;
    if (change?.status !== 'changed') return '';
    if (change.effective_before === change.effective_after) {
      return t('web.admin.domains.validation.change.changedStored', {
        to: strategyName(change.effective_after),
      });
    }
    return t('web.admin.domains.validation.change.changed', {
      from: strategyName(change.effective_before),
      to: strategyName(change.effective_after),
    });
  });

  // ---- Validation steps ------------------------------------------------------

  type StepState = 'passed' | 'override' | 'pending' | 'failed' | 'warning' | 'unknown';

  interface Step {
    key: 'ownership' | 'routing' | 'certificate';
    title: string;
    state: StepState;
    lines: string[];
  }

  const STATE_STYLE: Record<StepState, { icon: string; className: string }> = {
    passed: { icon: 'check-circle', className: 'text-green-600 dark:text-green-400' },
    override: { icon: 'shield-exclamation', className: 'text-amber-600 dark:text-amber-400' },
    pending: { icon: 'clock', className: 'text-gray-500 dark:text-gray-400' },
    failed: { icon: 'x-circle', className: 'text-red-600 dark:text-red-400' },
    warning: { icon: 'exclamation-triangle', className: 'text-amber-600 dark:text-amber-400' },
    unknown: { icon: 'question-mark-circle', className: 'text-gray-500 dark:text-gray-400' },
  };

  /** The TXT record name as the operator would publish it. */
  const txtRecordName = computed(
    () =>
      props.record.txt_validation_record_display ||
      props.record.txt_validation_record ||
      props.record.txt_validation_host ||
      ''
  );

  function ownershipStep(v: ColonelDomainValidation): Step {
    const o = v.ownership;
    const root = 'web.admin.domains.validation.steps.ownership';
    const lines: string[] = [];
    if (v.strategy.effective === 'passthrough') lines.push(t(`${root}.notChecked`));
    lines.push(
      o.txt_pass_at
        ? t(`${root}.lastPass`, { when: formatEpoch(o.txt_pass_at) })
        : t(`${root}.noPass`)
    );
    // Both risks below withdraw verification on a later check. An operator
    // override is exempt from both (VerifyDomain's ConfirmationWindow and
    // CaddyOnDemandStrategy#never_confirmed?).
    const heldByCheck = o.verified && !o.by_override;
    const unconfirmed = heldByCheck && Boolean(o.unconfirmed_since);
    if (unconfirmed) {
      lines.push(t(`${root}.unconfirmedSince`, { when: formatEpoch(o.unconfirmed_since) }));
    }
    const neverConfirmed =
      heldByCheck && !o.txt_pass_at && v.strategy.effective === 'caddy_on_demand';
    if (neverConfirmed) lines.push(t(`${root}.noPassRisk`));
    if (txtRecordName.value) lines.push(t(`${root}.record`, { name: txtRecordName.value }));

    const state = ownershipState(o, unconfirmed || neverConfirmed);
    return { key: 'ownership', title: t(`${root}.title`), state, lines };
  }

  function ownershipState(
    o: ColonelDomainValidation['ownership'],
    atRisk: boolean
  ): StepState {
    if (o.by_override) return 'override';
    if (!o.verified) return 'pending';
    return atRisk ? 'warning' : 'passed';
  }

  /**
   * The strategy that made the stored edge observation, when it is not the
   * one in effect: the routing and certificate results predate a strategy
   * change. Null when they match or the server does not say.
   */
  function earlierStrategy(v: ColonelDomainValidation): string | null {
    const source = v.routing.vhost_source;
    return source && source !== v.strategy.effective ? source : null;
  }

  /**
   * Under a checking strategy the next verify replaces an earlier strategy's
   * observation; until then a passed step is only "check". Passthrough checks
   * no edge, so nothing replaces it there.
   */
  function staleUntilVerify(v: ColonelDomainValidation): boolean {
    return earlierStrategy(v) !== null && v.strategy.effective !== 'passthrough';
  }

  function earlierObservationLine(v: ColonelDomainValidation): string {
    return t('web.admin.domains.validation.steps.observedEarlier', {
      strategy: strategyName(earlierStrategy(v)),
      effective: strategyName(v.strategy.effective),
    });
  }

  function routingStep(v: ColonelDomainValidation): Step {
    const r = v.routing;
    const root = 'web.admin.domains.validation.steps.routing';
    const lines: string[] = [r.resolving ? t(`${root}.resolving`) : t(`${root}.notResolving`)];
    const earlier = earlierStrategy(v);
    if (r.vhost_status) {
      const status = r.vhost_status_message
        ? `${r.vhost_status} (${r.vhost_status_message})`
        : r.vhost_status;
      lines.push(
        earlier
          ? t(`${root}.edgeStatusEarlier`, { status, strategy: strategyName(earlier) })
          : t(`${root}.edgeStatus`, { status })
      );
    }
    if (r.vhost_fetch_failed_at) {
      lines.push(t(`${root}.fetchFailed`, { when: formatEpoch(r.vhost_fetch_failed_at) }));
    }
    const stale = staleUntilVerify(v);
    if (stale) lines.push(earlierObservationLine(v));

    let state: StepState = r.resolving ? 'passed' : 'pending';
    if (r.resolving && (r.vhost_fetch_failed_at || stale)) state = 'warning';
    return { key: 'routing', title: t(`${root}.title`), state, lines };
  }

  /**
   * What the last stored edge status saw: a certificate, none, or nothing
   * either way (null, or absent from an older server). `certificate.ready` is
   * the domain's lifecycle state and is not read here: a domain can be ready
   * with no certificate.
   */
  const CERTIFICATE_SEEN: { line: string; state: StepState } = { line: 'ready', state: 'passed' };
  const CERTIFICATE_NOT_SEEN: { line: string; state: StepState } = {
    line: 'notReady',
    state: 'pending',
  };
  const CERTIFICATE_NOT_OBSERVED: { line: string; state: StepState } = {
    line: 'notObserved',
    state: 'unknown',
  };

  function certificateObservation(hasSsl: boolean | null | undefined) {
    if (hasSsl === true) return CERTIFICATE_SEEN;
    return hasSsl === false ? CERTIFICATE_NOT_SEEN : CERTIFICATE_NOT_OBSERVED;
  }

  function certificateStep(v: ColonelDomainValidation): Step {
    const c = v.certificate;
    const root = 'web.admin.domains.validation.steps.certificate';
    const failure = props.record.certificate_issuance_failure;
    const observed = certificateObservation(c.has_ssl);
    const lines: string[] = [t(`${root}.${observed.line}`)];
    if (failure) lines.push(t(`${root}.failure`));
    if (c.certificate_obtained_since_probe) lines.push(t(`${root}.obtainedSinceProbe`));
    const stale = staleUntilVerify(v);
    if (stale) lines.push(earlierObservationLine(v));

    let state: StepState = observed.state;
    if (stale && state === 'passed') state = 'warning';
    // A failed renewal leaves the certificate in service: check, not failed.
    if (failure) state = c.has_ssl === true && failure.renewal ? 'warning' : 'failed';
    return { key: 'certificate', title: t(`${root}.title`), state, lines };
  }

  const steps = computed<Step[]>(() => {
    const v = props.validation;
    if (!v) return [];
    return [ownershipStep(v), routingStep(v), certificateStep(v)];
  });

  // ---- Last check (verify run on this page) ----------------------------------

  function yesNoUnknown(value: boolean | null | undefined): string {
    if (value === null || value === undefined) {
      return t('web.admin.domains.validation.lastCheck.unknown');
    }
    return value ? t('web.admin.domains.detail.yes') : t('web.admin.domains.detail.no');
  }

  // Why "Certificate ready" says no without a handshake having been made.
  function tlsSkippedText(check: ColonelDomainVerifyDetails): string {
    if (!check.tls_probe_skipped || !check.tls_probe_retry_at) return '';
    const time = formatDisplayDateTime(new Date(check.tls_probe_retry_at * 1000));
    return t('web.admin.domains.validation.lastCheck.tlsSkipped', { time });
  }

  const lastCheckFields = computed(() => {
    const check = props.lastVerify;
    if (!check) return [];
    const root = 'web.admin.domains.validation.lastCheck';
    const rows = [
      { key: 'outcome', label: t(`${root}.outcome`), value: check.dns_outcome ?? '', mono: true },
      { key: 'message', label: t(`${root}.message`), value: check.dns_message ?? '', mono: false },
      { key: 'ssl', label: t(`${root}.ssl`), value: yesNoUnknown(check.ssl_ready), mono: false },
      { key: 'tls', label: t(`${root}.tls`), value: tlsSkippedText(check), mono: false },
      {
        key: 'resolving',
        label: t(`${root}.resolving`),
        value: yesNoUnknown(check.is_resolving),
        mono: false,
      },
      { key: 'error', label: t(`${root}.error`), value: check.error ?? '', mono: false },
    ];
    return rows.filter((row) => row.value !== '');
  });
</script>

<template>
  <section
    class="rounded-lg border border-gray-200 bg-white shadow-sm dark:border-gray-800 dark:bg-gray-900"
    data-testid="validation-section">
    <div class="border-b border-gray-200 px-6 py-4 dark:border-gray-800">
      <h3 class="text-lg font-medium text-gray-900 dark:text-white">
        {{ t('web.admin.domains.validation.title') }}
      </h3>
      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.domains.validation.description') }}
      </p>
    </div>

    <p
      v-if="!validation || !strategy"
      class="px-6 py-5 text-sm text-gray-500 dark:text-gray-400"
      data-testid="validation-unavailable">
      {{ t('web.admin.domains.validation.unavailable') }}
    </p>

    <template v-else>
      <!-- Strategy summary -->
      <div class="border-b border-gray-200 px-6 py-5 dark:border-gray-800">
        <dl class="grid grid-cols-1 gap-x-6 gap-y-4 sm:grid-cols-3">
          <div>
            <dt
              class="text-xs font-medium tracking-wider text-gray-500 uppercase dark:text-gray-400">
              {{ t('web.admin.domains.validation.summary.effective') }}
            </dt>
            <dd
              class="mt-1 text-sm text-gray-900 dark:text-gray-100"
              data-testid="validation-effective">
              {{ strategyName(strategy.effective) }}
              <span class="ml-1 font-mono text-xs text-gray-400 dark:text-gray-500">{{
                strategy.effective
              }}</span>
            </dd>
          </div>
          <div>
            <dt
              class="text-xs font-medium tracking-wider text-gray-500 uppercase dark:text-gray-400">
              {{ t('web.admin.domains.validation.summary.source') }}
            </dt>
            <dd
              class="mt-1 text-sm text-gray-900 dark:text-gray-100"
              data-testid="validation-source">
              {{
                strategy.source === 'domain'
                  ? t('web.admin.domains.validation.summary.sourceDomain')
                  : t('web.admin.domains.validation.summary.sourceInstall')
              }}
            </dd>
          </div>
          <div>
            <dt
              class="text-xs font-medium tracking-wider text-gray-500 uppercase dark:text-gray-400">
              {{ t('web.admin.domains.validation.summary.install') }}
            </dt>
            <dd
              class="mt-1 text-sm text-gray-900 dark:text-gray-100"
              data-testid="validation-install">
              {{ strategyName(strategy.install) }}
            </dd>
          </div>
        </dl>

        <div
          v-if="strategy.stored_ignored"
          class="mt-4 flex gap-2 rounded-md border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800 dark:border-amber-800 dark:bg-amber-950 dark:text-amber-200"
          role="note"
          data-testid="validation-stored-ignored">
          <OIcon
            collection="heroicons"
            name="exclamation-triangle"
            size="4"
            class="mt-0.5 shrink-0" />
          <div>
            <p>
              {{
                t('web.admin.domains.validation.summary.storedIgnored', {
                  value: strategy.stored ?? '',
                })
              }}
            </p>
            <p class="mt-1 text-xs">{{ storedIgnoredReason }}</p>
          </div>
        </div>
      </div>

      <!-- Change control -->
      <div
        class="border-b border-gray-200 px-6 py-5 dark:border-gray-800"
        data-testid="strategy-change">
        <h4 class="text-sm font-semibold text-gray-900 dark:text-white">
          {{ t('web.admin.domains.validation.change.title') }}
        </h4>

        <p
          v-if="!strategy.install_allows_override"
          class="mt-1 text-sm text-gray-500 dark:text-gray-400"
          data-testid="validation-no-override">
          {{
            t('web.admin.domains.validation.change.noOverride', {
              strategy: strategyName(strategy.install),
            })
          }}
        </p>

        <template v-if="changeOffered">
          <div class="mt-3 flex flex-wrap items-end gap-3">
            <div
              v-if="strategy.install_allows_override"
              class="min-w-[16rem] flex-1">
              <label
                :for="`domain-strategy-select-${extid}`"
                class="mb-1 block text-xs font-medium text-gray-500 dark:text-gray-400">
                {{ t('web.admin.domains.validation.change.selectLabel') }}
              </label>
              <select
                :id="`domain-strategy-select-${extid}`"
                v-model="selected"
                :disabled="inputsLocked"
                :aria-describedby="`domain-strategy-hint-${extid}`"
                data-testid="strategy-select"
                class="w-full rounded-md border border-gray-300 px-3 py-2 text-sm text-gray-900 focus:border-brand-500 focus:ring-brand-500 disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:bg-gray-800 dark:text-white">
                <option value="">
                  {{
                    t('web.admin.domains.validation.change.installDefault', {
                      strategy: strategyName(strategy.install),
                    })
                  }}
                </option>
                <option
                  v-for="choice in choices"
                  :key="choice"
                  :value="choice">
                  {{ strategyName(choice) }}
                </option>
              </select>
            </div>
            <p
              v-else
              class="min-w-[16rem] flex-1 text-sm text-gray-700 dark:text-gray-300"
              data-testid="strategy-clear-stored">
              {{ t('web.admin.domains.validation.change.clearStored') }}
            </p>
            <button
              type="button"
              data-testid="strategy-preview"
              :disabled="inputsLocked"
              class="inline-flex items-center gap-1 rounded-md border border-gray-300 px-4 py-2 text-sm font-medium text-gray-700 hover:bg-gray-50 focus:ring-2 focus:ring-brand-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:text-gray-300 dark:hover:bg-gray-700"
              @click="onPreview">
              <OIcon
                v-if="previewLoading"
                collection="heroicons"
                name="arrow-path"
                size="4"
                class="animate-spin motion-reduce:animate-none" />
              {{ t('web.admin.domains.actions.preview') }}
            </button>
          </div>
          <p
            v-if="strategy.install_allows_override"
            :id="`domain-strategy-hint-${extid}`"
            class="mt-1 text-xs text-gray-500 dark:text-gray-400"
            data-testid="strategy-select-hint">
            {{ t('web.admin.domains.validation.change.selectHint') }}
          </p>

          <p
            v-if="previewError"
            class="mt-3 text-sm text-red-700 dark:text-red-300"
            role="alert"
            data-testid="strategy-preview-error">
            {{ previewError }}
          </p>

          <div
            v-if="plan"
            class="mt-4 rounded-md bg-gray-50 px-3 py-2 text-sm text-gray-700 dark:bg-gray-800 dark:text-gray-300"
            role="status"
            data-testid="strategy-plan">
            <p data-testid="strategy-plan-message">{{ planMessage }}</p>
            <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
              <span
                class="font-mono"
                data-testid="strategy-plan-status"
                >{{ plan.status }}</span
              >
            </p>
          </div>

          <div
            v-if="showAllowUnconfirmed"
            class="mt-3"
            data-testid="strategy-allow-unconfirmed">
            <label class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-300">
              <input
                v-model="allowUnconfirmed"
                type="checkbox"
                :disabled="inputsLocked"
                data-testid="strategy-allow-unconfirmed-input"
                class="h-4 w-4 rounded border-gray-300 text-brand-600 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-800" />
              {{ t('web.admin.domains.validation.change.allowUnconfirmed') }}
            </label>
            <p class="mt-1 ml-6 text-xs text-amber-700 dark:text-amber-300">
              {{ t('web.admin.domains.validation.change.allowUnconfirmedHint') }}
            </p>
          </div>

          <button
            v-if="applicable"
            type="button"
            data-testid="strategy-apply"
            :disabled="busy"
            class="mt-4 inline-flex items-center gap-1 rounded-md bg-amber-600 px-4 py-2 text-sm font-semibold text-white hover:bg-amber-700 focus:ring-2 focus:ring-amber-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50"
            @click="onApply">
            <OIcon
              collection="heroicons"
              name="adjustments-horizontal"
              size="4" />
            {{ t('web.admin.domains.validation.change.apply') }}
          </button>
        </template>

        <div
          v-if="changedNotice"
          class="mt-4 flex flex-wrap items-center gap-3 rounded-md border border-green-200 bg-green-50 p-3 text-sm text-green-800 dark:border-green-800 dark:bg-green-950 dark:text-green-200"
          role="status"
          data-testid="strategy-changed">
          <OIcon
            collection="heroicons"
            name="check-circle"
            size="4"
            class="shrink-0" />
          <p class="min-w-0 flex-1">{{ changedNotice }}</p>
          <button
            type="button"
            data-testid="strategy-verify-now"
            :disabled="busy"
            class="inline-flex items-center gap-1 rounded-md border border-green-300 px-3 py-1.5 text-sm font-medium text-green-800 hover:bg-green-100 focus:ring-2 focus:ring-green-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:border-green-700 dark:text-green-200 dark:hover:bg-green-900/40"
            @click="emit('verify')">
            <OIcon
              collection="heroicons"
              name="shield-check"
              size="4" />
            {{ t('web.admin.domains.validation.change.verifyNow') }}
          </button>
        </div>
      </div>

      <!-- Validation steps -->
      <div class="px-6 py-5">
        <h4 class="text-sm font-semibold text-gray-900 dark:text-white">
          {{ t('web.admin.domains.validation.steps.title') }}
        </h4>
        <ol class="mt-3 space-y-4">
          <li
            v-for="(step, index) in steps"
            :key="step.key"
            class="flex gap-3"
            :data-testid="`validation-step-${step.key}`"
            :data-state="step.state">
            <OIcon
              collection="heroicons"
              :name="STATE_STYLE[step.state].icon"
              size="5"
              :class="['mt-0.5 shrink-0', STATE_STYLE[step.state].className]" />
            <div class="min-w-0">
              <p class="text-sm font-medium text-gray-900 dark:text-white">
                {{ index + 1 }}. {{ step.title }}
                <span
                  :class="['ml-2 text-xs font-medium', STATE_STYLE[step.state].className]"
                  :data-testid="`validation-step-${step.key}-status`">
                  {{ t(`web.admin.domains.validation.status.${step.state}`) }}
                </span>
              </p>
              <p
                v-for="(line, lineIndex) in step.lines"
                :key="lineIndex"
                class="mt-1 text-sm break-words text-gray-600 dark:text-gray-400">
                {{ line }}
              </p>
            </div>
          </li>
        </ol>

        <!-- Last verify run on this page -->
        <div
          v-if="lastCheckFields.length"
          class="mt-6 border-t border-gray-200 pt-4 dark:border-gray-800"
          data-testid="validation-last-check">
          <h4 class="text-sm font-semibold text-gray-900 dark:text-white">
            {{ t('web.admin.domains.validation.lastCheck.title') }}
          </h4>
          <dl class="mt-3 grid grid-cols-1 gap-x-6 gap-y-3 sm:grid-cols-2">
            <div
              v-for="field in lastCheckFields"
              :key="field.key"
              :data-testid="`validation-last-check-${field.key}`">
              <dt
                class="text-xs font-medium tracking-wider text-gray-500 uppercase dark:text-gray-400">
                {{ field.label }}
              </dt>
              <dd
                :class="[
                  'mt-1 text-sm break-words text-gray-900 dark:text-gray-100',
                  field.mono ? 'font-mono' : '',
                ]">
                {{ field.value }}
              </dd>
            </div>
          </dl>
        </div>
      </div>
    </template>
  </section>
</template>

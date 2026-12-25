<!-- src/apps/admin/views/AdminEmailTools.vue -->

<script setup lang="ts">

  import EmailDeliverabilitySection from '@/apps/admin/components/EmailDeliverabilitySection.vue';
  import { AdminConfirmDialog, StatCard } from '@/apps/admin/components/kit';
  import { useAdminMutation } from '@/apps/admin/composables/useAdminMutation';
  import { useResourceFetch } from '@/apps/admin/composables/useResourceFetch';
  import type {
    ColonelEmailTemplate,
    ColonelEmailTestDetails,
  } from '@/schemas/api/internal/responses/colonel-emailtools';
  import {
    colonelEmailConfigResponseSchema,
    colonelEmailTemplatesResponseSchema,
    colonelEmailPreviewResponseSchema,
    colonelEmailTestResponseSchema,
  } from '@/schemas/api/internal/responses/colonel-emailtools';
  import { colonelEmailProviderStatusResponseSchema } from '@/schemas/api/internal/responses/colonel-deliverability';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useApi } from '@/shared/composables/useApi';
  import { useNotificationsStore } from '@/shared/stores/notificationsStore';
  import { gracefulParse } from '@/utils/schemaValidation';
  import { computed, onMounted, ref } from 'vue';
  import { useI18n } from 'vue-i18n';

  /**
   * Email Tools (ticket #44) — the Phase-3 payoff that surfaces the CLI-only
   * email diagnostics (`bin/ots email {templates,preview,test}`) in the browser,
   * built fresh on the Slice-3 template (no `src/apps/colonel/*` /
   * `colonelInfoStore`).
   *
   * Three sections, all disjoint under the `emailtools` namespace:
   *  - TEMPLATE PREVIEW (read-only): pick a template + format → render sample
   *    output. HTML renders in a sandboxed iframe; text shows as escaped source.
   *  - TEST SEND (guarded, low-risk one-click confirm — CONTRACT 1): preview the
   *    exact diagnostic (dry-run, no send), then send to an operator-supplied
   *    address. The real send is audited SERVER-SIDE by the op (CONTRACT 4).
   *  - DELIVERABILITY (the receiving side — bounces, complaints, suppression
   *    list): self-contained in {@link EmailDeliverabilitySection}, which owns
   *    its own fetches and guarded remove.
   *
   * The rate-limit inspect/reset half was removed by design review (YAGNI —
   * the endpoints and `bin/ots ratelimit` CLI remain the operator surface).
   *
   * Every mutation goes through {@link useAdminMutation}; nothing here logs.
   */
  const { t } = useI18n();
  const $api = useApi();
  const notifications = useNotificationsStore();

  const CONFIG_URL = '/api/colonel/email/config';
  const TEMPLATES_URL = '/api/colonel/email/templates';
  const TEST_URL = '/api/colonel/email/test';

  // ---- Mailer configuration (ITEM 1) + safety banner (ITEM 4) ---------------
  // A single read-only fetch feeds the top-of-page config panel AND the
  // logger/dropped safety banner (banner reads `details.provider === 'logger'`).

  const {
    data: configData,
    loading: configLoading,
    load: loadConfig,
  } = useResourceFetch({
    url: CONFIG_URL,
    schema: colonelEmailConfigResponseSchema,
    context: 'ColonelEmailConfigResponse',
  });

  const config = computed(() => configData.value?.details ?? null);
  /**
   * ITEM 4: mail is not delivered. `logger` writes to the app log; `disabled`
   * and `none` succeed silently with no side effects (see
   * lib/onetime/mail/delivery/disabled.rb). All three are silent-drop modes an
   * operator needs warned about, so the banner covers the whole set.
   */
  const NON_DELIVERING_MODES = ['logger', 'disabled', 'none'];
  const isLoggerMode = computed(() =>
    NON_DELIVERING_MODES.includes(config.value?.provider ?? '')
  );

  function reloadConfig(): void {
    loadConfig().catch(() => {}); // read-only; a failure just hides the panel
  }

  // ---- Provider status (Track B — live read of the ACTIVE transport) --------
  // Reads Mailer.determine_provider's live status (SES account tier + quota,
  // Lettermint 30-day stats, or SMTP2GO billing-cycle stats). Two orthogonal
  // flags drive the 2×2 render matrix:
  //   capability=false            → static "not available on <provider>"
  //   capability=true, avail=false → retry alert with the provider error note
  //   capability=true, avail=true  → render the provider block
  // A network throw (useResourceFetch.error) is the SAME UI as a 200 payload
  // with available=false — both surface the retry alert.

  const PROVIDER_STATUS_URL = '/api/colonel/email/deliverability/provider-status';

  const {
    data: providerStatusData,
    loading: providerStatusLoading,
    error: providerStatusNetworkError,
    load: loadProviderStatus,
  } = useResourceFetch({
    url: PROVIDER_STATUS_URL,
    schema: colonelEmailProviderStatusResponseSchema,
    context: 'ColonelEmailProviderStatus',
  });

  const providerStatus = computed(() => providerStatusData.value?.details ?? null);
  const psProvider = computed(() => providerStatus.value?.provider ?? '—');
  const psCapability = computed(() => providerStatus.value?.capability ?? false);
  /** Structural non-support: the transport has no read API at all. */
  const psUnsupported = computed(
    () => providerStatus.value !== null && !psCapability.value
  );
  /**
   * Retry-worthy failure: either the request threw (network/http) OR the live
   * call failed server-side (capability present, available=false). Both render
   * the same retry alert.
   */
  const psFailed = computed(
    () =>
      providerStatusNetworkError.value !== null ||
      (psCapability.value && providerStatus.value?.available === false)
  );
  /** The message shown in the retry alert (server note wins over generic). */
  const psErrorNote = computed(
    () =>
      providerStatus.value?.error ??
      (providerStatusNetworkError.value
        ? t('web.admin.emailtools.providerStatus.error')
        : null)
  );
  const psOk = computed(
    () => psCapability.value && providerStatus.value?.available === true
  );
  const psSes = computed(() => (psOk.value ? providerStatus.value?.ses ?? null : null));
  const psLettermint = computed(() =>
    psOk.value ? providerStatus.value?.lettermint ?? null : null
  );
  const psSmtp2go = computed(() =>
    psOk.value ? providerStatus.value?.smtp2go ?? null : null
  );

  function reloadProviderStatus(): void {
    loadProviderStatus().catch(() => {}); // psFailed drives the retry alert
  }

  /** Reputation-tier badge colour (HEALTHY=green, PROBATION=amber, else red). */
  function tierClass(status: string): string {
    const s = (status || '').toUpperCase();
    if (s === 'HEALTHY') {
      return 'bg-green-100 text-green-800 dark:bg-green-900/40 dark:text-green-300';
    }
    if (s === 'PROBATION') {
      return 'bg-amber-100 text-amber-800 dark:bg-amber-900/40 dark:text-amber-300';
    }
    // SHUTDOWN, PAUSED, or any unknown enforcement state = hard stop (red).
    return 'bg-red-100 text-red-800 dark:bg-red-900/40 dark:text-red-300';
  }

  function tierLabel(status: string): string {
    const s = (status || '').toUpperCase();
    if (s === 'HEALTHY') return t('web.admin.emailtools.providerStatus.tier.healthy');
    if (s === 'PROBATION') return t('web.admin.emailtools.providerStatus.tier.probation');
    return t('web.admin.emailtools.providerStatus.tier.shutdown');
  }

  /** Format a fractional rate (0.0104) as a percentage, or a dash when null. */
  function formatRate(rate: number | null | undefined): string {
    if (rate === null || rate === undefined) return '—';
    return `${(rate * 100).toFixed(2)}%`;
  }

  /** Amber when a rate crosses a reputation threshold (bounce >5%, complaint >0.1%). */
  function rateClass(rate: number | null | undefined, threshold: number): string {
    if (rate !== null && rate !== undefined && rate > threshold) {
      return 'text-amber-600 dark:text-amber-400';
    }
    return '';
  }

  // ---- Reference lists (templates) ------------------------------------------

  const templates = ref<ColonelEmailTemplate[]>([]);

  async function loadTemplates(): Promise<void> {
    try {
      const response = await $api.get(TEMPLATES_URL);
      const parsed = gracefulParse(
        colonelEmailTemplatesResponseSchema,
        response.data,
        'ColonelEmailTemplatesResponse'
      );
      if (parsed.ok) {
        templates.value = parsed.data.record?.templates ?? [];
        if (!selectedTemplate.value && templates.value.length) {
          selectedTemplate.value = templates.value[0].name;
        }
      }
    } catch {
      // A missing list only disables the picker; the section stays usable via
      // a manual template id. No blocking error surface.
    }
  }

  // ---- Section 1: template preview (read-only) ------------------------------

  const selectedTemplate = ref('');
  const previewFormat = ref<'text' | 'html'>('text');
  const previewLocale = ref('en');
  const previewBody = ref<string | null>(null);
  const previewRenderedFormat = ref<'text' | 'html'>('text');

  const selectedTemplateMeta = computed(() =>
    templates.value.find((tpl) => tpl.name === selectedTemplate.value)
  );
  /** HTML render is only offered when the template actually ships an HTML body. */
  const htmlAvailable = computed(
    () => selectedTemplateMeta.value?.formats.includes('html') ?? true
  );

  const {
    loading: previewLoading,
    error: previewError,
    run: runPreview,
    reset: resetPreview,
  } = useAdminMutation(async () => {
    previewBody.value = null;
    const response = await $api.get(
      `${TEMPLATES_URL}/${encodeURIComponent(selectedTemplate.value)}/preview`,
      { params: { format: previewFormat.value, locale: previewLocale.value || 'en' } }
    );
    const parsed = gracefulParse(
      colonelEmailPreviewResponseSchema,
      response.data,
      'ColonelEmailPreviewResponse'
    );
    if (parsed.ok) {
      previewBody.value = parsed.data.details?.body ?? '';
      previewRenderedFormat.value = (parsed.data.record?.format as 'text' | 'html') ?? 'text';
    }
  });

  async function onPreview(): Promise<void> {
    if (!selectedTemplate.value) return;
    resetPreview();
    await runPreview();
  }

  // ---- Section 2: test send (guarded, one-click confirm) --------------------

  const testTo = ref('');
  const testEnqueue = ref(false);
  const testDiagnostic = ref<ColonelEmailTestDetails | null>(null);
  const sendDialogOpen = ref(false);

  /** A minimal e-mail sanity check so the confirm button can't send garbage. */
  const testToValid = computed(() => /.+@.+\..+/.test(testTo.value.trim()));

  // Dry-run preview: shows the EXACT email that would be sent, sends nothing.
  const {
    loading: testPreviewLoading,
    error: testPreviewError,
    run: runTestPreview,
    reset: resetTestPreview,
  } = useAdminMutation(async () => {
    testDiagnostic.value = null;
    const response = await $api.post(TEST_URL, {
      to: testTo.value.trim(),
      enqueue: testEnqueue.value,
      dry_run: true,
    });
    const parsed = gracefulParse(
      colonelEmailTestResponseSchema,
      response.data,
      'ColonelEmailTestResponse'
    );
    if (parsed.ok) testDiagnostic.value = parsed.data.details ?? null;
  });

  // Real send: dispatches a live email (audited server-side), or hands it to
  // the worker queue, where it can still be skipped or fail. A log-only
  // transport writes it to the log and gives it to no mail provider.
  const sendStatus = ref<string | null>(null);
  const {
    loading: sendLoading,
    error: sendError,
    run: runSend,
    reset: resetSend,
  } = useAdminMutation(async () => {
    const response = await $api.post(TEST_URL, {
      to: testTo.value.trim(),
      enqueue: testEnqueue.value,
      dry_run: false,
    });
    const parsed = gracefulParse(
      colonelEmailTestResponseSchema,
      response.data,
      'ColonelEmailTestResponse'
    );
    sendStatus.value = parsed.ok ? parsed.data.record.status : null;
  });

  async function onTestPreview(): Promise<void> {
    if (!testToValid.value) return;
    resetTestPreview();
    await runTestPreview();
  }

  function requestSend(): void {
    if (!testToValid.value) return;
    resetSend();
    sendDialogOpen.value = true;
  }

  async function onSendConfirm(): Promise<void> {
    const ok = await runSend();
    if (!ok) return;
    sendDialogOpen.value = false;
    const to = testTo.value.trim();
    if (sendStatus.value === 'enqueued') {
      notifications.show(t('web.admin.emailtools.test.queued', { to }), 'info');
    } else if (sendStatus.value === 'logged') {
      notifications.show(t('web.admin.emailtools.test.logged', { to }), 'warning');
    } else {
      notifications.show(t('web.admin.emailtools.test.success', { to }), 'success');
    }
  }

  function onSendCancel(): void {
    sendDialogOpen.value = false;
    resetSend();
  }

  onMounted(() => {
    reloadConfig();
    loadTemplates();
    reloadProviderStatus();
  });
</script>

<template>
  <div class="mx-auto max-w-5xl space-y-8">
    <!-- ITEM 4: send-mode / safety banner. Prominent amber alert shown ONLY when
         the resolved transport is 'logger' (mail is logged/dropped, not sent).
         Driven entirely off the ITEM-1 config response. -->
    <div
      v-if="isLoggerMode"
      class="flex items-start gap-3 rounded-md border border-amber-200 bg-amber-50 px-4 py-3 dark:border-amber-900/50 dark:bg-amber-900/20"
      role="alert"
      data-testid="emailtools-logger-banner">
      <OIcon
        collection="heroicons"
        name="exclamation-triangle"
        size="5"
        class="mt-0.5 shrink-0 text-amber-600 dark:text-amber-400" />
      <p class="text-sm font-medium text-amber-800 dark:text-amber-200">
        {{ t('web.admin.emailtools.config.loggerWarning') }}
      </p>
    </div>

    <!-- Page header -->
    <header class="border-b-2 border-gray-900 pb-4 dark:border-gray-100">
      <h2 class="font-brand text-3xl font-bold tracking-tight text-gray-900 dark:text-white">
        {{ t('web.admin.emailtools.title') }}
      </h2>
      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.emailtools.description') }}
      </p>
    </header>

    <!-- ===== Mailer configuration (ITEM 1, read-only) ==================== -->
    <section
      class="rounded-lg border border-gray-200 bg-white p-6 shadow-sm dark:border-gray-800 dark:bg-gray-900"
      data-testid="config-section">
      <h3 class="mb-3 text-lg font-semibold text-gray-900 dark:text-white">
        {{ t('web.admin.emailtools.config.title') }}
      </h3>
      <p class="mb-4 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.emailtools.config.description') }}
      </p>

      <div
        v-if="config || configLoading"
        class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3"
        data-testid="config-grid">
        <StatCard
          :label="t('web.admin.emailtools.config.provider')"
          :value="config?.provider ?? '—'"
          icon="server-stack"
          :loading="configLoading"
          testid="config-stat-provider" />
        <StatCard
          :label="t('web.admin.emailtools.config.senderProvider')"
          :value="config?.sender_provider ?? '—'"
          icon="paper-airplane"
          :loading="configLoading"
          testid="config-stat-sender-provider" />
        <StatCard
          :label="t('web.admin.emailtools.config.senderDiffers')"
          icon="arrows-right-left"
          :loading="configLoading"
          testid="config-stat-sender-differs">
          <span :class="config?.sender_differs ? 'text-amber-600 dark:text-amber-400' : ''">
            {{
              config?.sender_differs
                ? t('web.admin.emailtools.config.yes')
                : t('web.admin.emailtools.config.no')
            }}
          </span>
        </StatCard>
        <StatCard
          :label="t('web.admin.emailtools.config.fromAddress')"
          :value="config?.from_address || '—'"
          icon="at-symbol"
          :loading="configLoading"
          testid="config-stat-from-address" />
        <StatCard
          :label="t('web.admin.emailtools.config.fromName')"
          :value="config?.from_name || '—'"
          icon="identification"
          :loading="configLoading"
          testid="config-stat-from-name" />
        <StatCard
          :label="t('web.admin.emailtools.config.autoDetected')"
          :value="
            config?.auto_detected
              ? t('web.admin.emailtools.config.yes')
              : t('web.admin.emailtools.config.no')
          "
          icon="sparkles"
          :loading="configLoading"
          testid="config-stat-auto-detected" />
        <StatCard
          :label="t('web.admin.emailtools.config.host')"
          :value="config?.provider_config.host ?? '—'"
          icon="globe-alt"
          :loading="configLoading"
          testid="config-stat-host" />
        <StatCard
          :label="t('web.admin.emailtools.config.port')"
          :value="config?.provider_config.port ?? '—'"
          icon="hashtag"
          :loading="configLoading"
          testid="config-stat-port" />
        <StatCard
          :label="t('web.admin.emailtools.config.region')"
          :value="config?.provider_config.region ?? '—'"
          icon="map-pin"
          :loading="configLoading"
          testid="config-stat-region" />
        <StatCard
          :label="t('web.admin.emailtools.config.hasCredentials')"
          :value="
            config?.provider_config.has_credentials
              ? t('web.admin.emailtools.config.yes')
              : t('web.admin.emailtools.config.no')
          "
          icon="key"
          :loading="configLoading"
          testid="config-stat-has-credentials" />
      </div>
    </section>

    <!-- ===== Provider status (Track B — live read of ACTIVE transport) === -->
    <section
      class="rounded-lg border border-gray-200 bg-white p-6 shadow-sm dark:border-gray-800 dark:bg-gray-900"
      data-testid="provider-status-section">
      <h3 class="mb-3 text-lg font-semibold text-gray-900 dark:text-white">
        {{ t('web.admin.emailtools.providerStatus.title') }}
      </h3>

      <!-- Initial load: providerStatus is still null and the request is in
           flight. Without this branch the section renders only its header
           until the fetch resolves (none of the v-else-if below match yet). -->
      <div
        v-if="providerStatusLoading"
        class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3"
        data-testid="provider-status-loading">
        <StatCard
          :label="t('web.admin.emailtools.providerStatus.quota.max24h')"
          icon="inbox-stack"
          :loading="true"
          testid="provider-status-loading-1" />
        <StatCard
          :label="t('web.admin.emailtools.providerStatus.quota.sent24h')"
          icon="paper-airplane"
          :loading="true"
          testid="provider-status-loading-2" />
        <StatCard
          :label="t('web.admin.emailtools.providerStatus.quota.maxRate')"
          icon="bolt-solid"
          :loading="true"
          testid="provider-status-loading-3" />
      </div>

      <!-- capability=false: this transport has no read API. Static, no retry. -->
      <div
        v-else-if="psUnsupported"
        class="flex items-start gap-3 rounded-md border border-gray-200 bg-gray-50 px-4 py-3 dark:border-gray-800 dark:bg-gray-800/40"
        data-testid="provider-status-unsupported">
        <OIcon
          collection="heroicons"
          name="information-circle"
          size="5"
          class="mt-0.5 shrink-0 text-gray-400 dark:text-gray-500" />
        <p class="text-sm text-gray-600 dark:text-gray-300">
          {{ t('web.admin.emailtools.providerStatus.notSupported', { provider: psProvider }) }}
        </p>
      </div>

      <!-- Retry alert: network throw OR a 200 payload with available=false. -->
      <div
        v-else-if="psFailed"
        class="flex items-center justify-between gap-4 rounded-md border border-red-200 bg-red-50 px-4 py-3 dark:border-red-900/50 dark:bg-red-900/20"
        role="alert"
        data-testid="provider-status-error">
        <span class="text-sm text-red-800 dark:text-red-200">
          {{ psErrorNote ?? t('web.admin.emailtools.providerStatus.unavailable') }}
        </span>
        <button
          type="button"
          class="inline-flex items-center gap-1 rounded-md border border-red-300 px-3 py-1.5 text-sm font-medium text-red-800 hover:bg-red-100 focus:outline-none focus:ring-2 focus:ring-red-500 dark:border-red-800 dark:text-red-200 dark:hover:bg-red-900/40"
          @click="reloadProviderStatus">
          <OIcon
            collection="heroicons"
            name="arrow-path"
            size="4" />
          {{ t('web.admin.emailtools.deliverability.retry') }}
        </button>
      </div>

      <!-- SES: reputation tier + quota. Numeric rates are null on SESv2. -->
      <div
        v-else-if="psSes"
        data-testid="provider-status-ses">
        <div class="mb-4 flex items-center gap-3">
          <span
            class="inline-flex rounded-full px-2.5 py-0.5 text-xs font-semibold"
            :class="tierClass(psSes.enforcement_status)"
            data-testid="provider-status-tier">
            {{ tierLabel(psSes.enforcement_status) }}
          </span>
          <span class="text-xs text-gray-500 dark:text-gray-400">{{ psProvider }}</span>
        </div>
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.quota.max24h')"
            :value="psSes.max_24_hour_send"
            icon="inbox-stack"
            :loading="providerStatusLoading"
            testid="provider-status-max24h" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.quota.sent24h')"
            :value="psSes.sent_last_24_hours"
            icon="paper-airplane"
            :loading="providerStatusLoading"
            testid="provider-status-sent24h" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.quota.maxRate')"
            :value="psSes.max_send_rate"
            icon="bolt-solid"
            :loading="providerStatusLoading"
            testid="provider-status-maxrate" />
        </div>
        <!-- SESv2 exposes no numeric bounce/complaint rate: partial "degraded"
             state (available=true, rate_*=null), NOT a failure. -->
        <p
          v-if="psSes.rate_note"
          class="mt-4 text-sm text-gray-500 dark:text-gray-400"
          data-testid="provider-status-rate-note">
          {{ t('web.admin.emailtools.providerStatus.rateUnavailable') }}
        </p>
      </div>

      <!-- Lettermint: 30-day counts + computed rates. -->
      <div
        v-else-if="psLettermint"
        data-testid="provider-status-lettermint">
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.sent', { days: psLettermint.window_days })"
            :value="psLettermint.sent"
            icon="paper-airplane"
            :loading="providerStatusLoading"
            testid="provider-status-sent" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.delivered')"
            :value="psLettermint.delivered"
            icon="check-circle"
            :loading="providerStatusLoading"
            testid="provider-status-delivered" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.hardBounced')"
            :value="psLettermint.hard_bounced"
            icon="arrow-uturn-left"
            :loading="providerStatusLoading"
            testid="provider-status-hardbounced" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.complaints')"
            :value="psLettermint.spam_complaints ?? '—'"
            icon="hand-raised"
            :loading="providerStatusLoading"
            testid="provider-status-complaints" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.rate.bounce')"
            icon="chart-bar"
            :loading="providerStatusLoading"
            testid="provider-status-rate-bounce">
            <span :class="rateClass(psLettermint.rate_bounce, 0.05)">
              {{ formatRate(psLettermint.rate_bounce) }}
            </span>
          </StatCard>
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.rate.complaint')"
            icon="chart-bar"
            :loading="providerStatusLoading"
            testid="provider-status-rate-complaint">
            <span :class="rateClass(psLettermint.rate_complaint, 0.001)">
              {{ formatRate(psLettermint.rate_complaint) }}
            </span>
          </StatCard>
        </div>
        <!-- Lettermint /stats reports no complaint field: the "—" complaint
             rate is "not reported", NOT zero. rate_note (server) is the signal. -->
        <p
          v-if="psLettermint.rate_note"
          class="mt-4 text-sm text-gray-500 dark:text-gray-400"
          data-testid="provider-status-lettermint-rate-note">
          {{ t('web.admin.emailtools.providerStatus.complaintsUnavailable') }}
        </p>
      </div>

      <!-- SMTP2GO: current-billing-cycle quota + counts + provider rates. -->
      <div
        v-else-if="psSmtp2go"
        data-testid="provider-status-smtp2go">
        <div class="mb-4 flex items-center gap-3">
          <span
            class="text-xs text-gray-500 dark:text-gray-400"
            data-testid="provider-status-cycle-window">
            {{
              t('web.admin.emailtools.providerStatus.cycle.window', {
                start: psSmtp2go.cycle_start ?? '—',
                end: psSmtp2go.cycle_end ?? '—',
              })
            }}
          </span>
          <span class="text-xs text-gray-500 dark:text-gray-400">{{ psProvider }}</span>
        </div>
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.cycle.used')"
            :value="`${psSmtp2go.cycle_used} / ${psSmtp2go.cycle_max}`"
            icon="inbox-stack"
            :loading="providerStatusLoading"
            testid="provider-status-cycle-used" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.cycle.remaining')"
            :value="psSmtp2go.cycle_remaining"
            icon="inbox-arrow-down"
            :loading="providerStatusLoading"
            testid="provider-status-cycle-remaining" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.sentCycle')"
            :value="psSmtp2go.email_count"
            icon="paper-airplane"
            :loading="providerStatusLoading"
            testid="provider-status-email-count" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.hardBounced')"
            :value="psSmtp2go.hardbounces"
            icon="arrow-uturn-left"
            :loading="providerStatusLoading"
            testid="provider-status-hardbounces" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.softBounced')"
            :value="psSmtp2go.softbounces"
            icon="arrow-down-circle"
            :loading="providerStatusLoading"
            testid="provider-status-softbounces" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.bounceRejects')"
            :value="psSmtp2go.bounce_rejects"
            icon="no-symbol"
            :loading="providerStatusLoading"
            testid="provider-status-bounce-rejects" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.spamRejects')"
            :value="psSmtp2go.spam_rejects"
            icon="hand-raised"
            :loading="providerStatusLoading"
            testid="provider-status-spam-rejects" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.stats.unsubscribes')"
            :value="psSmtp2go.unsubscribes"
            icon="user-minus"
            :loading="providerStatusLoading"
            testid="provider-status-unsubscribes" />
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.rate.bounce')"
            icon="chart-bar"
            :loading="providerStatusLoading"
            testid="provider-status-rate-bounce">
            <span :class="rateClass(psSmtp2go.rate_bounce, 0.05)">
              {{ formatRate(psSmtp2go.rate_bounce) }}
            </span>
          </StatCard>
          <StatCard
            :label="t('web.admin.emailtools.providerStatus.rate.complaint')"
            icon="chart-bar"
            :loading="providerStatusLoading"
            testid="provider-status-rate-complaint">
            <span :class="rateClass(psSmtp2go.rate_complaint, 0.001)">
              {{ formatRate(psSmtp2go.rate_complaint) }}
            </span>
          </StatCard>
        </div>
        <!-- SMTP2GO stats cover the CURRENT BILLING CYCLE (its stats API takes
             no date range), not a trailing 30-day window; a "—" rate is "not
             reported", NOT zero. rate_note (server) is the signal. -->
        <p
          v-if="psSmtp2go.rate_note"
          class="mt-4 text-sm text-gray-500 dark:text-gray-400"
          data-testid="provider-status-smtp2go-rate-note">
          {{ t('web.admin.emailtools.providerStatus.cycleNote') }}
        </p>
      </div>
    </section>

    <!-- ===== Section 1: template preview (read-only) ====================== -->
    <section
      class="rounded-lg border border-gray-200 bg-white p-6 shadow-sm dark:border-gray-800 dark:bg-gray-900"
      data-testid="preview-section">
      <h3 class="mb-3 text-lg font-semibold text-gray-900 dark:text-white">
        {{ t('web.admin.emailtools.preview.title') }}
      </h3>
      <p class="mb-4 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.emailtools.preview.description') }}
      </p>

      <div class="flex flex-wrap items-end gap-3">
        <div class="min-w-[16rem] flex-1">
          <label
            for="preview-template"
            class="mb-1 block text-xs font-medium text-gray-500 dark:text-gray-400">
            {{ t('web.admin.emailtools.preview.templateLabel') }}
          </label>
          <select
            id="preview-template"
            v-model="selectedTemplate"
            data-testid="preview-template-select"
            class="w-full rounded-md border border-gray-300 px-3 py-2 text-sm text-gray-900 focus:border-brand-500 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-800 dark:text-white">
            <option
              v-for="tpl in templates"
              :key="tpl.name"
              :value="tpl.name">
              {{ tpl.name }}
            </option>
          </select>
        </div>

        <div>
          <label
            for="preview-format"
            class="mb-1 block text-xs font-medium text-gray-500 dark:text-gray-400">
            {{ t('web.admin.emailtools.preview.formatLabel') }}
          </label>
          <select
            id="preview-format"
            v-model="previewFormat"
            data-testid="preview-format-select"
            class="rounded-md border border-gray-300 px-3 py-2 text-sm text-gray-900 focus:border-brand-500 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-800 dark:text-white">
            <option value="text">
              text
            </option>
            <option
              value="html"
              :disabled="!htmlAvailable">
              html
            </option>
          </select>
        </div>

        <div class="w-24">
          <label
            for="preview-locale"
            class="mb-1 block text-xs font-medium text-gray-500 dark:text-gray-400">
            {{ t('web.admin.emailtools.preview.localeLabel') }}
          </label>
          <input
            id="preview-locale"
            v-model="previewLocale"
            type="text"
            data-testid="preview-locale-input"
            class="w-full rounded-md border border-gray-300 px-3 py-2 text-sm text-gray-900 focus:border-brand-500 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-800 dark:text-white" />
        </div>

        <button
          type="button"
          data-testid="preview-run"
          :disabled="!selectedTemplate || previewLoading"
          class="inline-flex items-center gap-1 rounded-md bg-brand-600 px-4 py-2 text-sm font-medium text-white hover:bg-brand-700 focus:ring-2 focus:ring-brand-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50"
          @click="onPreview">
          <OIcon
            collection="heroicons"
            :name="previewLoading ? 'arrow-path' : 'eye'"
            size="4"
            :class="previewLoading ? 'animate-spin motion-reduce:animate-none' : ''" />
          {{ t('web.admin.emailtools.preview.button') }}
        </button>
      </div>

      <p
        v-if="previewError"
        class="mt-3 text-sm text-red-700 dark:text-red-300"
        role="alert"
        data-testid="preview-error">
        {{ previewError }}
      </p>

      <!-- Rendered output -->
      <div
        v-if="previewBody !== null"
        class="mt-5 border-t border-gray-100 pt-4 dark:border-gray-800"
        data-testid="preview-result">
        <!-- HTML renders in a sandboxed iframe (no scripts, no same-origin) so
             the admin never executes template markup in the console context. -->
        <iframe
          v-if="previewRenderedFormat === 'html'"
          :srcdoc="previewBody"
          sandbox=""
          data-testid="preview-iframe"
          class="h-96 w-full rounded border border-gray-200 bg-white dark:border-gray-700"
          :title="t('web.admin.emailtools.preview.title')"></iframe>
        <!-- Text shows as ESCAPED source (never v-html). -->
        <pre
          v-else
          data-testid="preview-body"
          class="max-h-96 overflow-auto rounded bg-gray-50 p-4 font-mono text-sm break-words whitespace-pre-wrap text-gray-900 dark:bg-gray-800 dark:text-gray-100">{{ previewBody }}</pre>
      </div>
    </section>

    <!-- ===== Section 2: test send (guarded) ============================== -->
    <section
      class="rounded-lg border border-gray-200 bg-white p-6 shadow-sm dark:border-gray-800 dark:bg-gray-900"
      data-testid="test-section">
      <h3 class="mb-3 text-lg font-semibold text-gray-900 dark:text-white">
        {{ t('web.admin.emailtools.test.title') }}
      </h3>
      <p class="mb-4 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.emailtools.test.description') }}
      </p>

      <div class="flex flex-wrap items-end gap-3">
        <div class="min-w-[18rem] flex-1">
          <label
            for="test-to"
            class="mb-1 block text-xs font-medium text-gray-500 dark:text-gray-400">
            {{ t('web.admin.emailtools.test.toLabel') }}
          </label>
          <input
            id="test-to"
            v-model="testTo"
            type="email"
            data-testid="test-to-input"
            :placeholder="t('web.admin.emailtools.test.toPlaceholder')"
            class="w-full rounded-md border border-gray-300 px-3 py-2 font-mono text-sm text-gray-900 focus:border-brand-500 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-800 dark:text-white" />
        </div>
        <label class="inline-flex items-center gap-2 pb-2 text-sm text-gray-700 dark:text-gray-300">
          <input
            v-model="testEnqueue"
            type="checkbox"
            data-testid="test-enqueue-checkbox"
            class="rounded border-gray-300 text-brand-600 focus:ring-brand-500 dark:border-gray-600 dark:bg-gray-800" />
          {{ t('web.admin.emailtools.test.enqueueLabel') }}
        </label>
        <button
          type="button"
          data-testid="test-preview"
          :disabled="!testToValid || testPreviewLoading"
          class="inline-flex items-center gap-1 rounded-md border border-gray-300 px-4 py-2 text-sm font-medium text-gray-700 hover:bg-gray-50 focus:ring-2 focus:ring-brand-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:border-gray-600 dark:text-gray-300 dark:hover:bg-gray-700"
          @click="onTestPreview">
          {{ t('web.admin.emailtools.test.previewButton') }}
        </button>
        <button
          type="button"
          data-testid="test-send"
          :disabled="!testToValid || sendLoading"
          class="inline-flex items-center gap-1 rounded-md bg-brand-600 px-4 py-2 text-sm font-semibold text-white hover:bg-brand-700 focus:ring-2 focus:ring-brand-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50"
          @click="requestSend">
          <OIcon
            collection="heroicons"
            name="paper-airplane"
            size="4" />
          {{ t('web.admin.emailtools.test.sendButton') }}
        </button>
      </div>

      <p
        v-if="testPreviewError"
        class="mt-3 text-sm text-red-700 dark:text-red-300"
        role="alert"
        data-testid="test-preview-error">
        {{ testPreviewError }}
      </p>

      <!-- Dry-run diagnostic (exactly what would be sent) -->
      <div
        v-if="testDiagnostic"
        class="mt-5 space-y-2 border-t border-gray-100 pt-4 text-sm dark:border-gray-800"
        data-testid="test-diagnostic">
        <div class="grid grid-cols-1 gap-1 sm:grid-cols-2">
          <div><span class="text-gray-500 dark:text-gray-400">{{ t('web.admin.emailtools.test.provider') }}:</span> <span class="font-mono">{{ testDiagnostic.provider }}</span></div>
          <div><span class="text-gray-500 dark:text-gray-400">{{ t('web.admin.emailtools.test.host') }}:</span> <span class="font-mono">{{ testDiagnostic.host }}</span></div>
          <div><span class="text-gray-500 dark:text-gray-400">{{ t('web.admin.emailtools.test.from') }}:</span> <span class="font-mono">{{ testDiagnostic.from }}</span></div>
          <div class="sm:col-span-2">
            <span class="text-gray-500 dark:text-gray-400">{{ t('web.admin.emailtools.test.subject') }}:</span> <span class="font-mono">{{ testDiagnostic.subject }}</span>
          </div>
        </div>
        <pre
          data-testid="test-body"
          class="max-h-48 overflow-auto rounded bg-gray-50 p-3 font-mono text-xs break-words whitespace-pre-wrap text-gray-900 dark:bg-gray-800 dark:text-gray-100">{{ testDiagnostic.text_body }}</pre>
      </div>
    </section>

    <!-- ===== Section 3: deliverability (bounces / complaints / suppressions) -->
    <EmailDeliverabilitySection />

    <!-- Test send: one-click confirm (low-risk verb — CONTRACT 1). -->
    <AdminConfirmDialog
      v-model:open="sendDialogOpen"
      :title="t('web.admin.emailtools.test.confirmTitle')"
      :description="t('web.admin.emailtools.test.confirmDescription', { to: testTo.trim() })"
      :confirm-token="undefined"
      variant="default"
      :confirm-text="t('web.admin.emailtools.test.sendButton')"
      :loading="sendLoading"
      :error="sendError"
      @confirm="onSendConfirm"
      @cancel="onSendCancel" />
  </div>
</template>

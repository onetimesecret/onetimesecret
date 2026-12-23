<!-- src/apps/admin/views/AdminOverview.vue -->

<script setup lang="ts">
  import TrendSparkline from '@/apps/admin/components/TrendSparkline.vue';
  import { useResourceFetch } from '@/apps/admin/composables/useResourceFetch';
  import { colonelStatsResponseSchema } from '@/schemas/api/internal/responses/colonel';
  import type { ColonelTrendPoint } from '@/schemas/api/internal/responses/colonel-trends';
  import { colonelTrendsResponseSchema } from '@/schemas/api/internal/responses/colonel-trends';
  import Skeleton from '@/shared/components/closet/Skeleton.vue';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { computed, onMounted } from 'vue';
  import { useI18n } from 'vue-i18n';

  /**
   * Overview dashboard (observability lane) — the landing screen is now a real
   * dashboard, replacing the Phase-0 launcher that only mirrored the sidebar.
   *
   * Two INDEPENDENT read-outs fetched in PARALLEL via {@link useResourceFetch}
   * (the AdminSystem multi-fetch pattern — skeleton states per section, no
   * blocking spinner wall, each section degrades + retries on its own):
   *
   *   - GET /api/colonel/stats  → stat tiles (real counts incl. session_count)
   *   - GET /api/colonel/trends → 30-day signups / secrets-created sparklines
   *
   * Read-only: nothing here mutates, so nothing is audited (CONTRACT 4).
   */
  const { t } = useI18n();

  // ---- Stats (stat tiles) -----------------------------------------------------

  const {
    data: statsData,
    loading: statsLoading,
    error: statsError,
    validationError: statsValidationError,
    load: loadStats,
  } = useResourceFetch({
    url: '/api/colonel/stats',
    schema: colonelStatsResponseSchema,
    context: 'ColonelStatsResponse',
  });

  const demo = computed(() => statsData.value?.details?.demo);
  const counts = computed(() => statsData.value?.details?.counts ?? null);
  const statsFailed = computed(
    () => statsError.value !== null || statsValidationError.value !== null
  );

  const num = (value: number | undefined | null): string =>
    typeof value === 'number' ? value.toLocaleString() : '—';

  /** The six headline tiles; each links into its console section. */
  const statTiles = computed(() => [
    {
      key: 'customers',
      label: t('web.admin.overview.stats.customers'),
      value: num(counts.value?.customer_count),
      icon: 'users',
      to: '/colonel/customers',
    },
    {
      key: 'secrets',
      label: t('web.admin.overview.stats.secrets'),
      value: num(counts.value?.secret_count),
      icon: 'key',
      to: '/colonel/secrets',
    },
    {
      key: 'sessions',
      label: t('web.admin.overview.stats.sessions'),
      value: num(counts.value?.session_count),
      icon: 'finger-print',
      to: '/colonel/sessions',
    },
    {
      key: 'receipts',
      label: t('web.admin.overview.stats.receipts'),
      value: num(counts.value?.receipt_count),
      icon: 'rectangle-stack',
      to: undefined,
    },
    {
      key: 'secretsCreated',
      label: t('web.admin.overview.stats.secretsCreated'),
      value: num(counts.value?.secrets_created),
      icon: 'arrow-trending-up',
      to: undefined,
    },
    {
      key: 'emailsSent',
      label: t('web.admin.overview.stats.emailsSent'),
      value: num(counts.value?.emails_sent),
      icon: 'envelope',
      to: '/colonel/email-tools',
    },
  ]);

  // ---- Trends (sparklines) ------------------------------------------------------

  const {
    data: trendsData,
    loading: trendsLoading,
    error: trendsError,
    validationError: trendsValidationError,
    load: loadTrends,
  } = useResourceFetch({
    url: '/api/colonel/trends',
    schema: colonelTrendsResponseSchema,
    context: 'ColonelTrendsResponse',
  });

  const trendsFailed = computed(
    () => trendsError.value !== null || trendsValidationError.value !== null
  );

  const latest = (points: ColonelTrendPoint[]): number =>
    points.length > 0 ? points[points.length - 1].count : 0;

  const trendCards = computed(() => {
    const series = trendsData.value?.details?.series;
    if (!series) return [];
    return [
      {
        key: 'signups',
        label: t('web.admin.overview.trends.signups'),
        points: series.signups,
        today: latest(series.signups),
      },
      {
        key: 'secretsCreated',
        label: t('web.admin.overview.trends.secretsCreated'),
        points: series.secrets_created,
        today: latest(series.secrets_created),
      },
    ];
  });

  // ---- Parallel load ------------------------------------------------------------

  /** Kick off both reads at once; each section handles its own failure. */
  function loadAll(): void {
    loadStats().catch(() => {});
    loadTrends().catch(() => {});
  }

  onMounted(loadAll);
</script>

<template>
  <div class="mx-auto max-w-6xl">
    <header class="mb-8 border-b-2 border-gray-900 pb-4 dark:border-gray-100">
      <h2 class="font-brand text-3xl font-bold tracking-tight text-gray-900 dark:text-white">
        {{ t('web.colonel.titles.index') }}
      </h2>
      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.overview.description') }}
      </p>
    </header>

    <section
      v-if="demo?.enabled"
      class="mb-6 rounded-md border border-amber-500 p-4 text-sm"
      data-testid="demo-status">
      <h3 class="font-semibold">{{ t('web.admin.overview.demo.heading') }}</h3>
      <p>{{ t('web.admin.overview.demo.period', { seconds: demo.purge_interval }) }}</p>
      <p
        v-if="!demo.scheduler_alive || demo.schedule !== 'scheduled'"
        role="alert">
        {{ t('web.admin.overview.demo.checkScheduler') }}
      </p>
      <p
        v-else-if="demo.purge_overdue"
        role="alert">
        {{ t('web.admin.overview.demo.overdue') }}
      </p>
      <p>
        {{ t('web.admin.overview.demo.lastPurge') }}
        {{ demo.last_success_at ? new Date(demo.last_success_at * 1000).toLocaleString() : '—' }}
      </p>
      <p>{{ t('web.admin.overview.demo.transport') }} {{ demo.mail_transport }}</p>
      <p>
        {{ t('web.admin.overview.demo.domains') }}
        {{ demo.mail_allowed_domains.join(', ') || t('web.admin.overview.demo.none') }}
      </p>
      <p data-testid="demo-billing">
        {{ t('web.admin.overview.demo.billing') }}
        {{ demo.billing_enabled ? t('web.COMMON.enabled') : t('web.COMMON.disabled') }}
      </p>
    </section>

    <!-- ==== Stat tiles ==================================================== -->
    <section
      :aria-label="t('web.admin.overview.stats.heading')"
      class="mb-8">
      <div
        v-if="statsFailed"
        class="mb-4 flex items-center justify-between gap-4 rounded-md border border-amber-300 bg-amber-50 px-4 py-3 dark:border-amber-800/60 dark:bg-amber-900/15"
        role="alert"
        data-testid="overview-stats-error">
        <span
          class="flex items-center gap-2 text-sm font-medium text-amber-800 dark:text-amber-200">
          <OIcon
            collection="heroicons"
            name="exclamation-triangle"
            size="5"
            class="shrink-0" />
          {{ t('web.admin.overview.stats.loadError') }}
        </span>
        <button
          type="button"
          class="inline-flex items-center gap-1 rounded-md border border-amber-300 px-3 py-1.5 text-sm font-medium text-amber-800 hover:bg-amber-100 focus:ring-2 focus:ring-amber-500 focus:outline-none dark:border-amber-800/60 dark:text-amber-200 dark:hover:bg-amber-900/30"
          @click="loadStats().catch(() => {})">
          <OIcon
            collection="heroicons"
            name="arrow-path"
            size="4" />
          {{ t('web.admin.overview.retry') }}
        </button>
      </div>

      <!-- One dense readout strip rather than six hero cards: an operator scans
           these counts, they aren't a billboard. Hairline separators come from a
           gap-px grid over a tinted background (wrap-safe, unlike divide-x). -->
      <div
        v-else
        class="grid grid-cols-2 gap-px overflow-hidden rounded-lg border border-gray-200 bg-gray-200 shadow-sm sm:grid-cols-3 lg:grid-cols-6 dark:border-gray-800 dark:bg-gray-800"
        data-testid="overview-stats">
        <component
          :is="tile.to ? 'router-link' : 'div'"
          v-for="tile in statTiles"
          :key="tile.key"
          :to="tile.to"
          :data-testid="`overview-stat-${tile.key}`"
          class="flex flex-col gap-1 bg-white p-4 transition-colors dark:bg-gray-900"
          :class="
            tile.to
              ? 'hover:bg-gray-50 focus:ring-2 focus:ring-brand-500 focus:outline-none focus:ring-inset dark:hover:bg-gray-800/60'
              : ''
          ">
          <span
            class="flex items-center gap-1.5 font-brand text-[11px] font-semibold tracking-[0.1em] text-gray-500 uppercase dark:text-gray-400">
            <OIcon
              collection="heroicons"
              :name="tile.icon"
              size="4"
              class="shrink-0 text-gray-400 dark:text-gray-500" />
            <span class="truncate">{{ tile.label }}</span>
          </span>
          <Skeleton
            v-if="statsLoading"
            height="h-8"
            width="w-12"
            :pulse="true" />
          <span
            v-else
            class="font-brand text-3xl font-bold text-gray-900 tabular-nums dark:text-white">
            {{ tile.value }}
          </span>
        </component>
      </div>
    </section>

    <!-- ==== Trends (30-day sparklines) ==================================== -->
    <section
      :aria-label="t('web.admin.overview.trends.title')"
      class="mb-8">
      <div
        class="mb-4 flex flex-wrap items-baseline justify-between gap-2 border-b border-gray-200 pb-2 dark:border-gray-800">
        <h3
          class="font-brand text-sm font-bold tracking-[0.12em] text-gray-600 uppercase dark:text-gray-300">
          {{ t('web.admin.overview.trends.title') }}
        </h3>
        <p class="text-xs text-gray-500 dark:text-gray-400">
          {{ t('web.admin.overview.trends.collectingNote') }}
        </p>
      </div>

      <div
        v-if="trendsFailed"
        class="flex items-center justify-between gap-4 rounded-md border border-amber-300 bg-amber-50 px-4 py-3 dark:border-amber-800/60 dark:bg-amber-900/15"
        role="alert"
        data-testid="overview-trends-error">
        <span
          class="flex items-center gap-2 text-sm font-medium text-amber-800 dark:text-amber-200">
          <OIcon
            collection="heroicons"
            name="exclamation-triangle"
            size="5"
            class="shrink-0" />
          {{ t('web.admin.overview.trends.loadError') }}
        </span>
        <button
          type="button"
          class="inline-flex items-center gap-1 rounded-md border border-amber-300 px-3 py-1.5 text-sm font-medium text-amber-800 hover:bg-amber-100 focus:ring-2 focus:ring-amber-500 focus:outline-none dark:border-amber-800/60 dark:text-amber-200 dark:hover:bg-amber-900/30"
          @click="loadTrends().catch(() => {})">
          <OIcon
            collection="heroicons"
            name="arrow-path"
            size="4" />
          {{ t('web.admin.overview.retry') }}
        </button>
      </div>

      <div
        v-else-if="trendsLoading"
        class="grid grid-cols-1 gap-4 sm:grid-cols-2"
        data-testid="overview-trends-loading">
        <div
          v-for="key in ['signups', 'secretsCreated']"
          :key="key"
          class="rounded-lg border border-gray-200 bg-white p-4 dark:border-gray-800 dark:bg-gray-900">
          <Skeleton
            height="h-5"
            width="w-32"
            :pulse="true" />
          <Skeleton
            class="mt-3"
            height="h-14"
            width="w-full"
            :pulse="true" />
        </div>
      </div>

      <div
        v-else
        class="grid grid-cols-1 gap-4 sm:grid-cols-2"
        data-testid="overview-trends">
        <div
          v-for="card in trendCards"
          :key="card.key"
          class="rounded-lg border border-gray-200 bg-white p-4 dark:border-gray-800 dark:bg-gray-900"
          :data-testid="`overview-trend-${card.key}`">
          <div class="flex items-baseline justify-between gap-2">
            <p
              class="truncate font-brand text-[11px] font-semibold tracking-[0.1em] text-gray-500 uppercase dark:text-gray-400">
              {{ card.label }}
            </p>
            <p class="text-xs text-gray-500 dark:text-gray-400">
              <span
                class="font-brand text-2xl font-bold text-gray-900 tabular-nums dark:text-white"
                >{{ card.today.toLocaleString() }}</span
              >
              {{ t('web.admin.overview.trends.today') }}
            </p>
          </div>
          <div class="mt-3 text-brand-600 dark:text-brand-400">
            <TrendSparkline
              :points="card.points"
              :label="
                t('web.admin.overview.trends.sparklineAria', {
                  label: card.label,
                  count: card.today,
                })
              "
              :testid="`overview-sparkline-${card.key}`" />
          </div>
        </div>
      </div>
    </section>
  </div>
</template>

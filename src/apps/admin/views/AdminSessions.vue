<!-- src/apps/admin/views/AdminSessions.vue -->

<script setup lang="ts">
  import RevealEmail from '@/apps/admin/components/RevealEmail.vue';
  import SessionAuthorityNotice from '@/apps/admin/components/SessionAuthorityNotice.vue';
  import {
    AdminConfirmDialog,
    DataTable,
    DetailDrawer,
    FilterBar,
    JsonViewer,
    KitPagination,
  } from '@/apps/admin/components/kit';
  import type { DataTableColumn } from '@/apps/admin/components/kit';
  import { useAdminDestructiveMutation } from '@/apps/admin/composables/useAdminDestructiveMutation';
  import { useResourceFetch } from '@/apps/admin/composables/useResourceFetch';
  import { confirmHeaders } from '@/apps/admin/utils/confirmHeader';
  import { useAdminSessions } from '@/apps/admin/stores/useAdminSessions';
  import { reasonQueryArgs } from '@/apps/admin/utils/operatorReason';
  import type { ColonelSession } from '@/schemas/api/internal/responses/colonel-sessions';
  import {
    colonelSessionDetailResponseSchema,
    colonelSessionDeleteResponseSchema,
  } from '@/schemas/api/internal/responses/colonel-sessions';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useApi } from '@/shared/composables/useApi';
  import { useNotificationsStore } from '@/shared/stores/notificationsStore';
  import { formatDisplayDateTime } from '@/utils/format';
  import { gracefulParse } from '@/utils/schemaValidation';
  import { storeToRefs } from 'pinia';
  import { computed, onMounted, ref } from 'vue';
  import { useI18n } from 'vue-i18n';

  /**
   * Sessions console (ticket #40) — the first Phase-3 screen: a CLI-only power
   * (`bin/ots session …`) surfaced in the browser for incident response, built
   * fresh on the Slice-3 template (no `src/apps/colonel/*` / `colonelInfoStore`).
   *
   * - LIST + SEARCH: DataTable + FilterBar + KitPagination over the NEW
   *   {@link useAdminSessions} store. The `GET /api/colonel/sessions` endpoint is
   *   a thin adapter over `Onetime::Operations::Sessions::List` (bounded scan,
   *   #2211) and supports a server-side `search` filter (email / external id).
   * - DETAIL DRAWER: a row opens {@link DetailDrawer} loading
   *   `GET /api/colonel/sessions/:session_handle` via {@link useResourceFetch}
   *   (`Sessions::Inspect`) — typed field read-out + raw JSON inspector.
   * - GUARDED REVOKE (D4): revoking a session logs that user out mid-flight, so it
   *   is gated by {@link AdminConfirmDialog} typed-confirmation in danger mode and
   *   audited SERVER-SIDE by `Sessions::Delete`. It can be triggered from the row
   *   action or the drawer footer.
   *
   * OPAQUE HANDLES (#4330): a row carries `session_handle`, a non-reversible
   * digest — never the raw session id, which is byte-identical to the user's
   * `onetime.session` cookie. Routing, the revoke URL and the drawer title all
   * speak handles, and the value the operator retypes is the session OWNER's
   * email (P2 sends that same value in `X-OTS-Confirm`), so a screen share or a
   * log capture of this console yields nothing replayable.
   */
  const { t } = useI18n();
  const $api = useApi();
  const notifications = useNotificationsStore();

  const store = useAdminSessions();
  const { sessions, pagination, scan, currentSessionHandle, sessionAuthority, loading, error } =
    storeToRefs(store);

  /**
   * The acting colonel's OWN row (#4328). Revoking it signs the operator out
   * mid-incident, so the server refuses it with a 422; disabling the button
   * here is defence in depth and spares them the round trip. Matched by
   * HANDLE — the raw session id never reaches this console.
   */
  function isCurrentSession(sessionHandle: string): boolean {
    return currentSessionHandle.value !== null && sessionHandle === currentSessionHandle.value;
  }

  // ---- List + search --------------------------------------------------------

  const searchTerm = ref('');
  const activeSearch = ref('');
  const hasActiveFilters = computed(() => searchTerm.value !== '');

  // The list now shows only identity (authenticated) sessions — the server
  // filters out CSRF-only anonymous ones — so the near-constant `Auth` column is
  // dropped in favour of `Role`, which actually varies and aids triage.
  const columns = computed<DataTableColumn<ColonelSession>[]>(() => [
    { key: 'session_handle', label: t('web.admin.sessions.columns.sessionHandle') },
    { key: 'email', label: t('web.admin.sessions.columns.email') },
    { key: 'role', label: t('web.admin.sessions.columns.role') },
    { key: 'external_id', label: t('web.admin.sessions.columns.externalId') },
    { key: 'ip_address', label: t('web.admin.sessions.columns.ipAddress') },
    { key: 'geo_country', label: t('web.admin.sessions.columns.country') },
    { key: 'created_at', label: t('web.admin.sessions.columns.created') },
    { key: 'actions', label: t('web.admin.sessions.columns.actions'), align: 'right' },
  ]);

  /**
   * Country cell. A null means no country is known — the session has no
   * metadata sidecar to join to (it predates the sidecar, or the sidecar's TTL
   * lapsed while the session lived on), or geo resolution failed server-side.
   */
  function countryLabel(country: string | null | undefined): string {
    if (!country) return t('web.admin.sessions.detail.unknown');
    return country;
  }

  /** Keyspace summary line under the table (see the store's `scan`). */
  const scanSummary = computed(() => {
    const s = scan.value;
    if (!s) return '';
    return t('web.admin.sessions.scan.summary', {
      shown: pagination.value?.total_count ?? sessions.value.length,
      anonymous: s.anonymous_count,
      scanned: s.scanned,
    });
  });

  /** created_at is a bare Unix-second number (authenticated_at). */
  function createdLabel(createdAt: number | null): string {
    if (!createdAt) return t('web.admin.sessions.detail.unknown');
    return formatDisplayDateTime(new Date(createdAt * 1000));
  }

  function emailLabel(email: string | null): string {
    return email || t('web.admin.sessions.anonymous');
  }

  /** Fetch one server page with the active search term. Errors surface via the store. */
  async function fetchPage(targetPage = 1): Promise<void> {
    try {
      await store.fetchPage(targetPage, activeSearch.value || undefined);
    } catch {
      // Network/HTTP failure is captured in `store.error`; the banner + retry
      // button below handle it. Swallow so it doesn't become unhandled.
    }
  }

  /**
   * Submit search on explicit user action ONLY (Enter key or search button).
   * Typing never fetches: there is no watcher on `searchTerm`. Every list read
   * is a bounded keyspace scan plus a decrypt per session on the server, so
   * one request at a time — a submit while a page is loading is dropped.
   */
  function onSearchSubmit(): void {
    if (loading.value) return; // In-flight guard
    const trimmed = searchTerm.value.trim();
    if (trimmed === activeSearch.value) return; // No-op guard
    activeSearch.value = trimmed;
    fetchPage(1);
  }

  function onClear(): void {
    const hadSearch = activeSearch.value !== '';
    searchTerm.value = '';
    activeSearch.value = '';
    // Only re-read when a search was actually applied; clearing a term that
    // was never submitted has nothing to refresh.
    if (hadSearch) fetchPage(1);
  }

  function onPageChange(targetPage: number): void {
    fetchPage(targetPage);
  }

  function onPerPageChange(perPage: number): void {
    store.perPage = perPage;
    fetchPage(1);
  }

  // ---- Detail drawer (inspect) ----------------------------------------------

  const drawerOpen = ref(false);
  /** The row that opened the drawer — the source of the detail id. */
  const selectedSession = ref<ColonelSession | null>(null);

  /**
   * The detail endpoint takes the handle, plus the owning account as an OWNER
   * HINT: it lets the server resolve the handle over that customer's own bounded
   * active-session set instead of a 10k-key keyspace scan. It is not
   * authorization — a wrong or absent hint just falls back to the scan.
   */
  const detailUrl = (): string => {
    const handle = encodeURIComponent(selectedSession.value?.session_handle ?? '');
    const owner = encodeURIComponent(selectedSession.value?.external_id ?? '');
    return `/api/colonel/sessions/${handle}?user_id=${owner}`;
  };

  const {
    data: detailData,
    loading: detailLoading,
    error: detailError,
    validationError: detailValidationError,
    notFound: detailNotFound,
    load: loadDetail,
  } = useResourceFetch({
    url: detailUrl,
    schema: colonelSessionDetailResponseSchema,
    context: 'ColonelSessionDetailResponse',
  });

  const detailRecord = computed(() => detailData.value?.record ?? null);

  /**
   * Whether this "not found" may really mean "not sampled". The server resolves
   * a handle over the owner's own sessions when the row names one, and falls
   * back to a bounded keyspace scan otherwise (`details.scan_capped` reports the
   * truncation on a successful load; a 404 body carries nothing). So a miss is
   * only ambiguous when the listing's own scan was capped, or when the row had
   * no owner to hint with — exactly the two cases surfaced here.
   */
  const detailMissMayBeSampling = computed(
    () => scan.value?.scan_capped === true || !selectedSession.value?.external_id
  );

  /** A non-404 network/HTTP failure, or a Zod contract mismatch. */
  const detailLoadFailed = computed(
    () =>
      (detailError.value !== null && !detailNotFound.value) || detailValidationError.value !== null
  );

  function openDetail(row: ColonelSession): void {
    selectedSession.value = row;
    resetRevoke();
    drawerOpen.value = true;
    loadDetail().catch(() => {});
  }

  function closeDrawer(): void {
    drawerOpen.value = false;
    selectedSession.value = null;
  }

  const yesNo = (value: boolean): string =>
    value ? t('web.admin.sessions.detail.yes') : t('web.admin.sessions.detail.no');

  const none = (value: unknown): string =>
    value === null || value === undefined || value === ''
      ? t('web.admin.sessions.detail.none')
      : String(value);

  /** Human TTL: -1 = no expiry, <= 0 = expired, else seconds. */
  function ttlLabel(ttl: number | null): string {
    if (ttl === null || ttl === undefined) return t('web.admin.sessions.detail.none');
    if (ttl === -1) return t('web.admin.sessions.detail.noExpiry');
    if (ttl <= 0) return t('web.admin.sessions.detail.expired');
    return t('web.admin.sessions.detail.ttlSeconds', { seconds: ttl });
  }

  /** Field rows for the session record read-out. */
  const sessionFields = computed(() => {
    const r = detailRecord.value;
    if (!r) return [];
    return [
      {
        key: 'sessionHandle',
        label: t('web.admin.sessions.fields.sessionHandle'),
        value: r.session_handle,
      },
      { key: 'ttl', label: t('web.admin.sessions.fields.ttl'), value: ttlLabel(r.ttl) },
      {
        key: 'authenticated',
        label: t('web.admin.sessions.fields.authenticated'),
        value: yesNo(r.authenticated),
      },
      { key: 'email', label: t('web.admin.sessions.fields.email'), value: none(r.email) },
      {
        key: 'externalId',
        label: t('web.admin.sessions.fields.externalId'),
        value: none(r.external_id),
      },
      {
        key: 'accountId',
        label: t('web.admin.sessions.fields.accountId'),
        value: none(r.account_id),
      },
      { key: 'role', label: t('web.admin.sessions.fields.role'), value: none(r.role) },
      { key: 'locale', label: t('web.admin.sessions.fields.locale'), value: none(r.locale) },
      {
        key: 'ipAddress',
        label: t('web.admin.sessions.fields.ipAddress'),
        value: none(r.ip_address),
      },
      {
        key: 'userAgent',
        label: t('web.admin.sessions.fields.userAgent'),
        value: none(r.user_agent),
      },
      {
        key: 'orgContext',
        label: t('web.admin.sessions.fields.orgContext'),
        value: none(r.org_context),
      },
      {
        key: 'authenticatedAt',
        label: t('web.admin.sessions.fields.authenticatedAt'),
        value: r.authenticated_at
          ? formatDisplayDateTime(new Date(r.authenticated_at * 1000))
          : t('web.admin.sessions.detail.none'),
      },
      {
        key: 'authenticatedBy',
        label: t('web.admin.sessions.fields.authenticatedBy'),
        // Rodauth stores this as a list of methods — join for display.
        value: Array.isArray(r.authenticated_by)
          ? r.authenticated_by.join(', ')
          : none(r.authenticated_by),
      },
      {
        key: 'activeSessionId',
        label: t('web.admin.sessions.fields.activeSessionId'),
        value: none(r.active_session_id),
      },
    ];
  });

  // ---- Guarded revoke (D4) --------------------------------------------------

  const revokeDialogOpen = ref(false);
  /** Routes the request. Never rendered in full, never a confirmation token. */
  const revokeTarget = ref('');
  /** Owner hint for the server's two-stage handle resolution (see detailUrl). */
  const revokeOwner = ref('');
  /**
   * What the operator retypes AND what rides in X-OTS-Confirm (#4326): the
   * session owner's email (its extid when it has none, the handle for an
   * anonymous session). Never blank — a blank token silently degrades
   * AdminConfirmDialog to a one-click confirm, and the server would 403.
   */
  const revokeToken = ref('');

  const {
    loading: revokeLoading,
    error: revokeError,
    run: runRevoke,
    reset: resetRevoke,
    useElevateThenOpen,
  } = useAdminDestructiveMutation(async (reason?: string) => {
    const handle = revokeTarget.value;
    if (!handle) throw new Error('No session selected');
    const owner = encodeURIComponent(revokeOwner.value);
    // The owner identifier the operator retyped is also what the server requires
    // in X-OTS-Confirm (#4326). It rides a HEADER, never the query string: the
    // token is usually an email address, and `?user_id=` is only an owner HINT
    // for the handle lookup.
    // The operator's reason (#4338) DOES ride the query string (DELETE bodies
    // are not reliably parsed); axios appends `params` to the `?user_id=` this
    // URL already carries.
    const [reasonConfig] = reasonQueryArgs(reason);
    const response = await $api.delete(
      `/api/colonel/sessions/${encodeURIComponent(handle)}?user_id=${owner}`,
      { headers: confirmHeaders(revokeToken.value), ...reasonConfig }
    );
    // A 2xx means the session was revoked server-side regardless of ack shape;
    // the parse keeps the contract a live tripwire without failing the action.
    gracefulParse(
      colonelSessionDeleteResponseSchema,
      response.data,
      'ColonelSessionDeleteResponse'
    );
  });

  /**
   * Shared props for the revoke gate. The dialog is rendered twice (inside the
   * drawer and as a page-level sibling, see the template) so the one binding
   * lives here.
   */
  const revokeDialogProps = computed(() => ({
    title: t('web.admin.sessions.revoke.confirmTitle'),
    description: t('web.admin.sessions.revoke.confirmDescription', {
      id: revokeTarget.value.slice(0, 12),
      token: revokeToken.value,
    }),
    confirmToken: revokeToken.value,
    variant: 'danger' as const,
    confirmText: t('web.admin.sessions.revoke.button'),
    requestReason: true,
    loading: revokeLoading.value,
    error: revokeError.value,
  }));

  const { open: requestRevoke, opening } = useElevateThenOpen(
    (row: ColonelSession) => {
      revokeTarget.value = row.session_handle;
      revokeOwner.value = row.external_id ?? '';
      revokeToken.value = row.email?.trim() || row.external_id?.trim() || row.session_handle;
      resetRevoke();
      revokeDialogOpen.value = true;
    },
    {
      // Row actions can also start without a drawer. Moving between those
      // contexts while elevating must not relocate the confirmation dialog.
      target: () => (drawerOpen.value ? selectedSession.value?.session_handle : null),
      canOpen: (row) =>
        !revokeDialogOpen.value && !revokeLoading.value && !isCurrentSession(row.session_handle),
    }
  );

  async function onRevokeConfirm(reason?: string): Promise<void> {
    const revokedHandle = revokeTarget.value;
    const ok = await runRevoke(reason);
    if (!ok) return; // Failure message stays in the dialog for retry/cancel.

    revokeDialogOpen.value = false;
    notifications.show(t('web.admin.sessions.revoke.success'), 'success');

    // If the revoked session is the one open in the drawer, close it.
    if (selectedSession.value?.session_handle === revokedHandle) {
      closeDrawer();
    }
    // The revoked row is gone — refresh the current page.
    await fetchPage(pagination.value?.page ?? 1);
  }

  function onRevokeCancel(): void {
    revokeDialogOpen.value = false;
    resetRevoke();
  }

  onMounted(() => fetchPage(1));
</script>

<template>
  <div class="mx-auto max-w-6xl">
    <!-- Page header -->
    <header class="mb-6 border-b-2 border-gray-900 pb-4 dark:border-gray-100">
      <h2 class="font-brand text-3xl font-bold tracking-tight text-gray-900 dark:text-white">
        {{ t('web.admin.sessions.title') }}
      </h2>
      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
        {{ t('web.admin.sessions.description') }}
      </p>
    </header>

    <!-- Full auth mode: this store is NOT the session authority. Say so and
         hand over to Rodauth Admin rather than growing SQL awareness here. -->
    <div
      v-if="sessionAuthority && !sessionAuthority.authoritative"
      class="mb-4">
      <SessionAuthorityNotice :authority="sessionAuthority" />
    </div>

    <!-- Network/HTTP error banner (validation mismatches degrade to empty). -->
    <div
      v-if="error"
      class="mb-4 flex items-center justify-between gap-4 rounded-md border border-red-200 bg-red-50 px-4 py-3 dark:border-red-900/50 dark:bg-red-900/20"
      role="alert"
      data-testid="sessions-error">
      <span class="text-sm text-red-800 dark:text-red-200">
        {{ t('web.admin.sessions.list.loadError') }}
      </span>
      <button
        type="button"
        class="inline-flex items-center gap-1 rounded-md border border-red-300 px-3 py-1.5 text-sm font-medium text-red-800 hover:bg-red-100 focus:ring-2 focus:ring-red-500 focus:outline-none dark:border-red-800 dark:text-red-200 dark:hover:bg-red-900/40"
        @click="fetchPage(1)">
        <OIcon
          collection="heroicons"
          name="arrow-path"
          size="4" />
        {{ t('web.admin.sessions.list.retry') }}
      </button>
    </div>

    <!-- Search -->
    <div class="mb-4">
      <FilterBar
        v-model:search="searchTerm"
        :search-placeholder="t('web.admin.sessions.search.placeholder')"
        :has-active-filters="hasActiveFilters"
        :busy="loading"
        testid="sessions-filterbar"
        @clear="onClear"
        @submit="onSearchSubmit" />
    </div>

    <!-- Table -->
    <div
      class="overflow-hidden rounded-lg border border-gray-200 bg-white shadow-sm dark:border-gray-800 dark:bg-gray-900">
      <DataTable
        :columns="columns"
        :rows="sessions"
        row-key="session_handle"
        :loading="loading"
        :empty-text="t('web.admin.sessions.list.empty')"
        clickable-rows
        testid="sessions-table"
        @row-click="openDetail">
        <!-- Truncated: the full handle is not a credential, but a short prefix
             is what an operator can match against a CLI row without a wall of
             hex; the title attribute carries the whole value. -->
        <template #cell-session_handle="{ row }">
          <span
            class="font-mono text-gray-900 dark:text-white"
            :title="row.session_handle"
            >{{ row.session_handle.slice(0, 12) }}…</span
          >
        </template>

        <template #cell-email="{ row }">
          <span class="text-gray-900 dark:text-white">
            <RevealEmail
              v-if="row.email"
              :email="row.email" />
            <template v-else>{{ emailLabel(row.email) }}</template>
          </span>
        </template>

        <template #cell-role="{ row }">
          <span class="text-sm text-gray-700 dark:text-gray-300">{{ row.role || '—' }}</span>
        </template>

        <template #cell-external_id="{ row }">
          <!-- Per-row hand-over to Rodauth Admin: a link only when the server
               built one (full mode + RODAUTH_ADMIN_URL), plain text otherwise. -->
          <a
            v-if="row.rodauth_admin_account_url"
            :href="row.rodauth_admin_account_url"
            target="_blank"
            rel="noopener noreferrer"
            class="inline-flex items-center gap-1 font-mono text-xs text-brand-600 hover:underline dark:text-brand-400"
            :title="t('web.admin.sessions.rodauthAdmin.open')"
            :data-testid="`session-rodauth-admin-${row.session_handle}`"
            @click.stop>
            {{ row.external_id }}
            <OIcon
              collection="heroicons"
              name="arrow-top-right-on-square"
              size="3" />
          </a>
          <span
            v-else
            class="font-mono text-xs text-gray-500 dark:text-gray-400"
            >{{ row.external_id || '—' }}</span
          >
        </template>

        <template #cell-ip_address="{ row }">
          <span class="font-mono text-xs text-gray-500 dark:text-gray-400">{{
            row.ip_address || '—'
          }}</span>
        </template>

        <template #cell-geo_country="{ row }">
          <span class="text-sm text-gray-700 dark:text-gray-300">{{
            countryLabel(row.geo_country)
          }}</span>
        </template>

        <template #cell-created_at="{ row }">
          {{ createdLabel(row.created_at) }}
        </template>

        <template #cell-actions="{ row }">
          <button
            type="button"
            :data-testid="`revoke-${row.session_handle}`"
            :disabled="
              opening || revokeLoading || revokeDialogOpen || isCurrentSession(row.session_handle)
            "
            :title="
              isCurrentSession(row.session_handle)
                ? t('web.admin.sessions.revoke.ownSession')
                : undefined
            "
            class="text-sm font-medium text-red-600 hover:text-red-800 focus:ring-2 focus:ring-red-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:text-red-400 dark:hover:text-red-300"
            @click.stop="requestRevoke(row)">
            {{ t('web.admin.sessions.revoke.button') }}
          </button>
        </template>
      </DataTable>
    </div>

    <!-- Keyspace summary: the list shows only authenticated sessions, so make
         the hidden anonymous count + any scan cap explicit (otherwise a short
         list reads as "few sessions" when it's "few authenticated sessions"). -->
    <div
      v-if="scan"
      class="mt-3 space-y-1"
      data-testid="sessions-scan">
      <p class="text-xs text-gray-500 dark:text-gray-400">
        {{ scanSummary }}
      </p>
      <p
        v-if="scan.scan_capped"
        class="flex items-center gap-1 text-xs text-amber-700 dark:text-amber-400"
        data-testid="sessions-scan-capped">
        <OIcon
          collection="heroicons"
          name="exclamation-triangle"
          size="4" />
        {{ t('web.admin.sessions.scan.capped', { scanned: scan.scanned }) }}
      </p>
    </div>

    <!-- Pagination -->
    <KitPagination
      v-if="pagination"
      :pagination="pagination"
      :loading="loading"
      class="mt-4"
      @update:page="onPageChange"
      @update:per-page="onPerPageChange" />

    <!-- Detail drawer (inspect) -->
    <DetailDrawer
      v-model:open="drawerOpen"
      :title="
        selectedSession
          ? t('web.admin.sessions.drawer.title', {
              id: selectedSession.session_handle.slice(0, 12),
            })
          : ''
      "
      :subtitle="selectedSession ? emailLabel(selectedSession.email) : undefined"
      width-class="max-w-lg"
      testid="session-drawer"
      @close="closeDrawer">
      <!-- Loading -->
      <div
        v-if="detailLoading && !detailRecord"
        class="flex items-center justify-center py-16 text-gray-500 dark:text-gray-400"
        data-testid="session-drawer-loading">
        <OIcon
          collection="heroicons"
          name="arrow-path"
          size="6"
          class="animate-spin motion-reduce:animate-none" />
        <span class="ml-3 text-sm">{{ t('web.COMMON.loading') }}</span>
      </div>

      <!-- Not found -->
      <div
        v-else-if="detailNotFound"
        class="px-2 py-12 text-center"
        data-testid="session-drawer-not-found">
        <OIcon
          collection="heroicons"
          name="finger-print"
          size="8"
          class="mx-auto text-gray-400 dark:text-gray-600" />
        <h3 class="mt-3 text-base font-medium text-gray-900 dark:text-white">
          {{ t('web.admin.sessions.drawer.notFound') }}
        </h3>
        <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
          {{ t('web.admin.sessions.drawer.notFoundDescription') }}
        </p>
        <p
          v-if="detailMissMayBeSampling"
          class="mt-2 text-sm text-amber-700 dark:text-amber-400"
          data-testid="session-drawer-scan-capped">
          {{ t('web.admin.sessions.errors.scanCapped') }}
        </p>
      </div>

      <!-- Load error -->
      <div
        v-else-if="detailLoadFailed"
        class="px-2 py-12 text-center"
        role="alert"
        data-testid="session-drawer-error">
        <OIcon
          collection="heroicons"
          name="exclamation-triangle"
          size="8"
          class="mx-auto text-red-500 dark:text-red-400" />
        <p class="mt-3 text-sm text-red-800 dark:text-red-200">
          {{ t('web.admin.sessions.drawer.loadError') }}
        </p>
        <button
          type="button"
          class="mt-4 inline-flex items-center gap-1 rounded-md border border-red-300 px-3 py-2 text-sm font-medium text-red-800 hover:bg-red-100 focus:ring-2 focus:ring-red-500 focus:outline-none dark:border-red-800 dark:text-red-200 dark:hover:bg-red-900/40"
          @click="loadDetail().catch(() => {})">
          <OIcon
            collection="heroicons"
            name="arrow-path"
            size="4" />
          {{ t('web.admin.sessions.drawer.retry') }}
        </button>
      </div>

      <!-- Loaded -->
      <div
        v-else-if="detailRecord"
        class="space-y-6"
        data-testid="session-drawer-content">
        <!-- Session record -->
        <section>
          <h3
            class="mb-2 text-xs font-medium tracking-wider text-gray-500 uppercase dark:text-gray-400">
            {{ t('web.admin.sessions.sections.session') }}
          </h3>
          <dl class="grid grid-cols-1 gap-x-6 gap-y-3 sm:grid-cols-2">
            <div
              v-for="field in sessionFields"
              :key="field.key"
              :data-testid="`session-field-${field.key}`">
              <dt class="text-xs font-medium text-gray-500 dark:text-gray-400">
                {{ field.label }}
              </dt>
              <dd class="mt-0.5 font-mono text-sm break-words text-gray-900 dark:text-gray-100">
                <RevealEmail
                  v-if="field.key === 'email' && selectedSession?.email"
                  :email="selectedSession.email" />
                <template v-else>{{ field.value }}</template>
              </dd>
            </div>
          </dl>
          <a
            v-if="detailRecord?.rodauth_admin_account_url"
            :href="detailRecord.rodauth_admin_account_url"
            target="_blank"
            rel="noopener noreferrer"
            class="mt-3 inline-flex items-center gap-1 text-xs font-medium text-brand-600 hover:underline dark:text-brand-400"
            data-testid="session-drawer-rodauth-admin">
            {{ t('web.admin.sessions.rodauthAdmin.open') }}
            <OIcon
              collection="heroicons"
              name="arrow-top-right-on-square"
              size="3" />
          </a>
        </section>

        <!-- Raw inspector -->
        <section>
          <h3
            class="mb-2 text-xs font-medium tracking-wider text-gray-500 uppercase dark:text-gray-400">
            {{ t('web.admin.sessions.sections.raw') }}
          </h3>
          <!-- Values that are not listed as safe to show are replaced
               SERVER-SIDE before this payload is serialized (#4330), so there
               is nothing to filter here. -->
          <JsonViewer
            :data="detailData?.details?.data"
            :expand-depth="1"
            testid="session-drawer-json" />
        </section>
      </div>

      <!-- Footer: guarded revoke -->
      <template #footer>
        <button
          type="button"
          data-testid="session-revoke-button"
          :disabled="
            opening ||
            revokeLoading ||
            revokeDialogOpen ||
            !selectedSession ||
            isCurrentSession(selectedSession.session_handle)
          "
          :title="
            selectedSession && isCurrentSession(selectedSession.session_handle)
              ? t('web.admin.sessions.revoke.ownSession')
              : undefined
          "
          class="inline-flex w-full items-center justify-center gap-1 rounded-md border border-red-300 px-3 py-2 text-sm font-semibold text-red-700 hover:bg-red-50 focus:ring-2 focus:ring-red-500 focus:outline-none disabled:cursor-not-allowed disabled:opacity-50 dark:border-red-800 dark:text-red-300 dark:hover:bg-red-900/30"
          @click="selectedSession && requestRevoke(selectedSession)">
          <OIcon
            collection="heroicons"
            name="trash"
            size="4" />
          {{ t('web.admin.sessions.revoke.button') }}
        </button>
      </template>

      <!-- Typed-confirmation revoke gate (danger), NESTED IN THE DRAWER ON
           PURPOSE (#4732). headlessui only treats a dialog as a child when it
           is rendered inside the parent dialog's component subtree; a sibling
           is "outside" the drawer, so the drawer would close (and deselect the
           session) on the first click into it. -->
      <AdminConfirmDialog
        v-model:open="revokeDialogOpen"
        v-bind="revokeDialogProps"
        @confirm="onRevokeConfirm"
        @cancel="onRevokeCancel" />
    </DetailDrawer>

    <!-- The same revoke gate for the table-row button while no drawer is open.
         Exactly one of the two instances exists at a time. -->
    <AdminConfirmDialog
      v-if="!drawerOpen"
      v-model:open="revokeDialogOpen"
      v-bind="revokeDialogProps"
      @confirm="onRevokeConfirm"
      @cancel="onRevokeCancel" />
  </div>
</template>

// D079 mounts the real Dashboard and layout in a local router.
import { createApp, h, nextTick } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView } from 'vue-router';
import WorkspaceLayout from '@/apps/workspace/layouts/WorkspaceLayout.vue';
import DashboardMain from '@/apps/workspace/dashboard/DashboardMain.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const direct = options.has('direct');
const warm = options.has('warm');
const enableCreation = options.has('submit');
let memo: string | null = null;
let releaseInitial!: () => void;
const held = new Promise<void>(resolve => { releaseInitial = resolve; });
let blocked = true;
const receiptReads: Array<{ method: string; path: string; passive: boolean; route: string; params: Record<string, string> }> = [];
const posts: Array<{ method: string; path: string; kind: string; ttl: number; sampleContent: boolean }> = [];
const events: string[] = [];
const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: { render: () => null } },
    { path: '/burn/:receiptIdentifier', name: 'Burn secret', component: { render: () => null } },
    { path: '/dashboard', name: 'Dashboard', component: DashboardMain,
      meta: { scopesAvailable: { organization: 'show', domain: 'show' } } },
    ...['/', '/recent', '/domains', '/account', '/account/settings/api',
    '/feedback', '/org/org_sample', '/org/org_sample/domains'].map(path => ({
      path,
      component: { render: () => h('h1', { 'data-testid': 'account-fixture' }, 'Synthetic control route') },
    })),
  ],
});
const pinia = createPinia();
// Like App.vue, retain the layout and key the inner view by the route path.
const content = () => h(RouterView, null, {
  default: ({ Component, route }) => h(Component, { key: route.fullPath }),
});
const app = createApp({
  render: () => direct ? h('main', content()) : h(WorkspaceLayout, {
    displayMasthead: true, displayNavigation: true, displayFooterLinks: true,
    displayPoweredBy: false, displayVersion: true, showSidebar: false,
  }, { default: content }),
});
const vueErrors: Array<{ message: string; info: string }> = [];
app.config.errorHandler = (error, _instance, info) => {
  vueErrors.push({ message: error instanceof Error ? error.message : String(error), info });
};

const organization = {
  objid: 'org_sample', extid: 'org_sample', display_name: 'Sample Workspace',
  description: null, contact_email: null, is_default: false, planid: 'free_v1',
  created: 1609459200, updated: 1609459200, current_user_role: 'member', member_count: 2,
};
const secondary = { ...organization, objid: 'org_other', extid: 'org_other', display_name: 'Other Workspace' };
const membership = {
  role: 'member', status: 'active', provisioning_source: null, invited_at: null,
  joined_at: null, entitlements: [],
};
const permissions = { can_view: true, can_edit: false, can_delete: false, can_manage_settings: false };
const domain = { extid: 'cd_sample', display_domain: 'vault.example', served: true, permissions };
const organizations = [{ ...organization, membership, permissions, domains: [domain], assignable_roles: [] }];
const now = Math.floor(Date.now() / 1000);
const receiptFor = (value: string) => ({
  identifier: 'dashboard-fixture-receipt',
  key: 'dashboard-fixture-receipt',
  shortid: 'fixture',
  owner_id: 'cust_sample',
  state: 'new',
  secret_shortid: 'demo',
  secret_identifier: 'fixture-only',
  secret_ttl: 3600,
  metadata_ttl: 0,
  receipt_ttl: 7200,
  lifespan: 3600,
  share_domain: 'vault.example',
  created: now - 60,
  updated: now - 30,
  shared: null,
  recipients: null,
  memo: value,
  previewed: null,
  revealed: null,
  burned: null,
  show_recipients: false,
  is_previewed: false,
  is_revealed: false,
  is_burned: false,
  is_destroyed: false,
  is_expired: false,
  is_orphaned: false,
  has_passphrase: false,
  kind: 'conceal',
});
function recents() {
  const records = memo === null ? [] : [receiptFor(memo)];
  return {
    records, count: records.length,
    details: { type: 'list', since: 604800, now, has_items: records.length > 0,
      revealed_receipts: [], pending_receipts: records },
  };
}
const unexpected: string[] = [];
app.provide('api', {
  get: async (path: string, config?: { params?: Record<string, string>; passive?: boolean }) => {
    if (path === '/api/organizations') return { data: { count: 2, records: [organization, secondary] } };
    if (path === '/api/v3/receipt/recent') {
      receiptReads.push({ method: 'GET', path, passive: config?.passive === true,
        route: router.currentRoute.value.path, params: { ...config?.params } });
      events.push('GET');
      if (blocked) await held;
      return { data: recents() };
    }
    if (path === '/api/account/permissions') {
      if (config?.params?.resource_type === 'organization') {
        return { data: { resource_type: 'organization', resource_id: organization.extid, organization, membership, permissions } };
      }
      if (!config?.params) return { data: { organizations } };
    }
    unexpected.push(path);
    throw Error('Unexpected API read: ' + path);
  },
  post: async (path: string, body?: { secret?: { kind: string; ttl: number; secret: string } }) => {
    if (enableCreation && path === '/api/v3/secret/conceal' && body?.secret) {
      posts.push({ method: 'POST', path, kind: body.secret.kind,
        ttl: body.secret.ttl, sampleContent: body.secret.secret === 'Synthetic Dashboard entry' });
      events.push('POST');
      memo = 'Created fixture receipt';
      return { data: { record: {
        receipt: { identifier: 'dashboard-fixture-receipt', shortid: 'fixture' },
        secret: { identifier: 'fixture-only', shortid: 'demo', secret_ttl: 3600 },
        share_domain: 'vault.example',
      } } };
    }
    unexpected.push(path);
    throw Error('Unexpected API write: ' + path);
  },
});
app.use(pinia);
const i18n = createI18n({ legacy: false, locale: 'en', messages: { en } });
app.use(i18n);
app.use(router);
const store = useBootstrapStore(pinia);
store.$patch({
  authenticated: true,
  authStatus: 'authenticated',
  cust: { extid: 'cust_sample', email: 'staff@example.invalid', role: 'customer' },
  email: 'staff@example.invalid',
  domain_strategy: 'canonical',
  domains_enabled: true,
  display_domain: 'app.example',
  canonical_domain: 'app.example',
  site_host: 'app.example',
  secret_options: { default_ttl: 3600, ttl_options: [60, 3600] },
  features: { markdown: true },
  billing_enabled: false,
  ui: { enabled: true, header: { enabled: true } },
});
async function mount() {
  await router.isReady();
  Object.assign(window, { __BOOTSTRAP_ME__: { features: { organizations: { enabled: true } } } });
  const receiptStore = app.runWithContext(() => useReceiptListStore(pinia));
  if (warm) {
    blocked = false;
    memo = 'Seeded fixture receipt';
    await receiptStore.refreshRecords();
    memo = 'Mounted fixture receipt';
  }
  app.mount('#app');
  Object.assign(window, {
    dashboardReadsMounted: true,
    dashboardReadsUnexpectedApi: unexpected,
    dashboardReadsVueErrors: vueErrors,
    receiptReads, posts, events,
    releaseRecents: () => { blocked = false; releaseInitial(); },
    navigateRecents: async (path: string) => { await router.push(path); await nextTick(); },
    recentsLoaded: () => receiptStore.isLoaded,
    changeVisibility: (state: DocumentVisibilityState, nextMemo: string) => {
      memo = nextMemo;
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: state });
      document.dispatchEvent(new Event('visibilitychange'));
    },
  });
}
mount().catch(error => { throw error; });

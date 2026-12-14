// D077 mounts the actual Recents view in a small local router.
import { createApp, h, nextTick } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView } from 'vue-router';
import WorkspaceLayout from '@/apps/workspace/layouts/WorkspaceLayout.vue';
import DashboardRecent from '@/apps/workspace/dashboard/DashboardRecent.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const tenant = false;
const direct = options.has('direct');
const warm = options.has('warm');
let scenario = 'empty';
let failReceiptReads = options.has('fail');
let releaseInitial!: () => void;
const held = new Promise<void>(resolve => { releaseInitial = resolve; });
let blocked = true;
const receiptReads: Array<{ passive: boolean; route: string; params: Record<string, string> }> = [];
const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: { render: () => null } },
    { path: '/burn/:receiptIdentifier', name: 'Burn secret', component: { render: () => null } },
    { path: '/recent', name: 'Recents', component: DashboardRecent,
      meta: { scopesAvailable: { organization: 'show', domain: 'show' } } },
    ...['/', '/dashboard', '/domains', '/account', '/account/settings/api',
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
const sampleReceipt = (id: string, revealed: boolean, memo: string) => ({
  identifier: id,
  key: id,
  shortid: id,
  custid: 'cust_sample',
  owner_id: 'cust_sample',
  state: revealed ? 'revealed' : scenario === 'previewed' ? 'previewed' : 'new',
  secret_shortid: 'demo',
  secret_identifier: revealed ? null : 'fixture-only',
  secret_ttl: revealed ? 0 : 3600,
  metadata_ttl: 0,
  receipt_ttl: 7200,
  lifespan: 3600,
  share_domain: scenario === 'long' ? 'vault.example' : null,
  created: now - 60,
  updated: now - 30,
  shared: null,
  recipients: !revealed && scenario === 'long' ? ['recipient-with-a-long-address@example.invalid'] : null,
  memo,
  previewed: !revealed && scenario === 'previewed' ? now - 45 : null,
  revealed: revealed ? now - 30 : null,
  burned: null,
  show_recipients: !revealed && scenario === 'long',
  is_previewed: !revealed && scenario === 'previewed',
  is_revealed: revealed,
  is_burned: false,
  is_destroyed: revealed,
  is_expired: false,
  is_orphaned: false,
  has_passphrase: true,
  kind: 'conceal',
});
function recents() {
  const pending = ['pending', 'both'].includes(scenario) ? [sampleReceipt('pending-sample', false, 'Pending memo')] : [];
  const revealed = ['revealed', 'both'].includes(scenario) ? [sampleReceipt('revealed-sample', true, 'Revealed memo')] : [];
  const records = [...pending, ...revealed];
  return {
    custid: 'cust_sample', records, count: records.length,
    details: { type: 'list', since: 604800, now, has_items: records.length > 0,
      revealed_receipts: revealed, pending_receipts: pending },
  };
}
const unexpected: string[] = [];
app.provide('api', {
  get: async (path: string, config?: { params?: Record<string, string>; passive?: boolean }) => {
    if (path === '/api/organizations') return { data: { count: 2, records: [organization, secondary] } };
    if (path === '/api/v3/receipt/recent') {
      receiptReads.push({ passive: config?.passive === true,
        route: router.currentRoute.value.path, params: { ...config?.params } });
      const reject = failReceiptReads;
      if (blocked) await held;
      if (reject) throw new Error('Synthetic Recents load failure');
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
  post: async (path: string) => {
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
  domain_strategy: tenant ? 'custom' : 'canonical',
  domain_logo: tenant ? '/logo.svg' : null,
  domain_branding: tenant ? { description: 'Acme Corp', primary_color: '#36454F' } : null,
  domains_enabled: true,
  display_domain: tenant ? 'vault.example' : 'app.example',
  canonical_domain: 'app.example',
  site_host: 'app.example',
  ...(tenant ? { domain_id: 'cd_sample' } : {}),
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
    scenario = 'pending';
    await receiptStore.refreshRecords();
  }
  app.mount('#app');
  Object.assign(window, {
    recentsReadsMounted: true,
    recentsReadsUnexpectedApi: unexpected,
    recentsReadsVueErrors: vueErrors,
    receiptReads,
    releaseRecents: () => { blocked = false; releaseInitial(); },
    navigateRecents: async (path: string) => { await router.push(path); await nextTick(); },
    recentsLoaded: () => receiptStore.isLoaded,
    allowReceiptRetry: () => { failReceiptReads = false; scenario = 'pending'; },
    changeVisibility: (state: DocumentVisibilityState, recordSet: string) => {
      scenario = recordSet;
      Object.defineProperty(document, 'visibilityState', { configurable: true, value: state });
      document.dispatchEvent(new Event('visibilitychange'));
    },
  });
}
mount().catch(error => { throw error; });

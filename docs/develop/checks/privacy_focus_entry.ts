// D092 independently holds local API replies and real Vue Router receipt transitions.
import { createApp, h } from 'vue';
import NeedHelpModal from '@/shared/components/modals/NeedHelpModal.vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView } from 'vue-router';
import WorkspaceLayout from '@/apps/workspace/layouts/WorkspaceLayout.vue';
import DashboardMain from '@/apps/workspace/dashboard/DashboardMain.vue';
import Homepage from '@/apps/secret/conceal/Homepage.vue';
import TransactionalLayout from '@/shared/layouts/TransactionalLayout.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useReceiptListStore } from '@/shared/stores/receiptListStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { NotificationHost } from '@/shared/components/ui/notifications';
import { createError } from '@/schemas/errors';
import en from '@generated/locales/en.json';

const workspace = location.pathname === '/dashboard';
const holdReceipt = new URL(location.href).searchParams.has('holdReceipt');
const memo = 'Existing fixture receipt';
const receiptReads: Array<{
  id: number; path: string; passive: boolean; params: Record<string, string>; memo: string; ttl: number
}> = [];
const events: string[] = [];
const posts: Array<{
  id: number; method: string; path: string; kind: string; ttl: number; secret: unknown;
}> = [];
const pending = new Map<number, (success: boolean) => void>();
const succeeded: number[] = [];
const rejected: number[] = [];
const pendingRoutes = new Map<number, (allowed: boolean) => void>();
const routeStarts: number[] = [];
const navigated: Array<{ to: string; from: string; failure: number | null }> = [];
const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: {
      render: () => h('h1', { 'data-testid': 'receipt-fixture' }, 'Synthetic receipt result'),
    } },
    { path: '/burn/:receiptIdentifier', name: 'Burn secret', component: { render: () => null } },
    { path: '/dashboard', name: 'Dashboard', component: DashboardMain,
      meta: { scopesAvailable: { organization: 'show', domain: 'show' } } },
    { path: '/', name: 'Fixture home', component: Homepage, meta: { componentMode: 'normal' } },
    ...['/recent', '/domains', '/account', '/account/settings/api',
    '/feedback', '/org/org_sample', '/org/org_sample/domains'].map(path => ({
      path,
      component: { render: () => h('h1', { 'data-testid': 'account-fixture' }, 'Synthetic control route') },
    })),
  ],
});
router.beforeEach(async to => {
  const match = /^\/receipt\/created-fixture-receipt-(\d+)$/.exec(to.path);
  if (!match) return true;
  const id = Number(match[1]);
  routeStarts.push(id);
  if (!holdReceipt) return true;
  const allowed = await new Promise<boolean>(resolve => pendingRoutes.set(id, resolve));
  pendingRoutes.delete(id);
  return allowed;
});
router.afterEach((to, from, failure) => {
  navigated.push({ to: to.path, from: from.path, failure: failure?.type ?? null });
});
const pinia = createPinia();
// Like App.vue, retain the layout and key the inner view by the route path.
const content = () => h(RouterView, null, {
  default: ({ Component, route }) => h(Component, { key: route.fullPath }),
});
const app = createApp({
  render: () => [h(NotificationHost), h(NeedHelpModal), workspace ? h(WorkspaceLayout, {
    displayMasthead: true, displayNavigation: true, displayFooterLinks: true,
    displayPoweredBy: false, displayVersion: true, showSidebar: false,
  }, { default: content }) : h(TransactionalLayout, {
    displayHeader: true, displayMasthead: true, displayNavigation: true,
    displayFooterLinks: true, displayVersion: true, displayToggles: true,
  }, { default: content })],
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
const receiptFor = (value: string, ttl: number, createdId?: number) => ({
  identifier: createdId ? 'created-fixture-receipt-' + createdId : 'dashboard-fixture-receipt',
  key: createdId ? 'created-fixture-receipt-' + createdId : 'dashboard-fixture-receipt',
  shortid: createdId ? 'created' + createdId : 'fixture',
  owner_id: 'cust_sample',
  state: 'new',
  secret_shortid: createdId ? 'secret' + createdId : 'demo',
  secret_identifier: createdId ? 'created-fixture-only-' + createdId : 'fixture-only',
  secret_ttl: ttl,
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
function recents(value: string, ttl: number) {
  const records = [receiptFor(value, ttl), ...succeeded.map(id => receiptFor('Created fixture receipt ' + id, ttl, id))];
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
      const passive = config?.passive === true;
      const capturedMemo = memo;
      const ttl = passive ? 2400 : 3600;
      const data = recents(capturedMemo, ttl);
      const id = receiptReads.length + 1;
      receiptReads.push({ id, path, passive, params: { ...config?.params }, memo: capturedMemo, ttl });
      events.push(passive ? 'passive GET' : 'entry GET');
      return { data };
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
    const prefix = workspace ? '/api/v3/secret/' : '/api/v3/guest/secret/';
    if (body?.secret && ['conceal', 'generate'].includes(body.secret.kind) &&
      path === prefix + body.secret.kind) {
      const id = posts.length + 1;
      posts.push({ id, method: 'POST', path, kind: body.secret.kind, ttl: body.secret.ttl,
        secret: body.secret.secret ?? null });
      events.push('POST ' + id);
      const success = await new Promise<boolean>(resolve => pending.set(id, resolve));
      pending.delete(id);
      if (!success) {
        rejected.push(id);
        events.push('rejected ' + id);
        throw createError('Synthetic creation request failed', 'human');
      }
      succeeded.push(id);
      events.push('succeeded ' + id);
      return { data: { record: {
        receipt: { identifier: 'created-fixture-receipt-' + id, shortid: 'created' + id },
        secret: { identifier: 'created-fixture-only-' + id, shortid: 'secret' + id, secret_ttl: 3600 },
        share_domain: workspace ? 'vault.example' : 'app.example',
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
  authenticated: workspace,
  authStatus: workspace ? 'authenticated' : 'anonymous',
  ...(workspace ? {
    cust: { extid: 'cust_sample', email: 'staff@example.invalid', role: 'customer' },
    email: 'staff@example.invalid',
  } : {}),
  domain_strategy: 'canonical',
  domains_enabled: true,
  display_domain: 'app.example',
  canonical_domain: 'app.example',
  site_host: 'app.example',
  secret_options: { default_ttl: 3600, ttl_options: [60, 3600], passphrase: { minimum_length: 8, enforce_complexity: true } },
  features: { markdown: true },
  billing_enabled: false,
  ui: { enabled: true, header: { enabled: true } },
});
async function mount() {
  await router.isReady();
  Object.assign(window, { __BOOTSTRAP_ME__: { features: { organizations: { enabled: true } } } });
  const receiptStore = workspace ? app.runWithContext(() => useReceiptListStore(pinia)) : null;
  app.mount('#app');
  Object.assign(window, {
    receiptTransitionMounted: true,
    receiptTransitionUnexpectedApi: unexpected,
    receiptTransitionVueErrors: vueErrors,
    receiptReads, events, posts, succeeded, rejected, navigated, routeStarts,
    receiptTransitionReady: () => !workspace || receiptStore?.isLoaded === true,
    notification: () => {
      const state = useNotificationsStore(pinia);
      return { message: state.message, visible: state.isVisible, severity: state.severity };
    },
    pendingRequestIds: () => [...pending.keys()],
    pendingRouteIds: () => [...pendingRoutes.keys()],
    resolveCreationRequest: (id: number, success: boolean) => {
      const resolve = pending.get(id);
      if (!resolve) throw Error('No pending creation request ' + id);
      resolve(success);
    },
    resolveReceiptRoute: (id: number, allowed: boolean) => {
      const resolve = pendingRoutes.get(id);
      if (!resolve) throw Error('No pending receipt navigation ' + id);
      resolve(allowed);
    },
  });
}
mount().catch(error => { throw error; });

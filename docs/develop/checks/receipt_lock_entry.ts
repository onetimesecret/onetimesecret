// D070 mounts the actual workspace recents route view with synthetic receipts.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import WorkspaceLayout from '@/apps/workspace/layouts/WorkspaceLayout.vue';
import DashboardRecent from '@/apps/workspace/dashboard/DashboardRecent.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';
import ru from '@generated/locales/ru.json';

const options = new URL(location.href).searchParams;
const tenant = options.has('tenant');
const scenario = options.get('records');
const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: { render: () => null } },
    { path: '/burn/:receiptIdentifier', name: 'Burn secret', component: { render: () => null } },
    ...['/', '/dashboard', '/recent', '/domains', '/account', '/account/settings/api',
    '/feedback', '/org/org_sample', '/org/org_sample/domains'].map(path => ({
      path,
      component: { render: () => null },
      meta: path === '/recent' ? { scopesAvailable: { organization: 'show' as const, domain: 'show' as const } } : {},
    })),
  ],
});
const pinia = createPinia();
const app = createApp({
  render: () => h(WorkspaceLayout, {
    displayMasthead: true, displayNavigation: true, displayFooterLinks: true,
    displayPoweredBy: false, displayVersion: true, showSidebar: false,
  }, { default: () => h(DashboardRecent) }),
});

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
  has_passphrase: !options.has('short'),
  kind: 'conceal',
});
const pending = scenario === 'empty' ? [] : [sampleReceipt('pending-sample', false, 'Pending memo'), sampleReceipt('pending-next', false, 'Second Pending memo')];
const revealed = scenario === 'empty' ? [] : [sampleReceipt('revealed-sample', true, 'Revealed memo'), sampleReceipt('revealed-next', true, 'Second Revealed memo')];
const records = [...pending, ...revealed];
const recents = {
  custid: 'cust_sample', records, count: records.length,
  details: { type: 'list', since: 604800, now, has_items: records.length > 0,
    revealed_receipts: revealed, pending_receipts: pending },
};
const unexpected: string[] = [];
app.provide('api', {
  get: async (path: string, config?: { params?: { resource_type?: string } }) => {
    if (path === '/api/organizations') return { data: { count: 2, records: [organization, secondary] } };
    if (path === '/api/v3/receipt/recent') return { data: recents };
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
app.use(createI18n({ legacy: false, locale: options.has('russian') ? 'ru' : 'en', fallbackLocale: 'en', messages: { en, ru } }));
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
  app.mount('#app');
  Object.assign(window, { narrowRecentsMounted: true, narrowRecentsUnexpectedApi: unexpected });
}
mount().catch(error => { throw error; });

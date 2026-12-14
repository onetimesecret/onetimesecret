// D072 mounts the real workspace header with synthetic organizations and domains.
import { createApp, h, ref } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import WorkspaceLayout from '@/apps/workspace/layouts/WorkspaceLayout.vue';
import ScopeSwitcher from '@/shared/components/navigation/ScopeSwitcher.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const tenant = options.has('tenant');
const isolated = options.has('isolated');
const selectedItems: string[] = [];
const secondLabel = ref('Second local option');
const router = createRouter({
  history: createWebHistory(),
  routes: ['/', '/dashboard', '/recent', '/domains', '/account', '/account/settings/api',
    '/feedback', '/org/org_sample', '/org/org_sample/domains'].map(path => ({
      path,
      component: { render: () => null },
      meta: path === '/dashboard' ? { scopesAvailable: { organization: 'show' as const, domain: 'show' as const } } : {},
    })),
});
const pinia = createPinia();
const app = createApp({
  render: () => isolated
    ? h('div', { style: 'display: flex; justify-content: end; padding: 16px' }, [
      h(ScopeSwitcher, {
        items: [
          { id: 'first', label: 'First local option', isCurrent: true },
          { id: 'second', label: secondLabel.value, isCurrent: false },
        ],
        header: 'Local options',
        triggerAriaLabel: 'Choose an example',
        lockedTitle: 'Unavailable',
        settingsLabel: 'Example settings',
        testid: 'local-scope',
        itemTestid: 'local-option',
        onSelect: (id: string) => selectedItems.push(id),
      }, { trigger: () => 'Choose' }),
    ])
    : h(WorkspaceLayout, {
    displayMasthead: true, displayNavigation: true, displayFooterLinks: true,
    displayPoweredBy: false, displayVersion: true, showSidebar: false,
  }, { default: () => h('h1', 'Synthetic dashboard') }),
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
const secondDomain = { ...domain, extid: 'cd_other', display_domain: 'support.example' };
const organizations = [{ ...organization, membership, permissions, domains: [domain, secondDomain], assignable_roles: [] }];
const now = Math.floor(Date.now() / 1000);
const recents = {
  custid: 'cust_sample', records: [], count: 0,
  details: { type: 'list', since: 604800, now, has_items: false, revealed_receipts: [], pending_receipts: [] },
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
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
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
  Object.assign(window, {
    scopePopupReady: true, scopePopupUnexpectedApi: unexpected, selectedScopePopupItems: selectedItems,
    setSecondScopeLabel: (label: string) => { secondLabel.value = label; },
  });
}
mount().catch(error => { throw error; });

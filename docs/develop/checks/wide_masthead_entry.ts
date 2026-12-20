// D061 mounts the real header wrappers using synthetic configuration.
import { createApp, h, nextTick } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import TransactionalHeader from '@/shared/components/layout/TransactionalHeader.vue';
import ManagementHeader from '@/shared/components/layout/ManagementHeader.vue';
import OrganizationContextBar from '@/apps/workspace/components/navigation/OrganizationContextBar.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useTheme } from '@/shared/composables/useTheme';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const management = options.has('management');
const realContext = options.has('realContext');
const auth = management ? 'authenticated' : 'anonymous';
const router = createRouter({
  history: createWebHistory(),
  routes: ['sample', 'welcome', 'signup', 'signin', 'dashboard', 'domains', 'account', 'settings', 'feedback'].map(
    page => ({
      path: '/' + page,
      component: { render: () => null },
      meta: realContext && page === 'sample'
        ? { scopesAvailable: { organization: 'show' as const, domain: 'show' as const } }
        : {},
    }),
  ),
});
const pinia = createPinia();
const managementProps = options.has('explicit') ? { logo: { size: 55 } } : {};
const app = createApp({
  render: () => h('main', [
    h('button', { id: 'before' }, 'Before'),
    management
      ? h(ManagementHeader, { displayPrimaryNav: false, ...managementProps }, {
        default: () => realContext ? h(OrganizationContextBar) : [
          h('button', { 'data-testid': 'sample-org' }, 'Org'),
          h('button', { 'data-testid': 'sample-domain' }, 'Domain'),
        ],
      })
      : h(TransactionalHeader, managementProps),
    h('button', { id: 'after' }, 'After'),
  ]),
});
const organization = {
  objid: 'org_sample', extid: 'org_sample', display_name: 'Sample Workspace',
  description: null, contact_email: null, is_default: false, planid: 'free_v1',
  created: 1609459200, updated: 1609459200, current_user_role: 'owner', member_count: 2,
};
const membership = {
  role: 'owner', status: 'active', provisioning_source: null, invited_at: null,
  joined_at: null, entitlements: [],
};
const permissions = {
  can_view: true, can_edit: false, can_delete: false, can_manage_settings: false,
};
const domain = {
  extid: 'cd_sample', display_domain: 'vault.example', served: true, permissions,
};
const unexpectedApi: string[] = [];
app.provide('api', {
  get: async (path: string, config?: { params?: { resource_type?: string } }) => {
    if (realContext && path === '/api/organizations') {
      return { data: { count: 1, records: [organization] } };
    }
    if (realContext && path === '/api/account/permissions') {
      if (config?.params?.resource_type === 'organization') {
        return {
          data: { resource_type: 'organization', resource_id: organization.extid,
            organization, membership, permissions },
        };
      }
      if (!config?.params) {
        return { data: {
          organizations: [{ ...organization, membership, permissions, domains: [domain], assignable_roles: [] }],
        } };
      }
    }
    unexpectedApi.push(path);
    throw Error('Unexpected API read: ' + path);
  },
  post: async (path: string) => {
    unexpectedApi.push(path);
    throw Error('Unexpected API write: ' + path);
  },
});
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const store = useBootstrapStore(pinia);
store.$patch({
  authenticated: management,
  authStatus: auth,
  cust: management ? { extid: 'cust_sample', email: 'a@example.invalid', role: 'customer' } : null,
  email: management ? 'a@example.invalid' : '',
  domain_strategy: 'canonical',
  domains_enabled: true,
  display_domain: 'app.example',
  canonical_domain: 'app.example',
  site_host: 'app.example',
  brand_product_name: 'North Studio',
  brand_logo_alt: 'North emblem',
  brand_logo_url: options.get('light'),
  brand_logo_dark_url: options.get('dark'),
  authentication: { enabled: true, signup: true, signin: true },
  ui: {
    enabled: true,
    header: {
      enabled: true,
      logo: {
        href: '/welcome',
        prominent: options.has('prominent'),
        show_name: options.has('name') ? true : null,
      },
    },
  },
});
async function mount() {
  await router.isReady();
  if (realContext) {
    Object.assign(window, { __BOOTSTRAP_ME__: { features: { organizations: { enabled: true } } } });
  }
  useTheme().setTheme('light');
  app.mount('#app');
  Object.assign(window, {
    unexpectedWideMastheadApi: unexpectedApi,
    setWideMastheadTheme: async (dark: boolean) => {
      useTheme().setTheme(dark ? 'dark' : 'light');
      await nextTick();
    },
  });
}
mount().catch(error => { throw error; });

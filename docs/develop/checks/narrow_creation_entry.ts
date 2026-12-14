// D065 uses real homepage and layout components with intercepted synthetic data.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import Homepage from '@/apps/secret/conceal/Homepage.vue';
import TransactionalLayout from '@/shared/layouts/TransactionalLayout.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';
import de from '@generated/locales/de.json';

const options = new URL(location.href).searchParams;
const surface = options.get('surface');
const tenant = surface !== 'canonical';
const incoming = surface === 'incoming';
const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/show', component: { render: () => null }, meta: { componentMode: 'normal' } },
    { path: '/receipt/:key', component: { render: () => null } },
  ],
});
const pinia = createPinia();
const props = {
  displayHeader: true,
  displayMasthead: !tenant,
  displayNavigation: true,
  displayFooterLinks: !tenant,
  displayVersion: !tenant,
  displayToggles: true,
  displayPoweredBy: tenant,
};
const app = createApp({
  render: () => h('div', { id: 'surface' },
    surface === 'tenant-direct'
      ? h(Homepage)
      : h(TransactionalLayout, props, { default: () => h(Homepage) }),
  ),
});
const requests: Array<{ method: string; path: string; body?: unknown }> = [];
const unexpected: string[] = [];
app.provide('api', {
  get: async (path: string) => {
    requests.push({ method: 'get', path });
    if (incoming && path === '/api/incoming/config') {
      return { data: { config: {
        enabled: true, default_ttl: 3600,
        recipients: [{ digest: 'recipient_sample', display_name: 'Sample Recipient' }],
      } } };
    }
    unexpected.push(path);
    throw Error('Unexpected API read: ' + path);
  },
  post: async (path: string, body: unknown) => {
    requests.push({ method: 'post', path, body });
    if (['/api/v3/guest/secret/conceal', '/api/v3/guest/secret/generate'].includes(path)) {
      return { data: { record: {
        receipt: { identifier: 'receipt-sample', shortid: 'receipt' },
        secret: { identifier: 'secret-sample', shortid: 'secret', secret_ttl: 3600 },
        share_domain: tenant ? 'vault.example' : 'app.example',
      } } };
    }
    unexpected.push(path);
    throw Error('Unexpected API write: ' + path);
  },
});
app.use(pinia);
app.use(createI18n({
  legacy: false, locale: options.has('german') ? 'de' : 'en', fallbackLocale: 'en', messages: { en, de },
}));
app.use(router);
const store = useBootstrapStore(pinia);
store.$patch({
  authenticated: false,
  authStatus: 'anonymous',
  domain_strategy: tenant ? 'custom' : 'canonical',
  domain_logo: options.has('logo') && tenant ? '/logo.svg' : null,
  domain_branding: tenant ? { description: 'Acme Corp', primary_color: '#36454F' } : null,
  domains_enabled: true,
  display_domain: tenant ? 'vault.example' : 'app.example',
  site_host: 'app.example',
  canonical_domain: 'app.example',
  ...(tenant ? { domain_id: 'cd_example' } : {}),
  homepage_config: tenant ? { enabled: true, secrets_mode: incoming ? 'incoming' : 'create' } : null,
  secret_options: { default_ttl: 3600, ttl_options: [60, 3600] },
  features: { markdown: true },
  ui: { enabled: true, header: { enabled: true } },
});
async function mount() {
  await router.isReady();
  app.mount('#app');
  Object.assign(window, { narrowFormApi: requests, narrowFormUnexpectedApi: unexpected });
}
mount().catch(error => { throw error; });

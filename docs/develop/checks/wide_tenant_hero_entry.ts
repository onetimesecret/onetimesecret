// D063 uses the public branded header and homepage with synthetic tenant branding.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import BrandedHero from '@/apps/secret/components/branded/BrandedHero.vue';
import BrandedHeader from '@/apps/secret/components/layout/BrandedHeader.vue';
import BrandedHomepage from '@/apps/secret/conceal/BrandedHomepage.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const surface = options.get('surface');
const title = options.has('longToken')
  ? 'Acme'.repeat(30)
  : 'Share sensitive information with your trusted team'.repeat(3).replaceAll('teamShare', 'team and share');
const router = createRouter({
  history: createWebHistory(),
  routes: ['/', '/show', '/signup', '/signin', '/welcome'].map(
    path => ({ path, component: { render: () => null } }),
  ),
});
const pinia = createPinia();
const app = createApp({
  render: () => h('main', [
    h('button', { id: 'before' }, 'Before'),
    h('div', { id: 'surface' },
      surface === 'header' ? h(BrandedHeader)
        : surface === 'homepage' ? h(BrandedHomepage)
          : h('div', { class: 'relative mx-auto w-full max-w-xl px-4' }, [
            h(BrandedHero, {
              title: options.has('title') ? title : undefined,
              subtitle: options.has('title') ? 'Sample subtitle' : undefined,
              logoLinkTo: surface === 'linked' ? '/welcome' : undefined,
            }),
          ]),
    ),
    h('button', { id: 'after' }, 'After'),
  ]),
});
const requests: string[] = [];
app.provide('api', {
  get: async (path: string) => {
    requests.push(path);
    throw Error('Unexpected API read: ' + path);
  },
  post: async (path: string) => {
    requests.push(path);
    throw Error('Unexpected API write: ' + path);
  },
});
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const store = useBootstrapStore(pinia);
const dark = options.get('dark');
store.$patch({
  authenticated: false,
  authStatus: 'anonymous',
  domain_strategy: 'custom',
  domain_logo: options.get('light'),
  domain_branding: {
    description: 'Acme Corp',
    primary_color: '#36454F',
    ...(dark ? { logo_dark_url: location.origin + dark } : {}),
  },
  domains_enabled: true,
  display_domain: 'vault.example',
  site_host: 'app.example',
  canonical_domain: 'app.example',
  domain_id: 'cd_example',
  homepage_config: {
    enabled: true, secrets_mode: 'create',
    signup_enabled: surface === 'header', signin_enabled: surface === 'header',
  },
  ui: { enabled: true, header: { enabled: true } },
});
async function mount() {
  await router.isReady();
  app.mount('#app');
  Object.assign(window, { wideTenantHeroMounted: true, unexpectedWideTenantHeroApi: requests });
}
mount().catch(error => { throw error; });

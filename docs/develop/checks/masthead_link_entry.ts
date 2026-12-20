// D058 mounts the ordinary masthead with a synthetic canonical bootstrap.
import { createApp, h, nextTick } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import MastHead from '@/shared/components/layout/MastHead.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const router = createRouter({
  history: createWebHistory(),
  routes: ['/sample', '/welcome'].map(path => ({ path, component: { render: () => null } })),
});
const pinia = createPinia();
const app = createApp({
  render: () => h('main', [
    h('button', { id: 'before', style: 'margin-bottom: 24px' }, 'Before'),
    h(MastHead, { displayNavigation: false }),
    h('button', { id: 'after', style: 'margin-top: 24px' }, 'After'),
  ]),
});
app.provide('api', { get: () => { throw Error('Unexpected API request'); } });
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const store = useBootstrapStore(pinia);
store.$patch({
  authenticated: false,
  domain_strategy: 'canonical',
  domains_enabled: true,
  display_domain: 'app.example',
  canonical_domain: 'app.example',
  site_host: 'app.example',
  brand_product_name: 'North Studio',
  brand_logo_alt: options.get('alt') ?? 'North emblem',
  brand_logo_url: options.get('light'),
  brand_logo_dark_url: options.get('dark'),
  ui: {
    enabled: true,
    header: { enabled: true, logo: { href: '/welcome', show_name: options.has('name') ? true : null } },
  },
});
async function mount() {
  await router.isReady();
  app.mount('#app');
  Object.assign(window, {
    setLogos: async (light: string | null, dark: string | null) => {
      store.$patch({ brand_logo_url: light, brand_logo_dark_url: dark });
      await nextTick();
    },
  });
}
mount().catch(error => { throw error; });

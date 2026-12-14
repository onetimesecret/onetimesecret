// D054. Use the real identity resolver, masthead and disabled page dispatcher.
import { createApp, h, nextTick } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import MastHead from '@/shared/components/layout/MastHead.vue';
import DisabledHomepage from '@/apps/secret/views/DisabledHomepage.vue';
import BrandedHero from '@/apps/secret/components/branded/BrandedHero.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';

const options = new URL(location.href).searchParams;
const view = options.get('view')!;
const tenant = view.startsWith('tenant-') || view === 'hero';
const mast = view.startsWith('mast');
const variant = view.replace(/^tenant-/, '');
const router = createRouter({
  history: createWebHistory(),
  routes: ['/', '/sample'].map(path => ({ path, component: { render: () => null } })),
});
const pinia = createPinia();
const app = createApp({
  render: () => h('main', [
    h('button', { id: 'before' }, 'Before'),
    mast ? h(MastHead, { displayNavigation: false })
      : view === 'hero' ? h(BrandedHero, { logoLinkTo: '/' }) : h(DisabledHomepage),
    h('button', { id: 'after' }, 'After'),
  ]),
});
app.provide('api', { get: () => { throw Error('Unexpected API request'); } });
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const store = useBootstrapStore(pinia);
store.$patch({
  authenticated: false,
  domain_strategy: tenant ? 'custom' : 'canonical',
  domains_enabled: true,
  domain_id: tenant ? 'cd_example' : null,
  display_domain: tenant ? 'vault.example' : 'app.example',
  canonical_domain: 'app.example',
  site_host: 'app.example',
  brand_product_name: 'North Studio',
  brand_logo_alt: 'North emblem',
  domain_branding: tenant ? { description: 'Acme Corp', primary_color: '#36454F' } : null,
  homepage_config: tenant ? { disabled_homepage_variant: variant } : null,
  ui: {
    enabled: true,
    homepage: { disabled_variant: variant },
    header: { enabled: true, logo: { href: '/welcome', show_name: view === 'mast-name' ? true : null } },
  },
});
async function update(light: string | null, dark: string | null) {
  if (tenant) {
    store.$patch(state => {
      state.domain_logo = light;
      // The identity resolver observes replacement of the branding object.
      state.domain_branding = { ...state.domain_branding, logo_dark_url: dark && location.origin + dark };
    });
  } else {
    store.$patch({ brand_logo_url: light, brand_logo_dark_url: dark });
  }
  await nextTick();
}
async function mount() {
  await update(options.has('early') ? '/light-bad.svg' : '/light.svg', '/dark.svg');
  await router.isReady();
  app.mount('#app');
  Object.assign(window, { setLogos: update });
}
mount().catch(error => { throw error; });

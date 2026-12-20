// D051. A real hero and router between two keyboard controls.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import BrandedHero from '@/apps/secret/components/branded/BrandedHero.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';

const kind = new URLSearchParams(location.search).get('case');
const pinia = createPinia();
const router = createRouter({
  history: createWebHistory(),
  routes: ['/', '/show', '/team'].map(path => ({ path, component: { render: () => null } })),
});
const titled = kind === 'title' || kind === 'bare';
const app = createApp({
  render: () => h('main', [
    h('button', { id: 'before' }, 'Before'),
    h(BrandedHero, {
      logoLinkTo: kind === 'bare' ? undefined : kind === 'other' ? '/team' : '/',
      title: titled ? 'Workspace' : undefined,
      subtitle: titled ? 'Share' : undefined,
    }),
    h('button', { id: 'after' }, 'After'),
  ]),
});
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const store = useBootstrapStore(pinia);
store.$patch({
  domain_strategy: 'custom',
  domain_logo: kind === 'absent' ? null : kind === 'initial' ? '/missing.svg' : '/light.svg',
  domain_branding: {
    description: 'Acme Corp',
    primary_color: '#36454F',
    ...(kind === 'pair' || kind === 'dark' ? { logo_dark_url: location.origin + '/dark.svg' } : {}),
  },
  domains_enabled: true,
  display_domain: 'vault.example',
  site_host: 'app.example',
  canonical_domain: 'app.example',
  domain_id: 'cd_example',
});
router.isReady().then(() => {
  Object.assign(window, { setLogo: (url: string) => store.$patch({ domain_logo: url }) });
  app.mount('#app');
});

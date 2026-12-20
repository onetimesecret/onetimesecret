import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory } from 'vue-router';
import ManagementFooter from '@/shared/components/layout/ManagementFooter.vue';
import TransactionalFooter from '@/shared/components/layout/TransactionalFooter.vue';
import BrandedFooter from '@/apps/secret/components/layout/BrandedFooter.vue';
import SecretFooterControls from '@/apps/secret/components/layout/SecretFooterControls.vue';
import LanguageToggle from '@/shared/components/ui/LanguageToggle.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useJurisdictionStore } from '@/shared/stores/jurisdictionStore';
import en from '@generated/locales/en.json';

const path = location.pathname;
const config = new URL(location.href).searchParams;
const regionsEnabled = config.has('regions');
const managed = path === '/management';
const errors: string[] = [];
const router = createRouter({
  history: createWebHistory(),
  routes: ['/', '/transactional', '/management', '/branded', '/secret-controls', '/settings', '/recent'].map(path => ({
    path, component: { render: () => null },
  })),
});
const pinia = createPinia();
const app = createApp({
  render: () => {
    const props = { displayToggles: true, displayFooterLinks: false, displayVersion: false, displayPoweredBy: false };
    return [
      h('main', { class: 'h-96' }, [h('button', { id: 'outside-control' }, 'Fixture outside')]),
      path === '/settings'
        ? h('footer', { class: 'flex justify-center p-8' }, [h(LanguageToggle)])
        : path === '/secret-controls'
          ? h('footer', null, [h(SecretFooterControls, { showLanguage: true })])
          : path === '/branded'
            ? h(BrandedFooter, props)
            : managed
              ? h(ManagementFooter, props)
              : h(TransactionalFooter, props),
    ];
  },
});
app.config.errorHandler = (error, _instance, info) => { errors.push(info + ': ' + String(error)); };
app.provide('api', {});
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const settings = useBootstrapStore(pinia);
const contactGroups = [{ links: [{
  i18n_key: 'web.footer.contact',
  url: 'https://support.fixture.invalid/',
}] }];
settings.$patch({
  authenticated: managed,
  domain_strategy: config.has('tenant') ? 'custom' : 'canonical',
  regions_enabled: regionsEnabled,
  regions: regionsEnabled ? {
    enabled: true, current_jurisdiction: 'us',
    jurisdictions: [{ identifier: 'us', domain: 'us.fixture.invalid', display_name_i18n_key: 'web.layout.site_footer' }],
  } : null,
  i18n_enabled: !config.has('locale-off'),
  supported_locales: config.has('locale-off') ? [] : ['en', 'de', 'fr', 'ja', 'es', 'ru'],
  display_domain: 'fixture.invalid',
  canonical_domain: 'fixture.invalid',
  site_host: 'fixture.invalid',
  brand_product_name: 'Synthetic Fixture',
  ui: { enabled: true, footer_links: {
    enabled: false,
    groups: config.has('contact') ? contactGroups : [],
  } },
} as never);
router.isReady().then(() => {
  app.runWithContext(() => useJurisdictionStore(pinia).init());
  app.mount('#app');
  Object.assign(window, {
    d074Ready: true,
    d074Errors: errors,
    d074ShowContact: () => settings.$patch({ ui: { footer_links: { groups: contactGroups } } } as never),
  });
}).catch(error => { throw error; });

// D048 and D056. The real guest guards and selected layouts wrap an inert page body.
import { createApp, h, nextTick, ref, type Component } from 'vue';
import { createPinia } from 'pinia';
import { createRouter, createWebHistory, useRoute, type RouteLocationRaw } from 'vue-router';
import i18n from '@/i18n';
import { setupRouterGuards } from '@/router/guards.routes';
import publicRoutes from '@/router/public.routes';
import receiptRoutes from '@/apps/secret/routes/receipt';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';

const pinia = createPinia();
const home = publicRoutes.find(route => route.path === '/')!;
const router = createRouter({ history: createWebHistory(), routes: [home, ...receiptRoutes] });
const navigationOverride = ref<boolean | undefined>();
const app = createApp({
  setup() {
    const route = useRoute();
    return () => {
      const props = {
        displayMasthead: true, displayNavigation: true, displayPrimaryNav: false,
        displayHeader: true, displayFooterLinks: true, displayVersion: true,
        displayPoweredBy: false, displayToggles: true, displayGlobalBroadcast: true,
        ...route.meta.layoutProps,
      };
      if (navigationOverride.value !== undefined) props.displayNavigation = navigationOverride.value;
      return h(route.meta.layout as Component, props, { default: () => h('p', 'Sample page') });
    };
  },
});
app.provide('api', {
  // A synthetic offline response keeps the test independent of any API.
  get: async (path: string) => {
    if (path === '/bootstrap/me') throw Error('D048 offline fixture');
    throw Error('Unexpected GET ' + path);
  },
  post: async (path: string) => { throw Error('Unexpected POST ' + path); },
});
app.use(pinia);
app.use(i18n);
const bootstrap = useBootstrapStore(pinia);
const opts = new URL(location.href).searchParams;
// D056 keeps the same appearance through router pushes and full reloads.
const fixture = (window as Window & {
  receiptFixture?: { bare: boolean; noHeader: boolean };
}).receiptFixture;
bootstrap.$patch({
  authenticated: false,
  domain_strategy: 'custom',
  domains_enabled: true,
  display_domain: 'vault.example',
  site_host: 'app.example',
  canonical_domain: 'app.example',
  domain_id: 'cd_example',
  domain_logo: (fixture?.bare ?? opts.has('bare')) ? null : '/tenant.svg',
  domain_branding: { description: 'Harbor Desk', primary_color: '#36454F' },
  homepage_config: { enabled: true, signin_enabled: true, signup_enabled: true },
  authentication: { enabled: true, signin: !opts.has('different'), signup: true },
  ui: { enabled: true, header: { enabled: !fixture?.noHeader, navigation: { enabled: true } } },
});
async function start() {
  await setupRouterGuards(router);
  app.use(router);
  await router.isReady();
  app.mount('#app');
  Object.assign(window, {
    headerProbe: {
      current: () => router.currentRoute.value.fullPath,
      props: () => router.currentRoute.value.meta.layoutProps,
      go: async (path: RouteLocationRaw) => {
        const failure = await router.push(path);
        if (failure) throw failure;
        await nextTick();
      },
      route: async (value?: boolean) => { navigationOverride.value = value; await nextTick(); },
      install: async (enabled: boolean) => {
        bootstrap.$patch({ ui: { header: { navigation: { enabled } } } });
        await nextTick();
      },
      links: async (signup: boolean, signin: boolean) => {
        bootstrap.$patch({ homepage_config: { signup_enabled: signup, signin_enabled: signin } });
        await nextTick();
      },
    },
  });
}
start().catch(error => { throw error; });

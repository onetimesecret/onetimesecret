// D095 independently holds a local create response and the real canonical receipt transition.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView } from 'vue-router';
import Homepage from '@/apps/secret/conceal/Homepage.vue';
import TransactionalLayout from '@/shared/layouts/TransactionalLayout.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { useNotificationsStore } from '@/shared/stores/notificationsStore';
import { NotificationHost } from '@/shared/components/ui/notifications';
import en from '@generated/locales/en.json';

const postPrefix = '/api/v3/guest/secret/';
const options = new URL(location.href).searchParams;
const holdReceipt = options.has('holdReceipt');
const branded = options.has('tenant');
const posts: Array<{ id: number; path: string; kind: string; ttl: number; secret: string }> = [];
const pendingHttp = new Map<number, () => void>();
const pendingRoutes = new Map<number, (allowed: boolean) => void>();
const succeeded: number[] = [];
const routeStarts: number[] = [];
const navigated: Array<{ to: string; from: string; failure: number | null }> = [];
const unexpected: string[] = [];
const vueErrors: Array<{ message: string; info: string }> = [];

const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/', name: 'Fixture home', component: Homepage, meta: { componentMode: 'normal' } },
    { path: '/receipt/:receiptIdentifier', name: 'Receipt link', component: {
      render: () => h('h1', { 'data-testid': 'receipt-fixture' }, 'Synthetic receipt result'),
    } },
    ...['/burn/:receiptIdentifier', '/feedback'].map(path => ({
      path, component: { render: () => null },
    })),
  ],
});
router.beforeEach(async to => {
  const match = /^\/receipt\/created-fixture-receipt-(\d+)$/.exec(to.path);
  if (!match) return true;
  const id = Number(match[1]);
  routeStarts.push(id);
  if (!holdReceipt) return true;
  const allowed = await new Promise<boolean>(resolve => pendingRoutes.set(id, resolve));
  pendingRoutes.delete(id);
  return allowed;
});
router.afterEach((to, from, failure) => {
  navigated.push({ to: to.path, from: from.path, failure: failure?.type ?? null });
});

const pinia = createPinia();
const app = createApp({
  render: () => [h(NotificationHost), h(TransactionalLayout, {
    displayHeader: true, displayMasthead: !branded, displayNavigation: true, displayFooterLinks: !branded,
    displayVersion: !branded, displayToggles: true,
  }, { default: () => h(RouterView) })],
});
app.config.errorHandler = (error, _instance, info) => {
  vueErrors.push({ message: error instanceof Error ? error.message : String(error), info });
};
app.provide('api', {
  get: async (path: string) => {
    unexpected.push(path);
    throw Error('Unexpected API read: ' + path);
  },
  post: async (path: string, body?: { secret?: { kind: string; ttl: number; secret: string } }) => {
    if (!body?.secret || !['generate', 'conceal'].includes(body.secret.kind) ||
        path !== postPrefix + body.secret.kind) {
      unexpected.push(path);
      throw Error('Unexpected API write: ' + path);
    }
    const id = posts.length + 1;
    posts.push({ id, path, kind: body.secret.kind, ttl: body.secret.ttl, secret: body.secret.secret });
    await new Promise<void>(resolve => pendingHttp.set(id, resolve));
    pendingHttp.delete(id);
    succeeded.push(id);
    return { data: { record: {
      receipt: { identifier: 'created-fixture-receipt-' + id, shortid: 'created' + id },
      secret: { identifier: 'created-fixture-only-' + id, shortid: 'secret' + id, secret_ttl: 3600 },
      share_domain: branded ? 'vault.example' : 'app.example',
    } } };
  },
});
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
useBootstrapStore(pinia).$patch({
  authenticated: false,
  authStatus: 'anonymous',
  domain_strategy: branded ? 'custom' : 'canonical',
  domains_enabled: true,
  display_domain: branded ? 'vault.example' : 'app.example',
  site_host: 'app.example',
  canonical_domain: 'app.example',
  ...(branded ? {
    domain_id: 'cd_example',
    homepage_config: { enabled: true, secrets_mode: 'create' },
    domain_branding: { description: 'Fixture tenant', primary_color: '#36454F' },
  } : {}),
  secret_options: { default_ttl: 3600, ttl_options: [60, 3600] },
  features: { markdown: true },
  ui: { enabled: true, header: { enabled: true } },
});
async function mount() {
  await router.isReady();
  app.mount('#app');
  Object.assign(window, {
    canonicalReceiptMounted: true,
    posts, succeeded, routeStarts, navigated, unexpected, vueErrors,
    notificationVisible: () => useNotificationsStore(pinia).isVisible,
    pendingHttpIds: () => [...pendingHttp.keys()],
    pendingRouteIds: () => [...pendingRoutes.keys()],
    resolveHttp: (id: number) => {
      const resolve = pendingHttp.get(id);
      if (!resolve) throw Error('No pending creation ' + id);
      resolve();
    },
    resolveRoute: (id: number, allowed: boolean) => {
      const resolve = pendingRoutes.get(id);
      if (!resolve) throw Error('No pending receipt route ' + id);
      resolve(allowed);
    },
  });
}
mount().catch(error => { throw error; });

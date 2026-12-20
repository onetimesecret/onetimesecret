// D044. Browser hit testing only. Both request methods use an in-memory fixture.
import { createApp, h, type Component } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView, useRoute } from 'vue-router';
import receiptRoutes from '@/apps/secret/routes/receipt';
import { routeViewKey } from '@/router/viewKey';
import RouteErrorBoundary from '@/shared/components/errors/RouteErrorBoundary.vue';
import { useReceiptStore } from '@/shared/stores/receiptStore';
import {
  mockBurnedReceiptRecordRaw, mockBurnedReceiptDetailsRaw, mockReceiptRecordRaw, mockReceiptDetailsRaw,
} from '@/tests/fixtures/receipt.fixture';

import { watchNavigationAttempts } from '@/router/navigationAttempts';
import en from '@generated/locales/en.json';

const router = createRouter({
  history: createWebHistory(),
  routes: [...receiptRoutes, { path: '/away', component: { render: () => h('p', 'Away page') } }],
});
const pinia = createPinia();
const probe = {
  reads: 0, actions: 0, arrived: false, finished: false,
  finish: null as null | (() => void),
  release: null as null | ((accepted: boolean) => void),
  terminal: () => !!useReceiptStore(pinia).record?.is_destroyed,
};
watchNavigationAttempts(router);
router.beforeEach(to => {
  if (to.path !== '/away') return true;
  return new Promise<boolean>(resolve => { probe.release = resolve; });
});
const response = (done: boolean) => ({
  data: {
    record: {
      ...(done ? mockBurnedReceiptRecordRaw : mockReceiptRecordRaw),
      key: 'first', identifier: 'first', is_destroyed: done,
    },
    details: done ? mockBurnedReceiptDetailsRaw : { ...mockReceiptDetailsRaw, secret_value: 'sample' },
  },
});
const api = {
  async get(path: string) {
    if (path !== '/api/v3/guest/receipt/first') throw Error('Unexpected mock GET');
    probe.reads++;
    return response(probe.reads > 1);
  },
  post(path: string) {
    if (path !== '/api/v3/guest/receipt/first/burn') throw Error('Unexpected mock action');
    probe.actions++;
    return new Promise(resolve => { probe.finish = () => resolve(response(true)); });
  },
};
const app = createApp({
  setup() {
    const route = useRoute();
    const leave = async () => {
      await router.push('/away');
      probe.arrived = route.path === '/away';
      probe.finished = true;
    };
    return () => h('main', [
      h('button', { onClick: leave }, 'Leave page'),
      h(RouterView, null, {
        default: ({ Component }: { Component?: Component }) =>
          h(RouteErrorBoundary, { resetKey: route.fullPath }, {
            default: () => Component ? h(Component, { key: routeViewKey(route) }) : null,
          }),
      }),
    ]);
  },
});
app.use(pinia);
app.provide('api', api);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
router.isReady().then(() => {
  Object.assign(window, { actionProbe: probe });
  app.mount('#app');
});

// D027. Synthetic data and an injected API, even when the app requests another URL.
import { createApp, h, type Component } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView, useRoute } from 'vue-router';
import receiptRoutes from '@/apps/secret/routes/receipt';
import { routeViewKey } from '@/router/viewKey';
import RouteErrorBoundary from '@/shared/components/errors/RouteErrorBoundary.vue';
import { useReceiptStore } from '@/shared/stores/receiptStore';
import {
  mockReceiptRecord, mockReceiptRecordRaw, mockReceiptDetails, mockReceiptDetailsRaw,
} from '@/tests/fixtures/receipt.fixture';

const run = new URLSearchParams(location.search).get('run');
const router = createRouter({ history: createWebHistory(), routes: receiptRoutes });
const pinia = createPinia();
const pending = new Map<string, () => void>();
const requests: string[] = [];
const mounts: string[] = [];

const api = {
  get(path: string) {
    const identifier = path.split('/').pop()!;
    if (path !== '/api/v3/guest/receipt/' + identifier) throw Error('Unexpected GET');
    requests.push(identifier);
    return new Promise(resolve => {
      pending.set(identifier, () => {
        pending.delete(identifier);
        resolve({ data: {
          record: { ...mockReceiptRecordRaw, key: identifier, identifier },
          details: { ...mockReceiptDetailsRaw, secret_value: identifier },
        } });
      });
    });
  },
};

function valueOnPage() {
  const textarea = Array.from(document.querySelectorAll('textarea')).find(
    field => field.value === 'first' || field.value === 'second'
  );
  if (!textarea || !textarea.getClientRects().length) return 'absent';
  if (textarea.value === 'first') return 'first';
  if (textarea.value === 'second') return 'second';
  return 'unexpected';
}

const app = createApp({
  setup() {
    const route = useRoute();
    return () => h('main', [
      h('button', { onClick: () => router.push('/receipt/second') }, 'Open second'),
      h(RouterView, null, {
        default: ({ Component }: { Component?: Component }) =>
          h(RouteErrorBoundary, { resetKey: route.fullPath }, {
            default: () => Component ? h(Component, {
              key: routeViewKey(route),
              onVnodeMounted: () => mounts.push(valueOnPage()),
            }) : null,
          }),
      }),
    ]);
  },
});
app.use(pinia);
app.provide('api', api);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en: {} }, missingWarn: false, fallbackWarn: false }));
app.use(router);

const frames: string[] = [];
router.afterEach(to => {
  if (to.params.receiptIdentifier === 'second') {
    const sample = () => {
      frames.push(valueOnPage());
      if (frames.length < 3) requestAnimationFrame(sample);
    };
    requestAnimationFrame(sample);
  }
});

router.isReady().then(() => {
  if (run === 'preload') {
    const store = useReceiptStore(pinia);
    store.record = { ...mockReceiptRecord, key: 'first', identifier: 'first' };
    store.details = { ...mockReceiptDetails, secret_value: 'first' };
  }
  Object.assign(window, {
    receiptProbe: {
      requests, mounts, frames, valueOnPage,
      finish(key: string) { pending.get(key)!(); },
    },
  });
  app.mount('#app');
});

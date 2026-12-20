// Browser-only message rendering. Stubbed forms and no API traffic.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView, useRoute } from 'vue-router';
import Login from '@/apps/session/views/Login.vue';

const base = location.pathname.startsWith('/embedded/') ? '/embedded/' : '/';
const router = createRouter({
  history: createWebHistory(base),
  routes: [
    { path: '/signin', component: Login },
    { path: '/signup', component: { render: () => h('p', 'Second page') } },
    { path: '/help', component: { render: () => h('p', 'Help') } },
  ],
});
const app = createApp({
  setup() {
    const route = useRoute();
    return () => h('main', [
      h('button', { onClick: () => router.push('/signup') }, 'Next page'),
      h(RouterView, null, {
        default: ({ Component }) => Component && h(Component, { key: route.fullPath }),
      }),
    ]);
  },
});
app.use(createPinia());
app.use(createI18n({
  legacy: false, locale: 'en', messages: { en: {} }, missingWarn: false, fallbackWarn: false,
}));
app.provide('api', {});
app.use(router);
router.isReady().then(() => app.mount('#app'));

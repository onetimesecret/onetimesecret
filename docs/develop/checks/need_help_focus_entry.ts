import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createWebHistory, RouterView } from 'vue-router';
import SecretConfirmationForm from '@/apps/secret/components/canonical/SecretConfirmationForm.vue';
import UnknownSecret from '@/apps/secret/reveal/UnknownSecret.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import en from '@generated/locales/en.json';

let confirmations = 0;
const errors: string[] = [];
const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/', component: { render: () => h('button', { id: 'home-target' }, 'Fixture home') } },
    { path: '/confirmation', component: { render: () => h(SecretConfirmationForm, {
      secretIdentifier: 'fixture-only',
      record: { has_passphrase: true, verification: false } as never,
      details: null,
      isSubmitting: false,
      error: null,
      onUserConfirmed: () => { confirmations++; },
    }) } },
    { path: '/unavailable', component: UnknownSecret },
  ],
});
const pinia = createPinia();
const app = createApp({
  render: () => h('main', { class: 'mx-auto mt-8 max-w-2xl' }, [
    h(RouterView),
    h('button', {
      id: 'native-trigger',
      onClick: () => document.querySelector<HTMLDialogElement>('#native-control')?.showModal(),
    }, 'Native comparison'),
    h('dialog', { id: 'native-control' }, [h('button', { id: 'native-close' }, 'Native close')]),
  ]),
});
app.config.errorHandler = error => { errors.push(String(error)); };
app.use(pinia);
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(router);
const settings = useBootstrapStore(pinia);
settings.$patch({ ui: { help: { enabled: !new URL(location.href).searchParams.has('no-help') } } } as never);
router.isReady().then(() => {
  app.mount('#app');
  Object.assign(window, {
    d097Ready: true,
    d097Errors: errors,
    d097Confirmations: () => confirmations,
    d097Home: () => router.push('/'),
  });
}).catch(error => { throw error; });

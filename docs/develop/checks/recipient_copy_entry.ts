// D039. Render the recipient controls with only synthetic data.
import { createApp, h } from 'vue';
import { createPinia } from 'pinia';
import { createI18n } from 'vue-i18n';
import { createRouter, createMemoryHistory } from 'vue-router';
import Branded from '@/apps/secret/components/branded/SecretDisplayCase.vue';
import Canonical from '@/apps/secret/components/canonical/SecretDisplayCase.vue';
import { SecretDisplayType } from '@/schemas/contracts/secret';
import { mockSecretRecord } from '@/tests/fixtures/receipt.fixture';
import en from '@generated/locales/en.json';

const query = new URLSearchParams(location.search);
const branded = query.has('branded');
const markdown = query.has('markdown');
const value = 'Synthetic **selection**\nSecond line';
const record = {
  ...mockSecretRecord,
  display_type: markdown ? SecretDisplayType.MARKDOWN : SecretDisplayType.TEXT,
  secret_value: value,
};
const app = createApp({
  render: () => h('main', [
    branded ? h(Branded, { record, details: null, domainId: 'example' }) :
      h(Canonical, { record, details: null }),
    h('button', {}, 'Keep focus'),
  ]),
});
app.use(createPinia());
app.use(createI18n({ legacy: false, locale: 'en', messages: { en } }));
app.use(createRouter({
  history: createMemoryHistory(),
  routes: [{ path: '/:all(.*)*', component: { render: () => null } }],
}));
app.provide('api', {});
app.mount('#app');

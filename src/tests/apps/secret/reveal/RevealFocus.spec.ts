import Branded from '@/apps/secret/reveal/branded/ShowSecret.vue';
import Canonical from '@/apps/secret/reveal/canonical/ShowSecret.vue';
import { useSecretStore } from '@/shared/stores/secretStore';
import { createTestingPinia } from '@pinia/testing';
import { flushPromises, mount } from '@vue/test-utils';
import { mockSecretDetails, mockSecretRecord } from '@tests/fixtures/receipt.fixture';
import { createTestI18n } from '@tests/setup';
import { captureAppLogs } from '@tests/utils/appLogs';
import { describe, expect, it, vi } from 'vitest';

vi.mock('vue-router', async (importOriginal) => ({
  ...(await importOriginal<typeof import('vue-router')>()),
  onBeforeRouteUpdate: vi.fn(),
}));

describe.each([
  ['canonical', Canonical, 'h1'],
  ['branded', Branded, 'h2'],
] as const)('%s reveal focus', (_, Screen, heading) => {
  it.each([
    { outcome: 'success', moved: false },
    { outcome: 'success', moved: true },
    { outcome: 'retry', moved: false },
    { outcome: 'retry', moved: true },
  ])('sets focus after $outcome (reader moved focus: $moved)', async ({ outcome, moved }) => {
    captureAppLogs();
    const wrapper = mount(Screen, {
      attachTo: document.body,
      props: {
        secretIdentifier: 'example',
        siteHost: 'example.test',
        displayDomain: 'example.test',
        domainId: 'example',
      },
      global: {
        plugins: [createTestI18n(), createTestingPinia({ createSpy: vi.fn })],
        stubs: {
          BrandedHero: true,
          FooterAttribution: true,
          NeedHelpModal: true,
          OIcon: true,
          RouterLink: true,
          SecretSkeleton: true,
        },
      },
    });
    const elsewhere = document.body.appendChild(document.createElement('button'));
    try {
      const store = useSecretStore();
      await flushPromises();
      const record = { ...mockSecretRecord, identifier: 'example', verification: false };
      store.record = { ...record, secret_value: undefined };
      store.details = { ...mockSecretDetails };
      await flushPromises();

      let finish!: () => void;
      const pending = new Promise<void>((resolve) => {
        finish = resolve;
      });
      store.reveal = vi.fn(async () => {
        await pending;
        if (outcome === 'retry') throw new Error('Service unavailable');
        store.record = record;
        store.details = { ...mockSecretDetails, show_secret: true };
        return { shrimp: '', record, details: store.details };
      });
      const button = wrapper.get<HTMLButtonElement>('[data-testid="secret-reveal-submit"]');
      const submit = button.element;
      submit.focus();
      await button.trigger('keydown', { key: 'Enter' });
      await wrapper.get('form').trigger('submit');
      expect(submit.disabled).toBe(true);
      // Browsers drop focus when the button is disabled. Simulate that in the test DOM.
      elsewhere.focus();
      if (!moved) elsewhere.blur();

      finish();
      await flushPromises();
      if (outcome === 'retry') {
        expect(submit.disabled).toBe(false);
        expect(document.activeElement).toBe(moved ? elsewhere : submit);
      } else {
        expect(wrapper.find('[data-testid="secret-content"]').exists()).toBe(true);
        const target = moved ? elsewhere : wrapper.get(heading).element;
        expect(document.activeElement).toBe(target);
      }
      expect(store.reveal).toHaveBeenCalledTimes(1);
    } finally {
      elsewhere.blur();
      wrapper.unmount();
      elsewhere.remove();
    }
  });
});

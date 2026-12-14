// D030. Resolve the real route table and render the two local contact controls.
// Never follow links. The shared request adapter intercepts every request.
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import Help from '@/apps/secret/support/Help.vue';
import ContactLink from '@/shared/components/ui/ContactLink.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { createTestI18n, setupTestPinia } from '@tests/setup';

enableAutoUnmount(afterEach);

describe('D030 legacy feedback entry points', () => {
  let setup: Awaited<ReturnType<typeof setupTestPinia>>;

  beforeEach(async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('Unexpected fetch')));
    setup = await setupTestPinia({ mountApp: false, mockAxios: true });
    setup.axiosMock?.onAny().reply(503, {});
  });

  afterEach(() => {
    expect(setup.axiosMock?.history.post).toHaveLength(0);
    expect(setup.axiosMock?.history.get).toHaveLength(0);
    expect(globalThis.fetch).not.toHaveBeenCalled();
    setup.axiosMock?.reset();
    vi.unstubAllGlobals();
  });

  it('resolves /help and sends legacy feedback URLs to the client catch-all', { timeout: 30000 }, async () => {
    const { createAppRouter } = await import('@/router');
    const router = createAppRouter();
    try {
      expect(router.resolve('/help').matched.at(-1)?.path).toBe('/help');
      expect(router.resolve('/feedback').name).toBe('NotFound');
      expect(router.resolve('/feedback/?src=test#draft').name).toBe('NotFound');
      expect(router.hasRoute('Feedback')).toBe(false);
    } finally {
      router.options.history.destroy();
    }
  });

  it.each(['', '/contact', 'https://support.example.test/intake'])(
    'uses a plain contact link or hides it for configuration "%s"',
    async url => {
      const bootstrap = useBootstrapStore();
      bootstrap.$patch({
        ui: {
          footer_links: {
            enabled: true,
            groups: [{
              name: 'support',
              i18n_key: 'web.footer.support',
              links: [{ text: 'Contact', i18n_key: 'web.footer.contact', url }],
            }],
          },
        },
      });
      for (const [component, selector] of [
        [Help, '[data-testid="help-contact-support"]'],
        [ContactLink, '[data-testid="contact-link"]'],
      ] as const) {
        const page = mount(component, {
          global: {
            plugins: [setup.pinia, createTestI18n()],
            provide: { api: setup.api },
            stubs: { RouterLink: true, OIcon: true },
          },
        });
        await flushPromises();
        expect(page.find('form, textarea, [contenteditable="true"]').exists()).toBe(false);
        expect(page.find('a[href="/feedback"]').exists()).toBe(false);
        const link = page.find(selector);
        expect(link.exists()).toBe(!!url);
        if (url) {
          expect(link.element.tagName).toBe('A');
          expect(link.attributes('href')).toBe(url);
        }
      }
    }
  );
});

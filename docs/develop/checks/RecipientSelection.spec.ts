// D031. Rendered recipient text controls with an isolated clipboard and request client.
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import Branded from '@/apps/secret/components/branded/SecretDisplayCase.vue';
import Canonical from '@/apps/secret/components/canonical/SecretDisplayCase.vue';
import { SecretDisplayType } from '@/schemas/contracts/secret';
import { createTestI18n, setupTestPinia } from '@tests/setup';
import { mockSecretRecord } from '@tests/fixtures/receipt.fixture';

enableAutoUnmount(afterEach);

const value = 'Synthetic **selection**\nSecond line';
const writeText = vi.fn().mockResolvedValue(undefined);
let setup: Awaited<ReturnType<typeof setupTestPinia>>;

beforeEach(async () => {
  writeText.mockClear();
  vi.stubGlobal('navigator', { clipboard: { writeText } });
  vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new Error('Unexpected fetch')));
  setup = await setupTestPinia({ mountApp: false, mockAxios: true });
  setup.axiosMock?.onAny().reply(503, {});
});

afterEach(() => {
  document.querySelectorAll('body > [role="status"]').forEach(node => node.remove());
  expect(setup.axiosMock?.history.get).toHaveLength(0);
  expect(setup.axiosMock?.history.post).toHaveLength(0);
  expect(globalThis.fetch).not.toHaveBeenCalled();
  setup.axiosMock?.reset();
  vi.unstubAllGlobals();
});

describe.each(['canonical', 'branded'])('%s recipient selection', layout => {
  it.each([SecretDisplayType.TEXT, SecretDisplayType.MARKDOWN])(
    'allows selection in the read-only %s field and copies the full raw value',
    async displayType => {
      const props = {
        record: { ...mockSecretRecord, display_type: displayType, secret_value: value },
        details: null,
      };
      const global = {
        plugins: [setup.pinia, createTestI18n()],
        provide: { api: setup.api },
        stubs: { NeedHelpModal: true, RouterLink: true, OIcon: true, MarkdownRenderer: true },
      };
      const page = layout === 'branded'
        ? mount(Branded, { props: { ...props, domainId: 'synthetic' }, global, attachTo: document.body })
        : mount(Canonical, { props, global, attachTo: document.body });
      if (displayType === SecretDisplayType.MARKDOWN) {
        await page.get('[data-testid="secret-markdown-view-source"]').trigger('click');
      }
      const field = page.get('[data-testid="secret-content"]').element as HTMLTextAreaElement;
      expect(field.readOnly).toBe(true);
      expect(field.disabled).toBe(false);
      expect(field.closest('.cursor-not-allowed, .select-none, .pointer-events-none')).toBeNull();
      expect(getComputedStyle(field).cursor).not.toBe('not-allowed');
      expect(getComputedStyle(field).userSelect).not.toBe('none');
      field.focus();
      expect(document.activeElement).toBe(field);
      field.setSelectionRange(12, 21);
      expect(field.value.slice(field.selectionStart, field.selectionEnd)).toBe('selection');
      field.select();
      expect([field.selectionStart, field.selectionEnd]).toEqual([0, value.length]);
      await page.get('button[title][aria-pressed]').trigger('click');
      await flushPromises();
      expect(writeText).toHaveBeenCalledExactlyOnceWith(value);
      expect(field.value).toBe(value);
    }
  );
});

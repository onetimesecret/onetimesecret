// src/tests/shared/components/forms/GeneratedPasswordPanel.spec.ts

import GeneratedPasswordPanel from '@/shared/components/forms/GeneratedPasswordPanel.vue';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, vi } from 'vitest';

enableAutoUnmount(afterEach);
afterEach(() => vi.restoreAllMocks());

const password = { value: 'synthetic-value', shareUrl: 'https://fixture.invalid/secret/abc' };

function mountPanel() {
  return mount(GeneratedPasswordPanel, {
    props: { password },
    attachTo: document.body,
    global: { plugins: [createTestI18n()], stubs: { OIcon: true } },
  });
}

describe('GeneratedPasswordPanel', () => {
  it.each(['password', 'link'])(
    'selects the %s for the keyboard when the clipboard refuses it',
    async (field) => {
      vi.spyOn(window, 'navigator', 'get').mockReturnValue({} as Navigator);
      const wrapper = mountPanel();
      const input = wrapper.get<HTMLInputElement>(`[data-testid="generated-password-${field}"]`);
      expect(wrapper.get('[role="status"]').text()).toBe('');

      await wrapper.get(`[data-testid="generated-password-copy-${field}"]`).trigger('click');
      await flushPromises();

      expect(document.activeElement).toBe(input.element);
      expect([input.element.selectionStart, input.element.selectionEnd]).toEqual([
        0,
        input.element.value.length,
      ]);
      expect(wrapper.get('[role="status"]').text()).toBe(
        'web.secrets.generated_password_copy_manually'
      );
    }
  );

  it('keeps Cmd/Ctrl+Enter from the shortcut of the form', () => {
    const wrapper = mountPanel();
    const onWindow = vi.fn();
    window.addEventListener('keydown', onWindow);

    wrapper
      .get('h2')
      .element.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Enter', ctrlKey: true, bubbles: true })
      );

    window.removeEventListener('keydown', onWindow);
    expect(onWindow).not.toHaveBeenCalled();
  });

  it('names each copy button after its field', () => {
    const names = mountPanel()
      .findAll('[role="group"]')
      .map((group) => group.attributes('aria-label'));

    expect(names).toEqual(['web.secrets.generated_password_label', 'web.LABELS.secret_link']);
  });
});

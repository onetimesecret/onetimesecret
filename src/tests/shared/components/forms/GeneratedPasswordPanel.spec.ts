// src/tests/shared/components/forms/GeneratedPasswordPanel.spec.ts

import GeneratedPasswordPanel from '@/shared/components/forms/GeneratedPasswordPanel.vue';
import { createTestI18n } from '@tests/setup';
import { enableAutoUnmount, flushPromises, mount } from '@vue/test-utils';
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest';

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
  it.each([false, true])(
    'clears the password confirmation when a delayed link copy finishes (link removed: %s)',
    async (removed) => {
      let finish!: () => void;
      const pending = new Promise<void>((resolve) => {
        finish = resolve;
      });
      const writeText = vi.fn().mockReturnValueOnce(pending).mockResolvedValueOnce(undefined);
      vi.spyOn(window, 'navigator', 'get').mockReturnValue({
        clipboard: { writeText },
      } as unknown as Navigator);
      const wrapper = mountPanel();
      const link = wrapper.get('[data-testid="generated-password-copy-link"]');
      const value = wrapper.get('[data-testid="generated-password-copy-password"]');
      await link.trigger('click');
      await value.trigger('click');
      await flushPromises();
      expect(value.attributes('aria-label')).toBe('web.STATUS.copied');
      expect(link.attributes('aria-label')).toBe('web.LABELS.copy_to_clipboard');

      if (removed) await wrapper.setProps({ password: { ...password, shareUrl: null } });
      finish();
      await flushPromises();
      expect(value.attributes('aria-label')).toBe('web.LABELS.copy_to_clipboard');
      if (!removed) expect(link.attributes('aria-label')).toBe('web.STATUS.copied');
      expect(wrapper.text().includes('web.STATUS.copied')).toBe(!removed);
    }
  );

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

  it('leaves the focus where the creator moved it while the clipboard was asked', async () => {
    let refuse!: () => void;
    const writeText = vi.fn(
      () => new Promise<void>((_resolve, reject) => (refuse = () => reject(new Error('refused'))))
    );
    vi.spyOn(window, 'navigator', 'get').mockReturnValue({
      clipboard: { writeText },
    } as unknown as Navigator);
    const wrapper = mountPanel();
    await flushPromises();
    await wrapper.get('[data-testid="generated-password-copy-password"]').trigger('click');
    const dismiss = wrapper.get<HTMLElement>('[data-testid="generated-password-dismiss"]').element;
    dismiss.focus();

    refuse();
    await flushPromises();

    expect(document.activeElement).toBe(dismiss);
    expect(wrapper.get('[role="status"]').text()).not.toBe('');
  });

  it('comes into view and can take the focus from a click on its text', async () => {
    const scrollIntoView = vi.fn();
    HTMLElement.prototype.scrollIntoView = scrollIntoView;
    onTestFinished(() => {
      delete (HTMLElement.prototype as Partial<HTMLElement>).scrollIntoView;
    });
    const panel = mountPanel().get<HTMLElement>('section').element;
    await flushPromises();

    expect(scrollIntoView.mock.contexts).toEqual([panel]);
    // Focusable, but not a stop for the Tab key.
    expect(panel.tabIndex).toBe(-1);
    expect(document.activeElement).toBe(panel);
  });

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

// src/tests/shared/components/modals/NeedHelpModal.spec.ts
//
// NeedHelpModal with the real Headless UI Dialog: what is focused when it
// opens and closes, and what names it.

import NeedHelpModal from '@/shared/components/modals/NeedHelpModal.vue';
import { createTestI18n } from '@tests/setup';
import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

vi.mock('@/shared/components/icons/OIcon.vue', () => ({
  default: { name: 'OIcon', template: '<span class="o-icon" />' },
}));

// headlessui's Dialog watches its panel with a ResizeObserver; jsdom has none.
class ResizeObserverStub {
  observe() {}
  unobserve() {}
  disconnect() {}
}

describe('NeedHelpModal', () => {
  let wrapper: VueWrapper;

  beforeEach(() => {
    vi.stubGlobal('ResizeObserver', ResizeObserverStub);
    wrapper = mount(NeedHelpModal, {
      props: { triggerTestId: 'help-trigger' },
      slots: { content: '<h2>Questions</h2><p>Ask the person who sent the link.</p>' },
      attachTo: document.body,
      global: { plugins: [createTestI18n()], stubs: { transition: false } },
    });
  });

  afterEach(() => {
    wrapper.unmount();
    vi.unstubAllGlobals();
  });

  const trigger = () => wrapper.find<HTMLButtonElement>('[data-testid="help-trigger"]').element;
  // The dialog is rendered in a portal on the body.
  const dialog = () => document.querySelector<HTMLElement>('[role="dialog"]');
  const closeButton = () => dialog()!.querySelector<HTMLButtonElement>('button')!;
  const dialogName = () =>
    document.getElementById(dialog()!.getAttribute('aria-labelledby') ?? '')?.textContent?.trim();

  async function open() {
    trigger().click();
    await vi.waitFor(() => expect(dialog()).not.toBeNull());
    await flushPromises();
  }

  const closed = () => vi.waitFor(() => expect(dialog()).toBeNull());

  it('is named by its title', async () => {
    await open();

    expect(dialogName()).toBe('web.LABELS.help_section');
  });

  // Screen readers read out a dialog's description as one string when it
  // opens. The content is a list of questions with headings, so it is left to
  // be read in the dialog.
  it('does not use its content as a description', async () => {
    await open();

    expect(dialog()!.textContent).toContain('Ask the person who sent the link.');
    expect(dialog()!.hasAttribute('aria-describedby')).toBe(false);
  });

  it('focuses its first control when it opens', async () => {
    await open();

    await vi.waitFor(() => expect(document.activeElement).toBe(closeButton()));
  });

  // Safari does not focus a button that is clicked, so the dialog has no
  // earlier focus of its own to go back to.
  it('returns focus to its trigger when it closes', async () => {
    expect(document.activeElement).toBe(document.body);
    await open();

    closeButton().click();
    await closed();
    await flushPromises();

    expect(document.activeElement).toBe(trigger());
  });

  it('returns focus to its trigger after Escape', async () => {
    await open();

    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    await closed();
    await flushPromises();

    expect(document.activeElement).toBe(trigger());
  });
});

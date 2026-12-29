// src/tests/shared/components/ui/JurisdictionToggle.spec.ts

import JurisdictionToggle from '@/shared/components/ui/JurisdictionToggle.vue';
import { markUnrecoverableContent } from '@/utils/unrecoverableContent';
import { createTestI18n } from '@tests/setup';
import { mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest';
import { nextTick, ref } from 'vue';

vi.mock('@/shared/stores/jurisdictionStore', () => ({
  useJurisdictionDisplayNames: () => {
    const regions = [
      { identifier: 'EU', display_name: 'Europe', domain: 'eu.example.test' },
      { identifier: 'CA', display_name: 'Canada', domain: 'ca.example.test' },
    ];
    return {
      currentJurisdictionWithDisplayName: ref(regions[1]),
      jurisdictionsWithDisplayName: ref(regions),
    };
  },
}));

describe('JurisdictionToggle dismissal', () => {
  let wrapper: VueWrapper;
  let button: HTMLButtonElement;

  async function press(key: string) {
    document.activeElement!.dispatchEvent(
      new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true })
    );
    await nextTick();
    await vi.advanceTimersByTimeAsync(0);
  }

  beforeEach(async () => {
    vi.useFakeTimers();
    wrapper = mount(JurisdictionToggle, {
      attachTo: document.body,
      // Keep the leaving option in the DOM for the next key press.
      global: { plugins: [createTestI18n()], stubs: { OIcon: true, transition: false } },
    });
    button = wrapper.get('button').element;
    button.focus();
    await press(' ');
    await vi.runAllTimersAsync();
    expect(document.activeElement).toBe(wrapper.get('[aria-selected="true"]').element);
  });

  afterEach(() => {
    wrapper.unmount();
    vi.useRealTimers();
  });

  describe('selecting a region', () => {
    const navigate = vi.fn();
    const confirm = vi.fn();

    beforeEach(() => {
      vi.stubGlobal('location', {
        set href(url: string) {
          navigate(url);
        },
      });
      vi.stubGlobal('confirm', confirm.mockReturnValue(false));
    });

    afterEach(() => {
      vi.unstubAllGlobals();
      navigate.mockClear();
      confirm.mockClear();
    });

    it.each(['click', 'Enter', 'Space'])('stays on the current region with %s', async (action) => {
      onTestFinished(markUnrecoverableContent());
      if (action === 'click') {
        await wrapper.get('[aria-selected="true"]').trigger('click');
      } else {
        await press(action === 'Space' ? ' ' : action);
      }

      expect(navigate).not.toHaveBeenCalled();
      expect(confirm).not.toHaveBeenCalled();
      expect(button.getAttribute('aria-expanded')).toBe('false');
      expect(document.activeElement).toBe(button);
    });

    it('dismisses the current region before a reveal without navigating', async () => {
      await press('Enter');
      expect(navigate).not.toHaveBeenCalled();
      expect(button.getAttribute('aria-expanded')).toBe('false');
      expect(document.activeElement).toBe(button);
    });

    it('asks once and stays when a region change is cancelled during a reveal', async () => {
      onTestFinished(markUnrecoverableContent());
      await press('ArrowDown');
      await press('Enter');

      expect(confirm).toHaveBeenCalledTimes(1);
      expect(navigate).not.toHaveBeenCalled();
      expect(button.getAttribute('aria-expanded')).toBe('false');
      expect(document.activeElement).toBe(button);
    });

    it('switches once when the user confirms a change after tabbing to another option', async () => {
      onTestFinished(markUnrecoverableContent());
      confirm.mockReturnValue(true);
      wrapper.get<HTMLElement>('[aria-selected="false"]').element.focus();
      await press(' ');

      expect(confirm).toHaveBeenCalledTimes(1);
      expect(navigate).toHaveBeenCalledExactlyOnceWith('https://eu.example.test/');
    });

    it.each(['Enter', 'Space'])('closes with %s back on the trigger', async (key) => {
      // Shift+Tab from the checked second region through the first option to the button.
      wrapper.get<HTMLElement>('[aria-selected="false"]').element.focus();
      button.focus();
      await press(key === 'Space' ? ' ' : key);

      expect(navigate).not.toHaveBeenCalled();
      expect(confirm).not.toHaveBeenCalled();
      expect(button.getAttribute('aria-expanded')).toBe('false');
      expect(document.activeElement).toBe(button);
    });

    it('switches directly when there is no one-time content', async () => {
      await wrapper.get('[aria-selected="false"]').trigger('click');
      expect(confirm).not.toHaveBeenCalled();
      expect(navigate).toHaveBeenCalledExactlyOnceWith('https://eu.example.test/');
    });
  });

  it.each(['current', 'next'])('returns focus on Escape from the %s region', async (choice) => {
    if (choice === 'next') {
      await press('ArrowDown');
      expect(document.activeElement).toBe(wrapper.get('[aria-selected="false"]').element);
    }

    await press('Escape');
    expect(button.getAttribute('aria-expanded')).toBe('false');
    expect(document.activeElement).toBe(button);

    await press(' ');
    expect(button.getAttribute('aria-expanded')).toBe('true');
    expect(document.activeElement).toBe(wrapper.get('[aria-selected="true"]').element);
  });

  it('leaves focus outside when Escape is pressed on another control', async () => {
    const other = document.body.appendChild(document.createElement('button'));
    try {
      other.focus();
      await press('Escape');
      expect(button.getAttribute('aria-expanded')).toBe('false');
      expect(document.activeElement).toBe(other);
    } finally {
      other.remove();
    }
  });
});

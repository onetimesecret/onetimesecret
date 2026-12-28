// src/tests/shared/components/ui/JurisdictionToggle.spec.ts

import JurisdictionToggle from '@/shared/components/ui/JurisdictionToggle.vue';
import { createTestI18n } from '@tests/setup';
import { mount, type VueWrapper } from '@vue/test-utils';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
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

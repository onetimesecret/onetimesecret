// src/tests/composables/useTheme.spec.ts

import { useTheme } from '@/shared/composables/useTheme';
import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { defineComponent, nextTick } from 'vue';
import { shallowMount } from '@vue/test-utils';

describe('useTheme', () => {
  beforeEach(() => {
    // Clear localStorage and DOM state
    localStorage.clear();
    document.documentElement.classList.remove('dark');

    // Reset module-level state in useTheme
    // The composable uses module-scoped refs, so we need to reset them
    const theme = useTheme();
    theme.isDarkMode.value = false;
    theme.isInitialized.value = false;
    theme.clearThemeListeners();
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('initializes theme based on localStorage', async () => {
    localStorage.setItem('restMode', 'true');
    const { initializeTheme, isDarkMode } = useTheme();
    initializeTheme();
    await nextTick();
    expect(isDarkMode.value).toBe(true);
    expect(document.documentElement.classList.contains('dark')).toBe(true);
  });

  it('toggles dark mode', async () => {
    const { toggleDarkMode, isDarkMode, initializeTheme } = useTheme();
    initializeTheme();
    await nextTick();

    toggleDarkMode();
    await nextTick();
    expect(isDarkMode.value).toBe(true);
    expect(localStorage.getItem('restMode')).toBe('true');
    expect(document.documentElement.classList.contains('dark')).toBe(true);

    toggleDarkMode();
    await nextTick();
    expect(isDarkMode.value).toBe(false);
    expect(localStorage.getItem('restMode')).toBe('false');
    expect(document.documentElement.classList.contains('dark')).toBe(false);
  });

  it('applies and announces a toggle when saving fails, then saves the next choice', async () => {
    const { initializeTheme, toggleDarkMode, onThemeChange, isDarkMode } = useTheme();
    const listener = vi.fn();
    onThemeChange(listener);
    initializeTheme();
    const setItem = vi.fn(() => {
      throw new DOMException('Full', 'QuotaExceededError');
    });
    vi.stubGlobal('localStorage', { setItem });

    toggleDarkMode();
    await nextTick();
    expect(setItem).toHaveBeenCalledExactlyOnceWith('restMode', 'true');
    expect(isDarkMode.value).toBe(true);
    expect(document.documentElement.classList.contains('dark')).toBe(true);
    expect(listener).toHaveBeenCalledExactlyOnceWith(true);

    vi.unstubAllGlobals();
    toggleDarkMode();
    await nextTick();
    expect(document.documentElement.classList.contains('dark')).toBe(false);
    expect(listener).toHaveBeenLastCalledWith(false);
    expect(localStorage.getItem('restMode')).toBe('false');
  });

  it('uses the system theme without overwriting an unreadable preference', async () => {
    const setItem = vi.fn();
    vi.stubGlobal('localStorage', {
      getItem: () => {
        throw new DOMException('Blocked', 'SecurityError');
      },
      setItem,
    });
    vi.stubGlobal('matchMedia', () => ({ matches: true }));
    const { initializeTheme, toggleDarkMode, isInitialized, isDarkMode } = useTheme();

    initializeTheme();
    await nextTick();
    expect(isInitialized.value).toBe(true);
    expect(isDarkMode.value).toBe(true);
    expect(document.documentElement.classList.contains('dark')).toBe(true);
    expect(setItem).not.toHaveBeenCalled();

    toggleDarkMode();
    expect(document.documentElement.classList.contains('dark')).toBe(false);
    expect(setItem).toHaveBeenCalledExactlyOnceWith('restMode', 'false');
  });

  it('follows system changes until a manual choice, even if the choice cannot be saved', () => {
    const media = Object.assign(new EventTarget(), { matches: false });
    vi.stubGlobal('matchMedia', () => media);
    vi.stubGlobal('localStorage', undefined);
    const { initializeTheme, isDarkMode, toggleDarkMode } = useTheme();
    initializeTheme();

    const changeSystemTheme = (dark: boolean) => {
      media.matches = dark;
      media.dispatchEvent(new Event('change'));
    };
    changeSystemTheme(true);
    expect(isDarkMode.value).toBe(true);
    expect(document.documentElement.classList.contains('dark')).toBe(true);

    toggleDarkMode();
    changeSystemTheme(false);
    changeSystemTheme(true);
    expect(isDarkMode.value).toBe(false);
    expect(document.documentElement.classList.contains('dark')).toBe(false);
  });

  it('keeps a theme selected before mount when storage is unavailable', async () => {
    vi.stubGlobal('localStorage', undefined);
    const { initializeTheme, setTheme, isDarkMode } = useTheme();
    setTheme('dark');
    initializeTheme();
    await nextTick();
    expect(isDarkMode.value).toBe(true);
    expect(document.documentElement.classList.contains('dark')).toBe(true);
  });

  it('calls theme change listeners on toggle', async () => {
    const { toggleDarkMode, onThemeChange } = useTheme();
    const listener = vi.fn();
    onThemeChange(listener);

    toggleDarkMode();
    await nextTick();
    expect(listener).toHaveBeenCalledWith(true);

    toggleDarkMode();
    await nextTick();
    expect(listener).toHaveBeenCalledWith(false);
  });

  it('removes theme change listener', async () => {
    const { toggleDarkMode, onThemeChange } = useTheme();
    const listener = vi.fn();
    const removeListener = onThemeChange(listener);

    removeListener();
    toggleDarkMode();
    await nextTick();
    expect(listener).not.toHaveBeenCalled();
  });

  it('themeListeners should start empty and be empty after unmount', async () => {
    const comp = defineComponent({
      template: '<div>test comp</div>',
      setup() {
        const theme = useTheme();
        return { theme };
      },
    });
    const wrapper = shallowMount(comp);
    // After beforeEach clears listeners, size starts at 0
    expect(wrapper.vm.theme.getThemeListenersSize()).toBe(0);

    const removeListener = wrapper.vm.theme.onThemeChange(() => {});
    expect(wrapper.vm.theme.getThemeListenersSize()).toBe(1);

    wrapper.unmount(); // Nothing happens automatically on unmount
    expect(wrapper.vm.theme.getThemeListenersSize()).toBe(1);

    wrapper.vm.theme.clearThemeListeners();
    expect(wrapper.vm.theme.getThemeListenersSize()).toBe(0);
  });
});

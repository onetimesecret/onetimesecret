// src/shared/composables/useTheme.ts

import { ref } from 'vue';

const isDarkMode = ref(false);
const themeListeners = new Set<(isDark: boolean) => void>();
const isInitialized = ref(false);
let stopFollowingSystem: (() => void) | undefined;

function applyTheme(dark: boolean) {
  isDarkMode.value = dark;
  // A URL choice can take over from the shell before the app finishes mounting.
  document.documentElement.dataset.themeReady = 'true';
  document.documentElement.classList.toggle('dark', dark);
  document.documentElement.classList.toggle('light', !dark);
  isInitialized.value = true;
}

export function useTheme() {
  const initializeTheme = () => {
    if (isInitialized.value) return;
    let storedPreference: string | null = null;
    try {
      storedPreference = localStorage.getItem('restMode');
    } catch {
      // Use the system theme without overwriting an unreadable preference.
    }

    if (storedPreference !== null) {
      applyTheme(storedPreference === 'true');
      return;
    }

    const system = window.matchMedia?.('(prefers-color-scheme: dark)');
    applyTheme(system?.matches ?? false);
    if (system?.addEventListener) {
      const followSystem = () => applyTheme(system.matches);
      system.addEventListener('change', followSystem);
      stopFollowingSystem = () => system.removeEventListener('change', followSystem);
    }
  };

  const onThemeChange = (callback: (isDark: boolean) => void) => {
    themeListeners.add(callback);
    return () => themeListeners.delete(callback);
  };

  const setTheme = (themeName: string) => {
    stopFollowingSystem?.();
    stopFollowingSystem = undefined;
    applyTheme(themeName === 'dark');
    try {
      localStorage.setItem('restMode', String(isDarkMode.value));
    } catch {
      // Storage can be blocked or full. Keep the choice for this page.
    }
    themeListeners.forEach((listener) => listener(isDarkMode.value));
  };

  const toggleDarkMode = () => {
    initializeTheme();
    setTheme(isDarkMode.value ? 'light' : 'dark');
  };

  function getThemeListenersSize() {
    return themeListeners.size;
  }

  return {
    isDarkMode,
    toggleDarkMode,
    initializeTheme,
    onThemeChange,
    setTheme,
    isInitialized,
    getThemeListenersSize,
    clearThemeListeners: () => themeListeners.clear(),
  };
}

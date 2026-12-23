<!-- src/shared/components/ui/LanguageToggle.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import { useLanguage } from '@/shared/composables/useLanguage';
  import { useRestoreFocus } from '@/shared/composables/useRestoreFocus';
  import { DEFAULT_LOCALE } from '@/shared/stores/languageStore';
  import { onClickOutside } from '@vueuse/core';
  import { computed, nextTick, onMounted, onUnmounted, ref, useId, watch } from 'vue';

  import OIcon from '@/shared/components/icons/OIcon.vue';

  interface Props {
    compact?: boolean;
    /**
     * Tailwind class to control the maximum height of the dropdown menu.
     * Defaults to 'max-h-96'.
     */
    maxHeight?: string;
  }

  const props = withDefaults(defineProps<Props>(), {
    compact: false,
    maxHeight: 'max-h-96', // Default max height class (384px)
  });

  const emit = defineEmits<{
    (e: 'localeChanged', locale: string): void;
  }>();

  const { t } = useI18n();
  const {
    currentLocale,
    pendingLocale,
    supportedLocalesWithNames,
    updateLanguage,
    initializeLanguage,
  } = useLanguage();

  const isMenuOpen = ref(false);
  const root = ref<HTMLDivElement | null>(null);
  const toggle = ref<HTMLButtonElement | null>(null);
  const menu = ref<HTMLDivElement | null>(null);

  watch(menu, (panel, _previous, onCleanup) => {
    const anchor = panel?.parentElement;
    if (!panel || !anchor) return;

    const viewport = panel.ownerDocument.documentElement;
    const inset = 8;
    let frame = 0;
    let previousWidth = -1;

    const keepInView = () => {
      const width = viewport.clientWidth;
      if (width !== previousWidth) {
        panel.style.maxWidth = `${Math.max(0, width - 2 * inset)}px`;
        previousWidth = width;
      }

      const anchorRight = anchor.getBoundingClientRect().right;
      const panelRight = Math.min(width - inset, Math.max(inset + panel.offsetWidth, anchorRight));
      const right = `${anchorRight - panelRight}px`;
      if (panel.style.right !== right) panel.style.right = right;

      // Neighboring footer controls can move the anchor while the menu is open.
      frame = requestAnimationFrame(keepInView);
    };

    keepInView();
    onCleanup(() => cancelAnimationFrame(frame));
  }, { flush: 'post' });

  const ariaLabel = computed(() =>
    t('web.layout.current_language_is_currentlocal', [currentLocaleName.value])
  );
  const dropdownMode = computed(() => (props.compact ? 'icon' : 'dropdown'));
  const dropdownId = `lang-dropdown-${useId()}`;

  const currentLocaleName = computed(
    () =>
      // Safely access the locale name, fallback to the locale code
      supportedLocalesWithNames.value?.[currentLocale.value] || currentLocale.value
  );

  // The visitor's latest choice: the locale still loading, if any, else the
  // active one. While a switch loads, currentLocale still names the old
  // language, and picking that one again must supersede the pending switch.
  const selectedLocale = computed(() => pendingLocale.value ?? currentLocale.value);

  const selectedLocaleName = computed(
    () => supportedLocalesWithNames.value?.[selectedLocale.value] || selectedLocale.value
  );

  const defaultLocaleName = computed(
    () => supportedLocalesWithNames.value?.[DEFAULT_LOCALE] || DEFAULT_LOCALE
  );

  const canResetToDefault = computed(() => selectedLocale.value !== DEFAULT_LOCALE);

  const resetToDefault = async () => {
    if (!canResetToDefault.value) return;
    // The reset button is removed as soon as the default is the choice.
    focusLanguage(DEFAULT_LOCALE);
    await changeLocale(DEFAULT_LOCALE);
  };

  const menuItems = () =>
    Array.from(
      menu.value?.querySelectorAll<HTMLButtonElement>(
        '[role="menuitem"], [role="menuitemradio"]'
      ) ?? []
    );

  const focusLanguage = (locale: string) => {
    const items = menuItems();
    (items.find((item) => item.lang === locale) ?? items[0])?.focus();
  };

  const openMenu = async () => {
    isMenuOpen.value = true;
    await nextTick();
    focusLanguage(selectedLocale.value);
  };

  const restoreToggleFocus = useRestoreFocus(toggle, isMenuOpen);

  const closeMenu = () => {
    if (!isMenuOpen.value) return;
    isMenuOpen.value = false;
    void restoreToggleFocus();
  };

  const toggleMenu = () => {
    if (isMenuOpen.value) closeMenu();
    else void openMenu();
  };

  // Enter and Space repeat while held down. Only the first press of a key
  // opens the menu or picks an item.
  const openFromKey = (event: KeyboardEvent) => {
    if (!event.repeat) void openMenu();
  };

  const ignoreHeldKey = (event: KeyboardEvent) => {
    if (event.repeat) event.preventDefault();
  };

  // Tab continues from the toggle to the control before or after it.
  const leaveMenu = () => {
    toggle.value?.focus();
    closeMenu();
  };

  const focusMenuEdge = (position: 0 | -1) => menuItems().at(position)?.focus();

  const moveMenuFocus = (direction: -1 | 1) => {
    const items = menuItems();
    if (!items.length) return;

    const currentIndex = items.findIndex((item) => item === item.ownerDocument.activeElement);
    if (currentIndex === -1) {
      focusMenuEdge(direction === 1 ? 0 : -1);
      return;
    }

    items[(currentIndex + direction + items.length) % items.length].focus();
  };

  const announceLanguageChange = (locale: string) => {
    const liveRegion = document.createElement('div');
    liveRegion.setAttribute('role', 'status');
    liveRegion.setAttribute('aria-live', 'polite');
    liveRegion.setAttribute('aria-atomic', 'true');
    liveRegion.className = 'sr-only';
    // Safely access the locale name for announcement
    const localeName = supportedLocalesWithNames.value?.[locale] || locale;
    liveRegion.textContent = t('web.layout.language_changed_to_newlocale', [localeName]);
    document.body.appendChild(liveRegion);
    setTimeout(() => {
      if (document.body.contains(liveRegion)) {
        document.body.removeChild(liveRegion);
      }
    }, 1000);
  };

  const changeLocale = async (newLocale: string) => {
    // Picking the active language while another one loads is a new choice:
    // the pending switch then neither activates nor saves its locale.
    if (newLocale === selectedLocale.value) {
      closeMenu();
      return;
    }

    try {
      await updateLanguage(newLocale);
      // The UI stays in the old language until the new one is active.
      // updateLanguage resolves either way. LocaleLoadNotice reports a failed
      // load; useAsyncHandler logs it and passes its message to useLanguage's
      // state, which this component does not render, so no toast repeats the
      // notice. Announce only a locale that actually became active: a failed
      // load or a newer selection leaves currentLocale elsewhere.
      if (currentLocale.value !== newLocale) return;
      emit('localeChanged', newLocale);
      announceLanguageChange(newLocale);
    } catch (err) {
      console.error('Failed to update language:', err);
    } finally {
      closeMenu();
    }
  };

  // The click decides where focus goes, so it is not returned to the toggle.
  onClickOutside(root, () => {
    isMenuOpen.value = false;
  });

  const handleEscapeKey = (event: KeyboardEvent) => {
    if (event.key === 'Escape') {
      closeMenu();
    }
  };

  onMounted(() => {
    initializeLanguage();
    document.addEventListener('keydown', handleEscapeKey);
  });

  onUnmounted(() => {
    document.removeEventListener('keydown', handleEscapeKey);
  });
</script>

<template>
  <div
    ref="root"
    class="relative flex items-center">
    <!-- Button remains the same -->
    <button
      ref="toggle"
      type="button"
      data-testid="language-toggle"
      :class="[
        'inline-flex items-center justify-center rounded-md transition-colors',
        'focus:ring-2 focus:ring-brand-600 focus:outline-none dark:focus:ring-brand-400',
        'focus:ring-offset-2 focus:ring-offset-white dark:ring-offset-gray-900',
        'text-gray-700 dark:text-gray-400',
        'hover:bg-gray-200 hover:text-gray-900 dark:hover:bg-gray-700 dark:hover:text-gray-200',
        dropdownMode === 'icon'
          ? ['size-10 p-1']
          : ['w-full px-4 py-2', 'bg-gray-100 dark:bg-gray-800'],
      ]"
      :aria-label="ariaLabel"
      :aria-expanded="isMenuOpen"
      :aria-controls="dropdownId"
      aria-haspopup="true"
      @click="toggleMenu"
      @keydown.down.prevent="openFromKey"
      @keydown.enter.prevent="openFromKey"
      @keydown.space.prevent="openFromKey">
      <!-- Button content remains the same -->
      <template v-if="compact">
        <OIcon
          class="size-5"
          collection="heroicons"
          name="language" />
      </template>
      <template v-else>
        <svg
          xmlns="http://www.w3.org/2000/svg"
          class="mr-2 size-5"
          fill="none"
          viewBox="0 0 24 24"
          stroke="currentColor"
          aria-hidden="true">
          <path
            stroke-linecap="round"
            stroke-linejoin="round"
            stroke-width="2"
            d="M3 5h12M9 3v2m1.048 9.5A18.022 18.022 0 016.412 9m6.088 9h7M11 21l5-10 5 10M12.751 5C11.783 10.77 8.07 15.61 3 18.129" />
        </svg>
        {{ currentLocaleName }}
        <svg
          class="-mr-1 ml-2 size-5"
          xmlns="http://www.w3.org/2000/svg"
          viewBox="0 0 20 20"
          fill="currentColor"
          aria-hidden="true">
          <path
            fill-rule="evenodd"
            d="M5.293 7.293a1 1 0 011.414 0L10 10.586l3.293-3.293a1 1 0 111.414 1.414l-4 4a1 1 0 01-1.414 0l-4-4a1 1 0 010-1.414z"
            clip-rule="evenodd" />
        </svg>
      </template>
    </button>

    <div
      v-if="isMenuOpen"
      :id="dropdownId"
      ref="menu"
      :class="[
        'absolute right-0 bottom-full z-[49] mb-2 w-56 rounded-md',
        'bg-white shadow-lg ring-1 ring-black/5 focus:outline-none',
        'dark:bg-gray-800 dark:ring-white/20',
      ]"
      role="menu"
      aria-orientation="vertical"
      @keydown.up.prevent="moveMenuFocus(-1)"
      @keydown.down.prevent="moveMenuFocus(1)"
      @keydown.home.prevent="focusMenuEdge(0)"
      @keydown.end.prevent="focusMenuEdge(-1)"
      @keydown.enter="ignoreHeldKey"
      @keydown.space="ignoreHeldKey"
      @keydown.tab="leaveMenu">
      <!-- Apply the maxHeight prop here -->
      <div
        :class="['overflow-y-auto py-1', props.maxHeight]"
        role="none">
        <!-- Header: Reset to default or show current selection -->
        <div
          class="border-b border-gray-200 px-4 py-2 text-sm font-medium dark:border-gray-700"
          role="presentation">
          <button
            v-if="canResetToDefault"
            type="button"
            role="menuitem"
            tabindex="-1"
            @click="resetToDefault"
            class="flex w-full items-center justify-between rounded-md py-1 text-gray-700 transition-colors hover:text-brand-600 dark:text-gray-100 dark:hover:text-brand-400"
            :title="t('web.layout.reset_to_default_language', [defaultLocaleName])">
            <span class="font-bold">{{ selectedLocaleName }}</span>
            <OIcon
              collection="heroicons"
              name="x-mark"
              class="size-5 text-gray-400 hover:text-brand-500 dark:text-gray-500 dark:hover:text-brand-400"
              aria-hidden="true" />
          </button>
          <div
            v-else
            class="flex items-center justify-between py-1 font-bold text-gray-700 dark:text-gray-100">
            {{ selectedLocaleName }}
            <OIcon
              collection="heroicons"
              name="check-20-solid"
              class="size-5 text-brand-500"
              aria-hidden="true" />
          </div>
        </div>
        <!-- Menu items remain the same -->
        <button
          v-for="(name, locale) in supportedLocalesWithNames"
          :key="locale"
          @click="changeLocale(locale)"
          :class="[
            'flex w-full items-center justify-between gap-2 font-brand',
            'px-4 py-2 text-left text-base transition-colors',
            'text-gray-900 dark:text-gray-100',
            'hover:bg-gray-200 dark:hover:bg-gray-700',
            'focus:bg-gray-200 focus:outline-none dark:focus:bg-gray-700',
            locale === currentLocale
              ? 'bg-gray-100 font-medium text-brand-600 dark:bg-gray-800 dark:text-brand-400'
              : 'font-normal',
          ]"
          type="button"
          role="menuitemradio"
          tabindex="-1"
          :aria-checked="locale === currentLocale"
          :lang="locale">
          <span class="flex min-w-0 flex-1 items-baseline">
            <span
              class="truncate"
              :title="name"
              >{{ name }}</span
            >
            <span class="ml-2 shrink-0 text-sm text-gray-500 dark:text-gray-400">
              {{ locale }}
            </span>
          </span>
          <OIcon
            v-if="locale === currentLocale"
            collection="heroicons"
            name="check-20-solid"
            class="ml-2 size-5 shrink-0 text-brand-500 dark:text-brand-400"
            aria-hidden="true" />
        </button>
      </div>
    </div>
  </div>
</template>

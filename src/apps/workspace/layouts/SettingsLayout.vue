<!-- src/apps/workspace/layouts/SettingsLayout.vue -->

<!--
  Settings Layout for workspace account settings pages.
  Provides horizontal tab navigation + content area.
  NOTE: This component does NOT include header/footer - those come from
  the route's meta.layout (WorkspaceLayout) via App.vue.
-->

<script setup lang="ts">
import { getSettingsNavigationSections } from '@/apps/workspace/config/settings-navigation';
import OIcon from '@/shared/components/icons/OIcon.vue';
import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
import { debugLog } from '@/utils/debug';
import {
  hasPasswordOf,
  isActiveSessionsEnabledOf,
  isFullAuthModeOf,
  isOwnerOrAdminOf,
  isSsoEnabledOf,
  isSsoOnlyModeOf,
  isWebAuthnEnabledOf,
} from '@/utils/features';
import { useResizeObserver } from '@vueuse/core';
import { computed, ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';
import { useRoute } from 'vue-router';

const { t } = useI18n();
const route = useRoute();
const bootstrapStore = useBootstrapStore();

// Flatten navigation sections into tab items.
//
// Reactivity: deriving feature flags from `bootstrapStore` inside the computed
// registers each accessed field as a dependency. When an accepted refresh or
// changePassword updates the store (e.g. has_password flips after first
// password set), this recomputes and tabs appear without a page reload.
const tabItems = computed(() => {
  const features = {
    hasPassword: hasPasswordOf(bootstrapStore),
    isFullAuthMode: isFullAuthModeOf(bootstrapStore),
    isSsoOnlyMode: isSsoOnlyModeOf(bootstrapStore),
    isOwnerOrAdmin: isOwnerOrAdminOf(bootstrapStore),
    isWebAuthnEnabled: isWebAuthnEnabledOf(bootstrapStore),
    isSsoEnabled: isSsoEnabledOf(bootstrapStore),
    isActiveSessionsEnabled: isActiveSessionsEnabledOf(bootstrapStore),
  };
  const sections = getSettingsNavigationSections(t, features);
  const allItems = sections.flatMap((section) => section.items);
  const visibleItems = allItems.filter((item) => (item.visible ? item.visible() : true));
  debugLog.features('SettingsLayout.tabItems', {
    features,
    allItems: allItems.map(i => i.id),
    visibleItems: visibleItems.map(i => i.id),
  });
  return visibleItems;
});

// /account renders ProfileSettings directly, without the Profile redirect.
const pagePath = computed(() => {
  const path = route.path.replace(/\/$/, '');
  return path === '/account' ? '/account/settings/profile/preferences' : path;
});

const activeTab = computed(() => {
  const matches = (to: string) => pagePath.value === to || pagePath.value.startsWith(to + '/');
  return tabItems.value.find(
    (item) => matches(item.to) || item.children?.some((child) => matches(child.to))
  );
});

const sectionLinks = computed(() =>
  activeTab.value?.children?.filter(
    (child) => child.inSectionNav && (child.visible?.() ?? true)
  ) ?? []
);

// Each settings page can mount a fresh bar. Move just this scroller, so
// restoring the selected tab never moves focus or scrolls the page vertically.
const tabBar = ref<HTMLElement>();

function revealTab() {
  const bar = tabBar.value;
  const link = bar?.querySelector('a:focus') ?? bar?.querySelector('a[aria-current="page"]');
  if (!bar || !link) return;

  const bounds = bar.getBoundingClientRect();
  const tab = link.getBoundingClientRect();
  // A long label can be wider than the bar. Keep its start visible.
  if (tab.width > bounds.width) {
    const rtl = getComputedStyle(bar).direction === 'rtl';
    bar.scrollLeft += Math.round(rtl ? tab.right - bounds.right : tab.left - bounds.left);
  } else if (tab.left < bounds.left) {
    bar.scrollLeft += Math.floor(tab.left - bounds.left);
  } else if (tab.right > bounds.right) {
    bar.scrollLeft += Math.ceil(tab.right - bounds.right);
  }
}

watch([tabBar, pagePath, activeTab], revealTab, { flush: 'post' });
useResizeObserver(tabBar, revealTab);
</script>

<template>
  <div class="mx-auto max-w-5xl px-4 py-8 sm:px-6 lg:px-8">
    <!-- Back to Dashboard -->
    <!-- prettier-ignore-attribute class -->
    <router-link
      to="/"
      class="
        group mb-6 inline-flex items-center gap-2 text-sm text-gray-600 transition-colors
        hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-200">
      <OIcon
        collection="heroicons"
        name="arrow-left"
        class="size-4 transition-transform group-hover:-translate-x-0.5"
        aria-hidden="true" />
      {{ t('web.settings.back_to_dashboard') }}
    </router-link>

    <!-- Page Header -->
    <div class="mb-6">
      <h1 class="text-xl font-medium text-gray-900 dark:text-white">
        {{ t('web.TITLES.account') }}
      </h1>
      <p class="mt-2 text-sm text-gray-600 dark:text-gray-400">
        {{ t('web.settings.manage_your_account_settings_and_preferences') }}
      </p>
    </div>

    <!-- Tab Navigation -->
    <!-- aria-current follows the active tab, not RouterLink's exact-active
         default: the Profile tab links to a redirect (/profile ->
         /profile/preferences) and Security's pages are children of its
         tab, so the exact-active match would leave the current tab
         unmarked. -->
    <nav
      ref="tabBar"
      class="-mb-px flex space-x-1 overflow-x-auto border-b border-gray-200 dark:border-gray-700"
      aria-label="Settings navigation">
      <router-link
        v-for="item in tabItems"
        :key="item.id"
        :to="item.to"
        :aria-current="item === activeTab ? 'page' : undefined"
        :class="[
          'flex items-center gap-2 border-b-2 px-4 py-3 text-sm font-medium whitespace-nowrap transition-colors',
          item === activeTab
            ? 'border-brand-500 text-brand-600 dark:border-brand-400 dark:text-brand-400'
            : 'border-transparent text-gray-500 hover:border-gray-300 hover:text-gray-700 dark:text-gray-400 dark:hover:border-gray-600 dark:hover:text-gray-300',
        ]">
        <OIcon
          :collection="item.icon.collection"
          :name="item.icon.name"
          class="size-4"
          aria-hidden="true" />
        {{ item.label }}
      </router-link>
    </nav>

    <nav
      v-if="activeTab && sectionLinks.length"
      :aria-label="activeTab.label"
      class="mt-4 flex flex-wrap gap-1">
      <router-link
        v-for="link in sectionLinks"
        :key="link.id"
        :to="link.to"
        :aria-current="pagePath === link.to ? 'page' : undefined"
        class="flex min-h-11 items-center rounded-md px-3 py-2 text-sm font-medium wrap-anywhere
          text-gray-700 hover:bg-gray-100 focus-visible:outline-2 focus-visible:outline-offset-2
          focus-visible:outline-brand-600 aria-[current=page]:bg-gray-100 aria-[current=page]:underline
          dark:text-gray-200 dark:hover:bg-gray-800 dark:focus-visible:outline-brand-400
          dark:aria-[current=page]:bg-gray-800">
        {{ link.label }}
      </router-link>
    </nav>

    <!-- Content Area -->
    <div class="pt-6">
      <slot></slot>
    </div>
  </div>
</template>

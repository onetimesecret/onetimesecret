<!-- src/shared/components/ui/AuthRegionLinks.vue -->

<script setup lang="ts">
  import type { JurisdictionWithDisplayName } from '@/shared/stores/jurisdictionStore';

  defineProps<{
    regions: JurisdictionWithDisplayName[];
    destination: '/signin' | '/forgot';
  }>();
</script>

<template>
  <ul
    class="divide-y divide-gray-200 overflow-hidden rounded-lg border border-gray-200
      bg-white text-left text-sm dark:divide-gray-700 dark:border-gray-700 dark:bg-gray-800"
    data-testid="auth-region-links">
    <li v-for="region in regions" :key="region.identifier">
      <a
        :href="`https://${region.domain}${destination}`"
        rel="noreferrer"
        class="flex items-center justify-between gap-2 px-3 py-2.5 text-brand-700
          hover:bg-brand-50 focus-visible:outline-2 focus-visible:-outline-offset-2
          focus-visible:outline-brand-500 dark:text-brand-300 dark:hover:bg-gray-700">
        <span class="flex min-w-0 flex-1 flex-wrap items-baseline justify-between gap-x-3">
          <span class="font-semibold">{{ region.display_name }}</span>
          <span class="text-xs break-all text-gray-600 dark:text-gray-300">{{ region.domain }}</span>
        </span>
        <span aria-hidden="true" class="text-lg leading-none rtl:rotate-180">→</span>
      </a>
    </li>
  </ul>
</template>

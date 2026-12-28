<!-- src/shared/components/ui/AuthRegionLinks.vue -->

<script setup lang="ts">
  import type { JurisdictionWithDisplayName } from '@/shared/stores/jurisdictionStore';

  defineProps<{
    regions: JurisdictionWithDisplayName[];
    destination: '/signin' | '/forgot';
  }>();
</script>

<template>
  <ul class="flex flex-wrap gap-x-4 gap-y-2" data-testid="auth-region-links">
    <li v-for="region in regions" :key="region.identifier">
      <a
        :href="`https://${region.domain}${destination}`"
        rel="noreferrer"
        class="font-medium text-brand-600 underline underline-offset-2
          hover:text-brand-700 dark:text-brand-400 dark:hover:text-brand-300">
        {{ region.display_name }}
      </a>
    </li>
  </ul>
</template>

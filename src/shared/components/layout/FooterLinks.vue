<!-- src/shared/components/layout/FooterLinks.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import type { FooterLinksConfig } from '@/schemas/contracts/bootstrap';
  import { isExternalUrl } from '@/utils/url';
  import { storeToRefs } from 'pinia';
  import { computed } from 'vue';

  const { t } = useI18n();

  const bootstrapStore = useBootstrapStore();
  const { ui } = storeToRefs(bootstrapStore);

  const footerConfig = computed((): FooterLinksConfig | null => ui.value?.footer_links || null);

  const isEnabled = computed((): boolean => footerConfig.value?.enabled === true);

  // Drop links whose URL is empty/missing (e.g. Contact when CONTACT_URL is
  // unset), then drop groups left with no links.
  const linkGroups = computed(() =>
    (footerConfig.value?.groups || [])
      .map(group => ({
        ...group,
        links: (group.links || []).filter(link => link.url?.trim()),
      }))
      .filter(group => group.links.length > 0)
  );
</script>

<template>
  <div
    v-if="isEnabled && linkGroups.length > 0"
    class="flex w-full justify-center border-t border-gray-200 pt-8 dark:border-gray-700">
    <div
      class="flex w-full max-w-6xl flex-col gap-x-12 gap-y-8 px-4 sm:flex-row sm:justify-center">
      <div
        v-for="(group, groupIndex) in linkGroups"
        :key="group.name || `group-${groupIndex}`"
        class="space-y-3">
        <!-- Group title - modify font size here (text-sm) -->
        <h3
          v-if="group.i18n_key"
          class="text-sm font-semibold text-gray-900 dark:text-gray-100">
          {{ t(group.i18n_key) }}
        </h3>

        <!-- Links list -->
        <ul class="space-y-2">
          <li
            v-for="(link, linkIndex) in group.links"
            :key="link.url || `link-${linkIndex}`">
            <!-- prettier-ignore-attribute class -->
            <a
              :href="link.url"
              :target="isExternalUrl(link.url) ? '_blank' : '_self'"
              :rel="isExternalUrl(link.url) ? 'noopener noreferrer' : undefined"
              class="
                 block
                 text-sm text-gray-600
                 transition-colors duration-200
                 hover:text-gray-900
                 dark:text-gray-400
                 dark:hover:text-gray-100">
              {{ link.i18n_key ? t(link.i18n_key) : link.text }}
            </a>
          </li>
        </ul>
      </div>
    </div>
  </div>
</template>

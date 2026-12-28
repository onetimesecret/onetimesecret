<!-- src/shared/components/ui/RecoveryRegionHelp.vue -->

<script setup lang="ts">
  import AuthRegionLinks from '@/shared/components/ui/AuthRegionLinks.vue';
  import { useAuthRegions } from '@/shared/composables/useAuthRegions';
  import { useI18n } from 'vue-i18n';

  defineProps<{ destination: '/signin' | '/forgot'; expanded?: boolean }>();
  const regions = useAuthRegions();
  const { t } = useI18n();
</script>

<template>
  <div
    v-if="regions"
    class="space-y-2 rounded-xl border border-brand-200 bg-brand-50/50 p-4
      text-gray-700 dark:border-brand-800 dark:bg-brand-950/20 dark:text-gray-200"
    data-testid="recovery-region-help">
    <h3 class="text-base font-semibold text-gray-900 dark:text-white">
      {{ expanded ? t('web.help.regions.title') : t('web.help.regions.missing_email') }}
    </h3>
    <p>
      {{ t('web.help.regions.current', { region: regions.current.display_name }) }}
      {{ expanded ? t('web.help.regions.explanation') : t('web.help.regions.elsewhere') }}
    </p>
    <p v-if="expanded">{{ t('web.help.regions.automatic') }}</p>
    <p>{{ t('web.help.regions.find_site') }}</p>
    <p class="pt-1 font-medium">
      {{ destination === '/forgot' ? t('web.help.regions.reset') : t('web.help.regions.sign_in') }}
    </p>
    <AuthRegionLinks :regions="regions.others" :destination="destination" />
    <p v-if="expanded">{{ t('web.help.regions.no_signup') }}</p>
    <p v-else class="text-xs text-gray-600 dark:text-gray-300">
      {{ t('web.help.regions.separate') }}
    </p>
  </div>
</template>

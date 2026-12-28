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
    class="space-y-2"
    data-testid="recovery-region-help">
    <template v-if="expanded">
      <h3 class="font-medium text-gray-800 dark:text-gray-200">
        {{ t('web.help.regions.title') }}
      </h3>
      <p>{{ t('web.help.regions.explanation', { region: regions.current.display_name }) }}</p>
      <p>{{ t('web.help.regions.find_site') }}</p>
    </template>
    <p v-else>
      {{ t('web.help.regions.missing_email') }}
    </p>
    <p class="font-medium">
      {{ destination === '/forgot' ? t('web.help.regions.reset') : t('web.help.regions.sign_in') }}
    </p>
    <AuthRegionLinks :regions="regions.others" :destination="destination" />
    <p v-if="expanded">
      {{ t('web.help.regions.no_signup') }}
    </p>
  </div>
</template>

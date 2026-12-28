<!-- src/apps/session/components/SignInRegionPicker.vue -->

<script setup lang="ts">
  import AuthRegionLinks from '@/shared/components/ui/AuthRegionLinks.vue';
  import { useAuthRegions } from '@/shared/composables/useAuthRegions';
  import { useI18n } from 'vue-i18n';

  defineProps<{ afterError?: boolean }>();
  const regions = useAuthRegions();
  const { t } = useI18n();
</script>

<template>
  <div
    v-if="regions"
    class="space-y-1 text-sm text-gray-700 dark:text-gray-300"
    :data-testid="afterError ? 'signin-region-hint' : 'signin-region-picker'">
    <template v-if="!afterError">
      <p class="font-medium">
        {{ t('web.login.current_region', { region: regions.current.display_name }) }}
      </p>
      <p>{{ t('web.login.separate_accounts') }}</p>
    </template>
    <details name="signin-region">
      <summary
        class="cursor-pointer font-medium text-brand-600 underline underline-offset-2 dark:text-brand-400">
        {{ afterError ? t('web.login.check_region') : t('web.login.change_region') }}
      </summary>
      <AuthRegionLinks
        class="mt-2"
        :class="{ 'justify-center': !afterError }"
        :regions="regions.others"
        destination="/signin" />
    </details>
  </div>
</template>

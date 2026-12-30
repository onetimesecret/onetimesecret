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
    <details name="signin-region">
      <summary
        class="group inline-flex cursor-pointer flex-wrap items-center justify-center gap-x-2
          rounded-sm focus-visible:outline-2 focus-visible:outline-offset-4">
        <template v-if="!afterError">
          <strong>{{ regions.current.display_name }}</strong>
          <span aria-hidden="true">·</span>
        </template>
        <span class="font-medium text-brand-700 underline underline-offset-2 dark:text-brand-300">
          {{ afterError ? t('web.login.check_region') : t('web.login.change_region') }}
        </span>
        <svg
          aria-hidden="true"
          class="size-4 group-open:rotate-180"
          viewBox="0 0 20 20"
          fill="none"
          stroke="currentColor"
          stroke-width="2">
          <path d="m5 8 5 5 5-5" />
        </svg>
      </summary>
      <div class="mt-3 space-y-2 text-left">
        <p v-if="afterError" class="font-medium">
          {{ t('web.login.current_region', { region: regions.current.display_name }) }}
        </p>
        <AuthRegionLinks :regions="regions.others" destination="/signin" />
      </div>
    </details>
    <p v-if="!afterError">{{ t('web.login.separate_accounts') }}</p>
  </div>
</template>

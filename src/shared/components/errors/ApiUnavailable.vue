<!-- src/shared/components/errors/ApiUnavailable.vue -->

<script setup lang="ts">
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useAuthStore } from '@/shared/stores/authStore';
  import { storeToRefs } from 'pinia';
  import { nextTick, onMounted, ref } from 'vue';
  import { useI18n } from 'vue-i18n';

  /**
   * Shown in place of each page that needs the API while API_ENABLED=false
   * (see src/utils/apiAvailability.ts). Its readers are visitors, recipients
   * with a secret link, and people who are signed in. It makes no API request,
   * and sign-out is a page load of /logout, which does not use the API.
   */

  const { t } = useI18n();
  const { isUserPresent } = storeToRefs(useAuthStore());
  const heading = ref<HTMLElement | null>(null);

  // This view replaces the page the visitor asked for: move focus to it so
  // keyboard and screen-reader users hear why.
  onMounted(() => nextTick(() => heading.value?.focus()));
</script>

<template>
  <section
    data-testid="api-unavailable"
    aria-labelledby="api-unavailable-title"
    class="mx-auto my-16 max-w-xl px-4 text-center">
    <OIcon
      collection="heroicons"
      name="x-circle-solid"
      class="mx-auto size-10 text-gray-400 dark:text-gray-500"
      aria-hidden="true" />
    <h1
      id="api-unavailable-title"
      ref="heading"
      tabindex="-1"
      class="mt-4 text-xl font-semibold text-gray-900 focus:outline-none dark:text-gray-100">
      {{ t('web.errors.api_unavailable_title') }}
    </h1>
    <p class="mt-2 text-base text-gray-600 dark:text-gray-300">
      {{ t('web.errors.api_unavailable_body') }}
    </p>
    <p class="mt-2 text-base text-gray-600 dark:text-gray-300">
      {{ t('web.errors.api_unavailable_secret_link') }}
    </p>

    <a
      v-if="isUserPresent"
      href="/logout"
      data-testid="api-unavailable-logout"
      class="mt-6 inline-flex items-center rounded-md bg-brand-600 px-4 py-2 text-sm font-semibold text-white transition-colors hover:bg-brand-700 focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 focus:outline-none dark:focus:ring-offset-gray-900">
      {{ t('web.COMMON.header_logout') }}
    </a>
  </section>
</template>

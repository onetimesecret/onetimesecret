<!-- src/apps/workspace/components/domains/DomainSetupHeading.vue -->

<script setup lang="ts">
  import { useTemplateRef, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  const props = defineProps<{ loading: boolean; failed: boolean }>();
  const emit = defineEmits<{ reload: [] }>();
  const { t } = useI18n();
  const heading = useTemplateRef('heading');
  const reload = useTemplateRef('reload');

  // Keep Reload focused across retries. When the instructions replace it,
  // move to their heading only if the user hasn't moved elsewhere.
  watch(() => props.failed, (failed) => {
    if (!failed && document.activeElement === reload.value) heading.value?.focus();
  });
</script>

<template>
  <h2
    ref="heading"
    tabindex="-1"
    class="mb-6 text-xl font-bold text-gray-900 dark:text-white">
    <slot></slot>
  </h2>
  <p
    v-if="loading || failed"
    role="status"
    class="text-gray-700 dark:text-gray-300">
    {{ loading ? t('web.domains.loading_domain_information') : t('web.domains.setup_load_failed') }}
  </p>
  <button
    v-if="failed"
    ref="reload"
    data-testid="reload-domain"
    type="button"
    :aria-disabled="loading"
    class="mt-3 rounded-md bg-brand-600 px-4 py-2 text-sm font-medium text-white
      hover:bg-brand-700 focus-visible:ring-2 focus-visible:ring-brand-500 focus-visible:ring-offset-2
      aria-disabled:cursor-wait aria-disabled:opacity-50"
    @click="!loading && emit('reload')">
    {{ t('web.LABELS.reload') }}
  </button>
</template>

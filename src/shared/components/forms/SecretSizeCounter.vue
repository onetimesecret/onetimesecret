<script setup lang="ts">
  import type { secretSize } from '@/shared/utils/secretSize';
  import { computed, unref } from 'vue';
  import { useI18n } from 'vue-i18n';

  defineProps<{ size: ReturnType<typeof secretSize> }>();

  const { t, locale } = useI18n();
  const tag = computed(() => (unref(locale) || 'en').replaceAll('_', '-'));
  const number = computed(() => new Intl.NumberFormat([tag.value, 'en']));
  const bytes = computed(() => new Intl.NumberFormat([tag.value, 'en'], {
    style: 'unit', unit: 'byte', unitDisplay: 'long',
  }));
</script>

<template>
  <!-- Keep the last line of the draft visible. Announce the warning once,
       without reading a new count aloud on every keystroke. -->
  <div class="text-sm">
    <p
      v-if="size.bytes > size.limit / 2"
      class="mt-1 text-end font-medium text-gray-600 tabular-nums dark:text-gray-300">
      {{ number.format(size.bytes) }} / {{ bytes.format(size.limit) }}
    </p>
    <p aria-live="polite" class="font-medium text-red-700 dark:text-red-400">
      <template v-if="size.overLimit">
        {{ t('web.secrets.content_too_large', { limit: bytes.format(size.limit) }) }}
      </template>
    </p>
  </div>
</template>

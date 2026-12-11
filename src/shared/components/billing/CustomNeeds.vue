<!-- src/shared/components/billing/CustomNeeds.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import ContactLink from '@/shared/components/ui/ContactLink.vue';
  import { usePricingContactUrl } from '@/shared/composables/useFooterConfig';

  /**
   * The "Have questions or need something custom?" block under the plan
   * cards on the pricing page and the plan selector. Its link goes to the
   * pricing contact URL (PRICING_CONTACT_URL), or the site contact URL
   * (CONTACT_URL) when that is unset. With neither, the block is not
   * rendered: it has nothing to offer without a link.
   */
  withDefaults(defineProps<{ headingTag?: 'h2' | 'h3' }>(), { headingTag: 'h2' });

  const { t } = useI18n();
  const { pricingContactUrl } = usePricingContactUrl();
</script>

<template>
  <div
    v-if="pricingContactUrl"
    data-testid="custom-needs"
    class="rounded-lg border border-gray-200 bg-gray-50 p-8 text-center dark:border-gray-700 dark:bg-gray-900/50">
    <component
      :is="headingTag"
      class="text-lg font-semibold text-gray-900 dark:text-white">
      {{ t('web.billing.plans.custom_needs_title') }}
    </component>
    <p class="mt-2 text-sm text-gray-600 dark:text-gray-400">
      {{ t('web.billing.plans.custom_needs_description') }}
    </p>
    <div class="mt-4 flex justify-center">
      <ContactLink :href="pricingContactUrl" />
    </div>
  </div>
</template>

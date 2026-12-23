<!-- src/shared/components/layout/FooterAttribution.vue -->

<!--
  The version link and the "Powered by" link of a page footer. Each footer
  decides which of them it shows (useFooterAnchor) and how they are aligned
  (its class falls through to the root here).
-->
<script setup lang="ts">
  import { useFooterLabels } from '@/shared/composables/useFooterLabels';
  import { useBootstrapStore } from '@/shared/stores/bootstrapStore';
  import { storeToRefs } from 'pinia';
  import { useI18n } from 'vue-i18n';

  defineProps<{
    showVersion: boolean;
    showPoweredBy: boolean;
    showSeparator: boolean;
  }>();

  const { t } = useI18n();
  const { ot_version, ot_version_long } = storeToRefs(useBootstrapStore());
  const { attributionText, attributionTitle, versionTitle } = useFooterLabels();
</script>

<template>
  <div class="flex items-center gap-x-3">
    <span
      v-if="showVersion"
      :title="versionTitle">
      <a
        :href="`https://github.com/onetimesecret/onetimesecret/releases/tag/v${ot_version}`"
        target="_blank"
        rel="noopener noreferrer"
        :aria-label="t('web.layout.release_notes')">
        v{{ ot_version_long }}
      </a>
    </span>
    <span
      v-if="showSeparator"
      class="text-gray-400 dark:text-gray-600"
      aria-hidden="true">
      •
    </span>
    <span
      v-if="showPoweredBy"
      :title="attributionTitle">
      <a
        :href="t('web.COMMON.website_url')"
        target="_blank"
        rel="noopener noreferrer">
        {{ attributionText }}
      </a>
    </span>
  </div>
</template>

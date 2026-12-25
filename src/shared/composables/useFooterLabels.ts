import { useProductIdentity } from '@/shared/stores/identityStore';
import { storeToRefs } from 'pinia';
import { computed } from 'vue';
import { useI18n } from 'vue-i18n';

/** Localized labels for the links selected by useFooterAnchor. */
export function useFooterLabels() {
  const { t } = useI18n();
  const { productName, showPlatformIdentity } = storeToRefs(useProductIdentity());
  const version = computed(() => t('web.COMMON.version'));
  // The attribution links to a website, not to a release.
  const attributionTitle = productName;
  const attributionText = computed(() =>
    t('web.branding.powered_by_onetime_secret', { product_name: productName.value })
  );

  // A version link alone should not add the operator name to a tenant page.
  const versionTitle = computed(() =>
    showPlatformIdentity.value ? `${productName.value} ${version.value}` : version.value
  );

  return { attributionText, attributionTitle, versionTitle };
}

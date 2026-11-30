<!-- src/shared/components/ui/ContactLink.vue -->

<script setup lang="ts">
  import { computed } from 'vue';
  import { useI18n } from 'vue-i18n';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { useContactUrl } from '@/shared/composables/useFooterConfig';
  import { isExternalUrl } from '@/utils/url';

  /**
   * A link to the operator's contact or support page. It stands where the
   * feedback control used to: the footer toggle clusters and the "custom
   * needs" blocks on the pricing pages.
   *
   * The target is the site contact URL (CONTACT_URL) unless `href` names
   * another one. With no target the component renders nothing, so a stock
   * install shows no dead link. An absolute http(s) target opens in a new
   * tab, like the footer Contact link.
   */
  interface Props {
    /** Overrides the site contact URL. A blank value renders nothing. */
    href?: string | null;
    /** When true, shows only the icon (the label stays as the accessible name). */
    iconOnly?: boolean;
  }

  const props = withDefaults(defineProps<Props>(), {
    href: undefined,
    iconOnly: false,
  });

  const { t } = useI18n();
  const { contactUrl } = useContactUrl();

  const target = computed((): string | null => {
    if (props.href === undefined) return contactUrl.value;
    return props.href?.trim() || null;
  });

  const isExternal = computed(() => target.value !== null && isExternalUrl(target.value));
</script>

<template>
  <!-- prettier-ignore-attribute class -->
  <a
    v-if="target"
    :href="target"
    :target="isExternal ? '_blank' : undefined"
    :rel="isExternal ? 'noopener noreferrer' : undefined"
    :aria-label="t('web.footer.contact')"
    data-testid="contact-link"
    class="group inline-flex flex-nowrap items-center rounded-md
      bg-gray-200 px-3 py-1.5
      text-sm font-medium whitespace-nowrap text-gray-700
      transition-colors hover:bg-gray-300 hover:text-gray-900
      focus:ring-2 focus:ring-brand-500 focus:ring-offset-2 focus:ring-offset-white focus:outline-none
      sm:space-x-2
      dark:bg-gray-600 dark:text-gray-300
      dark:hover:bg-gray-500 dark:hover:text-gray-100
      dark:focus:ring-brand-400 dark:focus:ring-offset-gray-900">
    <span
      v-if="!iconOnly"
      class="hidden sm:inline sm:pl-1">{{ t('web.footer.contact') }}</span>
    <OIcon
      class="size-5 text-gray-500 transition-colors
        group-hover:text-brand-500
        dark:text-gray-400 dark:group-hover:text-brand-400"
      collection="heroicons"
      name="chat-bubble-bottom-center-text"
      aria-hidden="true" />
  </a>
</template>

<!-- src/apps/secret/components/EncryptionBadge.vue -->

<!--
  Padlock for a receipt row, with its explanation on hover or focus.

  Every secret is encrypted; some also need a passphrase. The icon and the
  accessible name say which. The explanation is extra, for sighted users:

  - It is placed against the row's header line (the badge's positioned
    ancestor), starts at the header's edge and wraps inside it, so a long
    translation stays inside the card.
  - It opens above the header when there is not enough room below it inside
    the card and above the fixed bars at the bottom of the viewport.
  - Escape dismisses it while focus stays on the padlock. The pointer can
    cross the header to reach it; it closes when the pointer leaves the
    header, unless the padlock has focus.

  Place the badge as a direct child of a positioned header line.
-->

<script setup lang="ts">
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import {
    chooseMenuPlacement,
    viewportBottomBoundary,
    type MenuPlacement,
  } from '@/shared/composables/useMenuPlacement';
  import { ref, watch } from 'vue';
  import { useI18n } from 'vue-i18n';

  defineProps<{
    /** Whether the secret also needs a passphrase. */
    hasPassphrase?: boolean | null;
  }>();

  const { t } = useI18n();

  const showTooltip = ref(false);
  const badge = ref<HTMLElement | null>(null);
  const tooltip = ref<HTMLElement | null>(null);
  const placement = ref<MenuPlacement>('below');

  const hideUnlessFocused = () => {
    if (!badge.value?.matches(':focus')) {
      showTooltip.value = false;
    }
  };

  watch(
    tooltip,
    (el, _, onCleanup) => {
      if (!el) return;

      // The header line the explanation is placed against. offsetParent is
      // null while the row is not rendered; the parent is the header then.
      const header = el.offsetParent ?? badge.value?.parentElement ?? null;
      const card = el.closest('ul')?.parentElement;
      const updatePlacement = () => {
        if (!header) return;
        const anchor = header.getBoundingClientRect();
        const clip = card?.getBoundingClientRect();
        const top = Math.max(0, clip?.top ?? 0);
        const bottom = Math.min(viewportBottomBoundary(), clip?.bottom ?? Infinity);
        placement.value = chooseMenuPlacement(
          { top: anchor.top - top, bottom: anchor.bottom - top },
          el.offsetHeight,
          bottom - top,
          0
        );
      };
      const dismiss = (event: KeyboardEvent) => {
        if (event.key === 'Escape' && !event.isComposing && !event.defaultPrevented) {
          showTooltip.value = false;
        }
      };

      updatePlacement();
      window.addEventListener('scroll', updatePlacement, { capture: true, passive: true });
      window.addEventListener('resize', updatePlacement);
      window.addEventListener('keydown', dismiss);
      header?.addEventListener('mouseleave', hideUnlessFocused);
      onCleanup(() => {
        window.removeEventListener('scroll', updatePlacement, true);
        window.removeEventListener('resize', updatePlacement);
        window.removeEventListener('keydown', dismiss);
        header?.removeEventListener('mouseleave', hideUnlessFocused);
      });
    },
    { flush: 'post' }
  );
</script>

<template>
  <div
    ref="badge"
    class="group/encrypt flex-shrink-0"
    @mouseenter="showTooltip = true"
    @focus="showTooltip = true"
    @blur="showTooltip = false"
    tabindex="0"
    role="img"
    :aria-label="
      hasPassphrase
        ? `${t('web.LABELS.encrypted')} + ${t('web.LABELS.passphrase_protected')}`
        : t('web.LABELS.encrypted')
    ">
    <!-- Same weight for both; the check mark is the only difference -->
    <OIcon
      v-if="hasPassphrase"
      collection="tabler"
      name="lock-check"
      size="5" />
    <OIcon
      v-else
      collection="tabler"
      name="lock"
      size="5" />

    <Transition
      enter-active-class="transition duration-150 ease-out"
      enter-from-class="opacity-0 translate-y-1"
      enter-to-class="opacity-100 translate-y-0"
      leave-active-class="transition duration-100 ease-in"
      leave-from-class="opacity-100 translate-y-0"
      leave-to-class="opacity-0 translate-y-1">
      <div
        v-if="showTooltip"
        ref="tooltip"
        :class="placement === 'above' ? 'bottom-full' : 'top-full'"
        class="absolute start-0 z-20 w-max max-w-full rounded bg-gray-800 px-2 py-1 text-xs font-medium text-white shadow-lg [overflow-wrap:anywhere] dark:bg-gray-700">
        <template v-if="hasPassphrase">
          {{ t('web.LABELS.encrypted') }}
          <span class="text-teal-300"> + {{ t('web.LABELS.passphrase_protected') }}</span>
        </template>
        <template v-else>
          {{ t('web.LABELS.encrypted') }}
        </template>
      </div>
    </Transition>
  </div>
</template>

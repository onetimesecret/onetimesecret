<!-- src/shared/components/ui/CopyButton.vue -->

<script lang="ts">
  // All buttons write to the same clipboard. Share only how to dismiss
  // the previous confirmation, never the text that was copied.
  let dismissLastCopy: (() => void) | undefined;
</script>

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import OIcon from '@/shared/components/icons/OIcon.vue';
  import { ref, computed, onBeforeUnmount } from 'vue';
  const { t } = useI18n();

  interface Props {
    text: string;
    interval?: number;
    tooltip?: string | undefined;
    testid?: string;
    labelContext?: string;
  }

  const props = withDefaults(defineProps<Props>(), {
    text: '',
    interval: 2000,
    labelContext: '',
    tooltip: undefined,
  });

  const emit = defineEmits<{ copied: []; copyFailed: [focusUnchanged: boolean] }>();

  const copied = ref(false);
  const showTooltip = ref(false);
  const ariaLabel = computed(() =>
    copied.value ? t('web.STATUS.copied') : t('web.LABELS.copy_to_clipboard')
  );
  const tooltipText = computed(() => props.tooltip || ariaLabel.value);

  let tooltipTimeout: ReturnType<typeof setTimeout> | undefined;
  let copying = false;
  let unmounted = false;

  const writeToClipboard = async (): Promise<boolean> => {
    try {
      const clipboard = navigator.clipboard;
      if (!clipboard?.writeText) return false;
      await clipboard.writeText(props.text);
      return true;
    } catch {
      return false;
    }
  };

  const dismissCopy = () => {
    if (dismissLastCopy === dismissCopy) dismissLastCopy = undefined;
    if (tooltipTimeout !== undefined) clearTimeout(tooltipTimeout);
    tooltipTimeout = undefined;
    copied.value = false;
    showTooltip.value = false;
  };

  const showCopied = () => {
    // Writes can finish out of order, even after this button disappears.
    dismissLastCopy?.();
    if (unmounted) return;

    copied.value = true;
    showTooltip.value = true;
    dismissLastCopy = dismissCopy;
    tooltipTimeout = setTimeout(dismissCopy, props.interval);
    emit('copied');
  };

  const copyToClipboard = async () => {
    if (copying) return;
    dismissCopy();

    copying = true;
    const focusAtStart = document.activeElement;
    const succeeded = await writeToClipboard();
    copying = false;

    if (succeeded) {
      showCopied();
    } else if (!unmounted) {
      showTooltip.value = false;
      emit('copyFailed', document.activeElement === focusAtStart);
    }
  };

  onBeforeUnmount(() => {
    unmounted = true;
    dismissCopy();
  });
</script>

<template>
  <div class="relative inline-block">
    <button
      type="button"
      @click="copyToClipboard"
      @mouseenter="showTooltip = true"
      @mouseleave="showTooltip = false"
      :data-testid="testid"
      class="text-gray-600 hover:text-gray-900 focus:outline-none dark:text-gray-400 dark:hover:text-white"
      :aria-label="labelContext ? `${ariaLabel} – ${labelContext}` : ariaLabel">
      <OIcon
        collection="material-symbols"
        :name="copied ? 'check' : 'content-copy-outline'"
        class="size-5" />
    </button>
    <!-- prettier-ignore-attribute class -->
    <div
      v-if="showTooltip"
      class="absolute bottom-1/2 right-full z-50 mr-2 flex items-center gap-2 rounded-md
        bg-slate-900 px-3.5 py-2 text-sm text-white shadow-lg transition-all duration-300
        dark:bg-slate-700"
      :class="{
        'translate-x-1 opacity-0': !showTooltip,
        'translate-x-0 opacity-100': showTooltip,
      }">
      <OIcon
        v-if="copied"
        collection="material-symbols"
        name="check-circle-outline"
        class="size-4 text-green-400" />
      {{ tooltipText }}
    </div>
  </div>
</template>

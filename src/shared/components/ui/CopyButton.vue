<!-- src/shared/components/ui/CopyButton.vue -->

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

  const showCopied = () => {
    copied.value = true;
    showTooltip.value = true;
    emit('copied');

    tooltipTimeout = setTimeout(() => {
      copied.value = false;
      showTooltip.value = false;
      tooltipTimeout = undefined;
    }, props.interval);
  };

  const copyToClipboard = async () => {
    if (copying) return;
    if (tooltipTimeout !== undefined) clearTimeout(tooltipTimeout);
    copied.value = false;

    copying = true;
    const focusAtStart = document.activeElement;
    const succeeded = await writeToClipboard();
    copying = false;

    if (unmounted) return;
    if (succeeded) {
      showCopied();
    } else {
      showTooltip.value = false;
      emit('copyFailed', document.activeElement === focusAtStart);
    }
  };

  onBeforeUnmount(() => {
    unmounted = true;
    if (tooltipTimeout !== undefined) clearTimeout(tooltipTimeout);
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
        collection="material-symbols"
        name="check-circle-outline"
        class="size-4 text-green-400" />
      {{ tooltipText }}
    </div>
  </div>
</template>

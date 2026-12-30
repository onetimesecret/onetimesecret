<!-- src/apps/workspace/components/dashboard/DeliveryPanel.vue -->

<script setup lang="ts">
  /**
   * The "Delivery" companion tab: recipient-facing text + behaviour for this
   * domain, moved out of the brand editor. Two cards — default Language and
   * Reveal instructions (before/after). Both write the shared BrandSettings
   * record via v-model, so the page's single header Save persists them (the same
   * path the old inline "Recipient page content" section used — locale and the
   * two instruction fields all live on BrandSettings).
   *
   * The parent keeps BrandPreviewColumn mounted alongside this panel: locale
   * and reveal instructions render on the recipient page, so edits here show
   * in the preview live, same as on the Brand tab. Focusing an instruction
   * field emits `instructions-focus` so the page can flip the preview to the
   * matching reveal state — the text being edited is the text on screen.
   */
  import LanguageSelector from '@/apps/workspace/components/dashboard/LanguageSelector.vue';
  import type { BrandSettings } from '@/schemas/shapes/v3/custom-domain';
  import { ref } from 'vue';
  import { Composer, useI18n } from 'vue-i18n';

  const { t } = useI18n();

  const props = defineProps<{
    modelValue: BrandSettings;
    overLimitCounts: { pre: number | null; post: number | null };
    /** Whether the deployment offers per-domain language (hides the whole card). */
    i18nEnabled: boolean;
    previewI18n: Composer;
  }>();

  const emit = defineEmits<{
    (e: 'update:modelValue', value: BrandSettings): void;
    (e: 'instructions-focus', field: 'pre' | 'post'): void;
  }>();

  const update = <K extends keyof BrandSettings>(key: K, value: BrandSettings[K]) => {
    emit('update:modelValue', { ...props.modelValue, [key]: value });
  };

  const preInput = ref<HTMLInputElement | null>(null);
  const postInput = ref<HTMLInputElement | null>(null);
  defineExpose({
    focusInvalidInstruction() {
      const input = props.overLimitCounts.pre ? preInput.value : postInput.value;
      input?.focus();
      input?.scrollIntoView?.({ block: 'center' });
    },
  });

  // Instruction fields are free text and may be left blank — the recipient page
  // falls back to the built-in copy for the selected language.
  const onInstruction = (
    key: 'instructions_pre_reveal' | 'instructions_post_reveal',
    event: Event
  ) => {
    update(key, (event.target as HTMLInputElement).value as BrandSettings[typeof key]);
  };
</script>

<template>
  <div class="space-y-4">
    <!-- Language -->
    <div
      v-if="i18nEnabled"
      class="rounded-lg border border-gray-200 bg-white p-6 dark:border-gray-700 dark:bg-gray-800">
      <h3 class="font-brand-slab text-base font-bold text-gray-900 dark:text-gray-100">
        {{ t('web.branding.delivery_language') }}
      </h3>
      <p class="mt-1 field-hint">
        {{ t('web.branding.delivery_language_hint') }}
      </p>
      <div class="mt-3">
        <LanguageSelector
          :model-value="modelValue.locale ?? ''"
          :preview-i18n="previewI18n"
          @update:model-value="(value) => update('locale', value as BrandSettings['locale'])" />
      </div>
    </div>

    <!-- Reveal instructions -->
    <div class="rounded-lg border border-gray-200 bg-white p-6 dark:border-gray-700 dark:bg-gray-800">
      <h3 class="font-brand-slab text-base font-bold text-gray-900 dark:text-gray-100">
        {{ t('web.branding.delivery_reveal_instructions') }}
      </h3>
      <p class="mt-1 field-hint">
        {{ t('web.branding.delivery_reveal_instructions_hint') }}
      </p>
      <div class="mt-3 space-y-3">
        <label class="block">
          <span class="field-label">
            {{ t('web.branding.delivery_before_reveal') }}
          </span>
          <input
            ref="preInput"
            type="text"
            :aria-invalid="overLimitCounts.pre ? 'true' : undefined"
            :aria-describedby="overLimitCounts.pre ? 'delivery-pre-error' : undefined"
            :value="modelValue.instructions_pre_reveal ?? ''"
            @focus="emit('instructions-focus', 'pre')"
            @input="(e) => onInstruction('instructions_pre_reveal', e)"
            :placeholder="t('web.branding.example_pre_reveal_instructions')"
            class="mt-1.5 field-input" />
        </label>
        <p
          v-if="overLimitCounts.pre"
          id="delivery-pre-error"
          role="alert"
          class="text-sm text-red-700 dark:text-red-300">
          {{ t('web.branding.charactercount_500_characters', [overLimitCounts.pre]) }}
        </p>
        <label class="block">
          <span class="field-label">
            {{ t('web.branding.delivery_after_reveal') }}
          </span>
          <input
            ref="postInput"
            type="text"
            :aria-invalid="overLimitCounts.post ? 'true' : undefined"
            :aria-describedby="overLimitCounts.post ? 'delivery-post-error' : undefined"
            :value="modelValue.instructions_post_reveal ?? ''"
            @focus="emit('instructions-focus', 'post')"
            @input="(e) => onInstruction('instructions_post_reveal', e)"
            :placeholder="t('web.branding.example_post_reveal_instructions')"
            class="mt-1.5 field-input" />
        </label>
        <p
          v-if="overLimitCounts.post"
          id="delivery-post-error"
          role="alert"
          class="text-sm text-red-700 dark:text-red-300">
          {{ t('web.branding.charactercount_500_characters', [overLimitCounts.post]) }}
        </p>
      </div>
    </div>
  </div>
</template>

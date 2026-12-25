<!-- src/apps/secret/components/form/SecretContentInputArea.vue -->

<script setup lang="ts">
  import { useI18n } from 'vue-i18n';
  import MarkdownPreview from '@/shared/components/ui/MarkdownPreview.vue';
  import SecretSizeCounter from '@/shared/components/forms/SecretSizeCounter.vue';
  import { secretSize } from '@/shared/utils/secretSize';
  import { useTextarea } from '@/shared/composables/useTextarea';
  import { SecretDisplayType } from '@/schemas/contracts/secret';
  import { computed, useId } from 'vue';

  const { t } = useI18n();

  const props = withDefaults(
    defineProps<{
      maxLength?: number;
      initialContent?: string;
      cornerClass?: string;
      disabled?: boolean;
      minHeight?: number;
      maxHeight?: number;
      /**
       * How the recipient will see the content. 'markdown' turns the plain
       * textarea into a hybrid editor: the raw Markdown stays editable and a
       * sanitized live preview renders beneath it. The parent owns the field
       * and its control (SecretForm puts the switch under Advanced Options);
       * forms whose endpoint takes no display_type leave it unbound.
       */
      displayType?: SecretDisplayType;
    }>(),
    {
      disabled: false,
      initialContent: '',
      cornerClass: '',
      minHeight: 200,
      maxHeight: 400,
    }
  );

  const emit = defineEmits<{
    (e: 'update:content', content: string): void;
  }>();

  const { content, textareaRef, clearTextarea } = useTextarea({
    initialContent: props.initialContent,
    maxHeight: props.maxHeight,
    onContentChange: (value) => emit('update:content', value),
  });
  const counterId = useId();
  const size = computed(() => secretSize(content.value, props.maxLength));
  const isMarkdown = computed(() => props.displayType === SecretDisplayType.MARKDOWN);

  defineExpose({
    clearTextarea,
    focus: () => textareaRef.value?.focus(),
    overLimit: computed(() => size.value.overLimit),
  });
</script>

<template>
  <div>
    <div class="relative">
      <!-- <div
        id="textarea-focus-announcement"
        aria-live="polite"
        class="sr-only">
        {{ t('web.COMMON.focus_is_now_in_the_main_text_area') }}
      </div> -->
      <!-- prettier-ignore-attribute class -->
      <textarea
        ref="textareaRef"
        v-model="content"
        dir="auto"
        :disabled="disabled"
        :aria-invalid="size.overLimit || undefined"
        :aria-describedby="size.overLimit ? counterId : undefined"
        :class="[cornerClass]"
        :style="{ minHeight: minHeight + 'px', maxHeight: maxHeight + 'px' }"
        class="
          block w-full resize-none
          rounded-lg border border-gray-200/60 p-5
          font-mono text-base leading-relaxed
          text-gray-900 transition-all
          duration-300 placeholder:text-gray-400
          bg-white/80 backdrop-blur-sm
          hover:border-gray-300/80 hover:bg-white/90
          focus:border-blue-500/80 focus:bg-white
          focus:ring-4 focus:ring-blue-500/20
          disabled:bg-gray-50/80 disabled:text-gray-500
          dark:border-gray-700/60 dark:bg-slate-800/80
          dark:text-white dark:placeholder:text-gray-500
          dark:hover:border-gray-600/80 dark:hover:bg-slate-800/90
          dark:focus:border-blue-400/80 dark:focus:bg-slate-800
          dark:focus:ring-blue-400/20
          dark:disabled:bg-slate-900/50
        "
        :placeholder="t('web.COMMON.secret_placeholder')"
        :aria-label="t('web.secrets.enter_the_secret_content_here')"
        data-testid="secret-content-input">
      </textarea>

      <SecretSizeCounter :id="counterId" :size="size" />
    </div>

    <MarkdownPreview
      v-if="isMarkdown && !size.overLimit"
      :source="content"
      :corner-class="cornerClass" />
  </div>
</template>

// src/shared/composables/useTextarea.ts

import { onMounted, ref, watch } from 'vue';

interface TextareaOptions {
  initialContent?: string;
  maxHeight?: number;
  onContentChange?: (content: string) => void;
}

export function useTextarea(options: TextareaOptions) {
  const content = ref(options.initialContent || '');
  const textareaRef = ref<HTMLTextAreaElement | null>(null);
  const maxHeight = options.maxHeight || 400;

  const adjustHeight = () => {
    if (textareaRef.value) {
      textareaRef.value.style.height = 'auto';
      const newHeight = Math.min(textareaRef.value.scrollHeight, maxHeight);
      textareaRef.value.style.height = `${newHeight}px`;
    }
  };
  const clearTextarea = () => {
    content.value = '';
  };

  // v-model owns the entire draft. Cutting it here can send a partial secret.
  watch(content, (value) => {
    options.onContentChange?.(value);
  });
  watch(content, adjustHeight, { flush: 'post' });

  onMounted(adjustHeight);

  return {
    content,
    clearTextarea,
    textareaRef,
    adjustHeight,
  };
}

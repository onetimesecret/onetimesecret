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

  // An input event and requestSubmit() can arrive in the same turn.
  // Publish the whole draft immediately, then resize after Vue renders.
  if (options.onContentChange) {
    watch(content, options.onContentChange, { flush: 'sync' });
  }
  watch(content, adjustHeight, { flush: 'post' });

  onMounted(adjustHeight);

  return {
    content,
    clearTextarea,
    textareaRef,
    adjustHeight,
  };
}

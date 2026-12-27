import { createSharedComposable } from '@vueuse/core';
import { shallowRef } from 'vue';

// Profile supplies a template ref below its language picker. Vue clears it
// on unmount so the same notice can render at the top of other pages.
export const useLocaleSaveNoticeTarget = createSharedComposable(() =>
  shallowRef<HTMLElement | null>(null)
);

// src/shared/composables/useListCountAnnouncement.ts

import { ref, watch } from 'vue';
import { useI18n } from 'vue-i18n';

/**
 * Text for the `role="status"` element of a list that refreshes on its own.
 *
 * The list is not a live region: with `aria-live` on its container a screen
 * reader reads out every change inside a row (a countdown, an opened memo
 * editor, a status that moved on). What a listener needs to hear is that the
 * list grew or shrank.
 *
 * The text is empty for the list the page loads with. Once `loaded()` is
 * true, a change in the number of items sets it to the new count.
 *
 * @param count - number of items in the list
 * @param loaded - whether the first load has finished
 */
export function useListCountAnnouncement(count: () => number, loaded: () => boolean) {
  const { t } = useI18n();
  const announcement = ref('');
  let known: number | null = null;

  watch(
    () => (loaded() ? count() : null),
    (current) => {
      if (current === null) return;
      if (known !== null && current !== known) {
        announcement.value = t('web.LABELS.items_count', { count: current });
      }
      known = current;
    },
    { immediate: true }
  );

  return announcement;
}

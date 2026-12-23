// src/shared/composables/useRestoreFocus.ts

import { nextTick, toValue, type MaybeRefOrGetter } from 'vue';

/**
 * useRestoreFocus - put keyboard focus back after a menu, dialog or button
 * that had it is removed from the page.
 *
 * The browser moves focus to the body when the focused element is removed,
 * and the next Tab then starts at the top of the document. Call the returned
 * function once the change that removes the element is made: it waits for Vue
 * to update the page, then focuses the target. It leaves focus alone when it
 * is already on another control, so a visitor who moved on is not pulled back.
 *
 * @param target - the element to focus, usually the button that opened the panel
 * @param isOpen - whether the panel is open; if it opened again in the
 *   meantime, focus stays with it
 */
export function useRestoreFocus(
  target: MaybeRefOrGetter<HTMLElement | null | undefined>,
  isOpen: MaybeRefOrGetter<boolean> = false
) {
  return async function restoreFocus(): Promise<void> {
    await nextTick();
    const element = toValue(target);
    if (toValue(isOpen) || !element?.isConnected || element.matches(':disabled')) return;

    const { activeElement, body } = element.ownerDocument;
    if (activeElement && activeElement !== body) return;

    element.focus({ preventScroll: true });
  };
}

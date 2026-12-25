// src/shared/utils/refocus.ts

import { nextTick } from 'vue';

/** Whether `control` is still on the page and enabled. */
export const canTakeFocus = (control?: Element | null): control is HTMLElement =>
  control instanceof HTMLElement && control.isConnected && !control.matches(':disabled');

/**
 * Puts the focus back on the control that had it when a request left. The
 * forms that send a secret disable their controls while a request runs, and a
 * browser takes the focus away from a disabled control: the next Tab would
 * start at the top of the page. A sender who moved to another control stays
 * there.
 *
 * @param control - document.activeElement from before the request left
 * @param fallback - finds the control to focus when `control` cannot take the
 *   focus: it left the page, or it is still disabled
 */
export async function refocus(
  control: Element | null,
  fallback?: () => Element | null | undefined
): Promise<void> {
  await nextTick(); // The controls are enabled again.
  const target = canTakeFocus(control) ? control : fallback?.();
  if (!canTakeFocus(target)) return;

  const { activeElement, body } = target.ownerDocument;
  if (activeElement && activeElement !== body && activeElement !== control) return;
  // The sender was at `control`; the fallback can be out of view.
  target.focus({ preventScroll: target === control });
}

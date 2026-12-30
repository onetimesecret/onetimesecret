// src/apps/session/logic/focusSignInError.ts
import { canTakeFocus } from '@/shared/utils/refocus';
import { nextTick } from 'vue';

/** A rejected password sign-in describes both fields with the same error. */
export async function focusSignInError(form: HTMLFormElement, submittedFrom: Element | null) {
  await nextTick(); // Let Vue re-enable the fields and render the error.
  const email = form.querySelector<HTMLInputElement>('input[name="email"]');
  if (!canTakeFocus(email)) return;

  // Disabling a control normally sends focus to the body. For a fast reply
  // WebKit can keep it on the control instead. Respect any new focus choice.
  const { activeElement, body } = form.ownerDocument;
  const stayedOnForm = activeElement === submittedFrom && form.contains(activeElement);
  if (activeElement !== body && !stayedOnForm) return;

  email.focus({ preventScroll: true });
  // On short screens bring both into view, prioritizing the field if only one fits.
  form.querySelector('#signin-error')?.scrollIntoView({ block: 'nearest' });
  email.scrollIntoView({ block: 'nearest' });
}

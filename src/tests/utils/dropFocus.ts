// src/tests/utils/dropFocus.ts

import { expect } from 'vitest';

/**
 * Takes the focus away from the focused control, which has to be disabled by
 * now. A browser does this itself when a control becomes disabled. jsdom
 * leaves the focus there and ignores blur() on such a control, so it is moved
 * to an element that is then removed.
 */
export function dropFocus(): void {
  expect(document.activeElement?.matches(':disabled')).toBe(true);
  const passing = document.body.appendChild(document.createElement('button'));
  passing.focus();
  passing.remove();
  expect(document.activeElement).toBe(document.body);
}

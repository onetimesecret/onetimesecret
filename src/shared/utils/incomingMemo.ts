// src/shared/utils/incomingMemo.ts

import DOMPurify from 'dompurify';

/**
 * Count plain-text Unicode code points for custom-domain memo field feedback.
 * The server normalizes the original input and applies the authoritative limit.
 */
export function incomingMemoLength(value: string): number {
  let text = value;
  // Encoded tags can become markup after parsing. Bound repeated decoding
  // as InputSanitizers#sanitize_plain_text does and stop as soon as stable.
  for (let pass = 0; /[<&]/.test(text); pass++) {
    if (pass === 10) return 0;
    const next = DOMPurify.sanitize(text, {
      ALLOWED_TAGS: [],
      RETURN_DOM_FRAGMENT: true,
    }).textContent ?? '';
    if (next === text) break;
    text = next;
  }
  return Array.from(text.replace(/\p{White_Space}+/gu, ' ').trim()).length;
}

// src/shared/utils/incomingMemo.ts

import DOMPurify from 'dompurify';

/** Collapse Unicode whitespace as IncomingConfig.normalize_memo_text does. */
const collapse = (text: string) => text.replace(/\p{White_Space}+/gu, ' ').trim();

/** The memo with tags removed and character references decoded. */
function plainText(value: string): string {
  let text = value;
  // Encoded tags can become markup after parsing. Bound repeated decoding
  // as InputSanitizers#sanitize_plain_text does and stop as soon as stable.
  for (let pass = 0; /[<&]/.test(text); pass++) {
    if (pass === 10) return '';
    const next = DOMPurify.sanitize(text, {
      ALLOWED_TAGS: [],
      RETURN_DOM_FRAGMENT: true,
    })?.textContent ?? '';
    if (next === text) break;
    text = next;
  }
  return text;
}

/**
 * Count plain-text Unicode code points for custom-domain memo field feedback.
 * The server normalizes the original input and applies the authoritative limit.
 */
export function incomingMemoLength(value: string): number {
  return Array.from(collapse(plainText(value))).length;
}

/**
 * Whether the memo contains tags or character references. The server removes
 * or decodes them, so text shaped like a tag (`<CASE-246>`) would arrive
 * shorter than typed, or empty. It also spaces out block tags (`a<br>b`)
 * where the browser does not, so a count over such text can differ from the
 * server's. The form asks for plain text instead of sending either, on the
 * main site and on custom domains.
 */
export function incomingMemoHasMarkup(value: string): boolean {
  return collapse(plainText(value)) !== collapse(value);
}

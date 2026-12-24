import { expect, test } from '@playwright/test';

test.use({ viewport: { width: 320, height: 480 }, trace: 'off', video: 'off', screenshot: 'off' });

// The confirmation reads the reference from the route. No message or real clipboard needed.
const reference = 'example-reference-for-local-copy-test';

test('a denied retry replaces Copied with a selected reference and manual instructions', async ({
  page,
}) => {
  await page.addInitScript((expected) => {
    let attempts = 0;
    Object.defineProperty(navigator, 'clipboard', {
      value: {
        async writeText(text: string) {
          if (text !== expected || ++attempts === 2) {
            throw new DOMException('Denied', 'NotAllowedError');
          }
        },
      },
    });
  }, reference);
  await page.goto(`/incoming/${reference}`);
  const copy = page.getByTestId('incoming-copy-reference-btn');
  await copy.focus();
  await page.keyboard.press('Enter');
  await expect(copy).toHaveAccessibleName(/copied/i);

  await page.keyboard.press('Enter');
  // Check before the two-second success indicator can expire on its own.
  await expect(copy).toHaveAccessibleName(/copy to clipboard/i, { timeout: 500 });
  const instructions = page.getByRole('status').filter({ hasText: /copy the text manually/i });
  await expect(instructions).toBeInViewport({ ratio: 1 });
  const field = page.getByRole('textbox', { name: /reference id/i });
  await expect(field).toBeFocused();
  await expect(field).toHaveAccessibleDescription(await instructions.innerText());
  await expect(field).not.toBeEditable();
  expect(
    await field.evaluate((el: HTMLTextAreaElement) =>
      el.value.slice(el.selectionStart, el.selectionEnd)
    )
  ).toBe(reference);

  await page.keyboard.press('Tab');
  await expect(copy).toBeFocused();
  await page.keyboard.press('Enter');
  await expect(copy).toHaveAccessibleName(/copied/i);
  await expect(instructions).toHaveCount(0);
});

test('a late clipboard refusal leaves focus where the sender moved it', async ({ page }) => {
  await page.addInitScript(() => {
    Object.defineProperty(navigator, 'clipboard', {
      value: {
        writeText() {
          return new Promise<void>((_, reject) => {
            window.addEventListener('deny-copy', () => reject(new DOMException('Denied')), {
              once: true,
            });
          });
        },
      },
    });
  });
  await page.goto(`/incoming/${reference}`);
  await page.getByTestId('incoming-copy-reference-btn').press('Enter');
  const next = page.getByTestId('incoming-send-another-btn');
  await next.focus();
  await page.evaluate(() => window.dispatchEvent(new Event('deny-copy')));
  await expect(page.getByText(/copy the text manually/i)).toBeVisible();
  await expect(next).toBeFocused();
});

test('a successful retry preserves a manual selection made while waiting', async ({ page }) => {
  await page.addInitScript(() => {
    let first = true;
    Object.defineProperty(navigator, 'clipboard', {
      value: {
        async writeText() {
          if (first) {
            first = false;
            throw new DOMException('Denied', 'NotAllowedError');
          }
          await new Promise((resolve) =>
            window.addEventListener('allow-copy', resolve, { once: true })
          );
        },
      },
    });
  });
  await page.goto(`/incoming/${reference}`);
  const copy = page.getByTestId('incoming-copy-reference-btn');
  await copy.press('Enter');
  const field = page.getByRole('textbox', { name: /reference id/i });
  await expect(field).toBeFocused();
  await copy.press('Enter');
  await page.keyboard.press('Shift+Tab');
  await expect(field).toBeFocused();
  await page.keyboard.press('ControlOrMeta+a');
  await page.evaluate(() => window.dispatchEvent(new Event('allow-copy')));
  await expect(copy).toHaveAccessibleName(/copied/i);
  await expect(field).toBeFocused();
  await expect(field).toHaveAccessibleDescription('');
  expect(
    await field.evaluate((el: HTMLTextAreaElement) =>
      el.value.slice(el.selectionStart, el.selectionEnd)
    )
  ).toBe(reference);
});

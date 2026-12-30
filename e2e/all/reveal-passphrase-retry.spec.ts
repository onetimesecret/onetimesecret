import { randomUUID } from 'node:crypto';
import { expect, test } from '@playwright/test';

test.use({ trace: 'off', video: 'off', screenshot: 'off' });

for (const from of ['button', 'field']) {
  test(`retry a rejected passphrase by keyboard after submitting from the ${from}`, async ({
    browser,
    page,
  }) => {
    const content = randomUUID();
    const passphrase = randomUUID();
    await page.goto('/');
    await page.getByTestId('secret-content-input').fill(content);
    await page.getByTestId('secret-passphrase-input').fill(passphrase);
    await page.getByTestId('split-button-submit').click();
    const link = await page.getByTestId('receipt-secret-link').getByRole('textbox').inputValue();

    const recipient = await browser.newContext({ viewport: { width: 375, height: 320 } });
    try {
      const phone = await recipient.newPage();
      const attempts: number[] = [];
      phone.on('response', (response) => {
        if (
          response.request().method() === 'POST' &&
          /\/secret\/[^/]+\/reveal$/.test(response.url())
        ) {
          attempts.push(response.status());
        }
      });
      await phone.goto(new URL(new URL(link).pathname, page.url()).href);
      const field = phone.getByTestId('secret-reveal-passphrase-input');
      const error = phone.getByTestId('secret-reveal-error');
      await field.fill(randomUUID());
      if (from === 'button') {
        await phone.keyboard.press('Tab');
        await expect(phone.getByTestId('secret-reveal-submit')).toBeFocused();
      } else {
        // Leave just enough room for the field before the error appears.
        await field.evaluate((el) => el.scrollIntoView({ block: 'end', behavior: 'instant' }));
      }
      await phone.keyboard.press('Enter');
      await expect(error).toBeInViewport({ ratio: 1 });
      await expect(field).toBeFocused();
      await expect(field).toBeInViewport({ ratio: 1 });

      // Use the current focus, without Playwright refocusing the field.
      await phone.keyboard.press('ControlOrMeta+a');
      await phone.keyboard.insertText(passphrase);
      await phone.keyboard.press('Enter');
      const revealed = await phone.getByTestId('secret-content').inputValue();
      expect(revealed === content).toBe(true);
      expect(attempts).toEqual([422, 200]);
    } finally {
      await recipient.close();
    }
  });
}

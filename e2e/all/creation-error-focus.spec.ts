import { expect, test } from '@playwright/test';
import { waitForAppReady } from '../support/auth-journey';

test.use({ viewport: { width: 375, height: 320 }, trace: 'off', video: 'off', screenshot: 'off' });

test('the error banner leaves the focused controls visible on the way back', async ({ page }) => {
  await page.goto('/');
  await waitForAppReady(page);

  const draft = page.getByTestId('secret-content-input');
  const passphrase = page.getByTestId('secret-passphrase-input');
  const toggle = page.getByTestId('secret-toggle-passphrase');
  const expiry = page.getByTestId('secret-ttl-select');
  const advanced = page.getByTestId('secret-advanced-options-toggle');
  const submit = page.getByTestId('split-button-submit');
  const banner = page.getByTestId('secret-form-alerts');

  await draft.fill('Keyboard correction test');
  await page.keyboard.press('Tab');
  await expect(passphrase).toBeFocused();
  await page.keyboard.type('x');
  const stops = [toggle, expiry];
  if (await advanced.isVisible()) stops.push(advanced);
  for (const stop of [...stops, submit]) {
    await page.keyboard.press('Tab');
    await expect(stop).toBeFocused();
  }
  await page.keyboard.press('Enter');
  await expect(passphrase).toHaveAttribute('aria-invalid', 'true');
  await expect(banner).toBeVisible();
  await expect(submit).toBeFocused();

  // A control under a sticky banner is still inside the viewport. Check
  // both edges without scrolling it into view on Playwright's behalf.
  for (const control of [...stops.reverse(), passphrase]) {
    await page.keyboard.press('Shift+Tab');
    await expect(control).toBeFocused();
    await expect(control).toBeInViewport({ ratio: 1 });
    await expect.poll(async () => {
      const box = await banner.boundingBox();
      const field = await control.boundingBox();
      return !!box && !!field && field.y >= box.y + box.height;
    }).toBe(true);
  }
  await expect(draft).toHaveValue('Keyboard correction test');
});

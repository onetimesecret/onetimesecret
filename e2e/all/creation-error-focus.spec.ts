import { expect, test } from '@playwright/test';
import { waitForAppReady } from '../support/auth-journey';

test.use({ viewport: { width: 375, height: 320 }, trace: 'off', video: 'off', screenshot: 'off' });

test('the error banner leaves the focused controls visible on the way back', async ({ page }) => {
  // Validation is local. Never create a link if that check regresses.
  let attempts = 0;
  await page.route('**/secret/conceal', (route) => {
    attempts++;
    return route.abort();
  });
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
  // The minimum can be disabled. The bootstrap schema caps the maximum at 1024.
  await page.keyboard.insertText('x'.repeat(1025));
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
  expect(attempts).toBe(0);
  await expect(draft).toHaveValue('Keyboard correction test');
});

test('validation keeps Create Link in view when the error banner moves the form', async ({
  page,
}) => {
  await page.setViewportSize({ width: 1280, height: 720 });
  await page.route('**/secret/conceal', (route) => route.abort());
  await page.goto('/');
  await waitForAppReady(page);

  const draft = page.getByTestId('secret-content-input');
  const passphrase = page.getByTestId('secret-passphrase-input');
  const submit = page.getByTestId('split-button-submit');
  await draft.fill('Keyboard correction test');
  await passphrase.fill('x'.repeat(1025));
  await submit.focus();
  // Start with the button just inside the viewport, regardless of the header height.
  await submit.evaluate((button) => {
    button.scrollIntoView({ block: 'end' });
    window.scrollBy(0, 12);
  });
  await expect(submit).toBeInViewport({ ratio: 1 });

  await page.keyboard.press('Enter');
  await expect(passphrase).toHaveAttribute('aria-invalid', 'true');
  await expect(submit).toBeFocused();
  await expect(submit).toBeInViewport({ ratio: 1 });
});

test('validation keeps the focused field below the sticky error banner', async ({ page }) => {
  await page.route('**/secret/conceal', (route) => route.abort());
  await page.goto('/');
  await waitForAppReady(page);

  const passphrase = page.getByTestId('secret-passphrase-input');
  const banner = page.getByTestId('secret-form-alerts');
  await page.getByTestId('secret-content-input').fill('Keyboard correction test');
  await passphrase.fill('x'.repeat(1025));
  await passphrase.evaluate((field) => {
    field.scrollIntoView({ block: 'start' });
    window.scrollBy(0, -10);
  });
  await expect(passphrase).toBeInViewport({ ratio: 1 });

  await page.keyboard.press('Enter');
  await expect(passphrase).toHaveAttribute('aria-invalid', 'true');
  await expect(banner).toBeVisible();
  await expect(passphrase).toBeFocused();
  await expect
    .poll(async () => {
      const box = await banner.boundingBox();
      const field = await passphrase.boundingBox();
      return !!box && !!field && field.y >= box.y + box.height + 8;
    })
    .toBe(true);
  await expect(passphrase).toBeInViewport({ ratio: 1 });
});

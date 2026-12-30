// e2e/all/password-reset-request.spec.ts

import { expect, test } from '@playwright/test';
import { waitForAppReady } from '../support/auth-journey';

test.use({ viewport: { width: 320, height: 480 }, trace: 'off', video: 'off', screenshot: 'off' });

const refusal = { status: 422, json: { error: 'Check the email address and try again.' } };

test('a refused reset request leaves the address ready for a keyboard correction', async ({
  page,
}) => {
  const attempts: string[] = [];
  await page.route('**/auth/reset-password-request', (route) => {
    attempts.push(route.request().postDataJSON().login);
    return route.fulfill(
      attempts.length === 1 ? refusal : { json: { success: 'Request received.' } }
    );
  });
  await page.goto('/forgot');
  await waitForAppReady(page);

  const email = page.getByTestId('password-reset-email-input');
  const error = page.getByTestId('password-reset-error');
  const initial = 'first@example.invalid';
  const corrected = 'second@example.invalid';
  await email.fill(initial);
  await page.keyboard.press('Tab');
  await expect(page.getByTestId('password-reset-request-submit')).toBeFocused();
  await page.keyboard.press('Enter');

  await expect(error).toBeInViewport({ ratio: 1 });
  await expect(email).toHaveValue(initial);
  await expect(email).toBeFocused();
  await expect(email).toBeInViewport({ ratio: 1 });
  await expect(email).toHaveAccessibleDescription(await error.innerText());

  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.type(corrected);
  await page.keyboard.press('Enter');
  await expect(page.getByTestId('password-reset-success')).toBeInViewport({ ratio: 1 });
  await expect(error).toBeHidden();
  await expect(email).toBeHidden();
  await page.getByTestId('try-different-email').press('Enter');
  await expect(email).toBeFocused();
  await expect(email).toHaveValue('');
  expect(attempts).toEqual([initial, corrected]);
});

test('a late refusal leaves focus where the visitor moved it', async ({ page }) => {
  let release!: () => void;
  const pending = new Promise<void>((resolve) => {
    release = resolve;
  });
  await page.route('**/auth/reset-password-request', async (route) => {
    await pending;
    await route.fulfill(refusal);
  });
  await page.goto('/forgot');
  await waitForAppReady(page);

  const email = page.getByTestId('password-reset-email-input');
  await email.fill('visitor@example.invalid');
  await page.keyboard.press('Enter');
  await expect(email).toBeDisabled();
  await page.keyboard.press('Tab');
  const destination = await page.evaluateHandle(() => document.activeElement);
  expect(
    await destination.evaluate((el) => el instanceof HTMLElement && el !== document.body)
  ).toBe(true);

  release();
  await expect(page.getByTestId('password-reset-error')).toBeVisible();
  await expect(email).toBeEnabled();
  expect(await destination.evaluate((el) => el === document.activeElement)).toBe(true);
});

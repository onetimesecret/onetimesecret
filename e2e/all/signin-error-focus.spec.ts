import { expect, test } from '@playwright/test';
import { randomUUID } from 'node:crypto';

test.use({ viewport: { width: 375, height: 360 }, trace: 'off', video: 'off', screenshot: 'off' });

test('a rejected sign-in leaves the error and the first field in view for a keyboard retry', async ({
  page,
}) => {
  // Keep both attempts local, including the correction.
  let attempts = 0;
  await page.route('**/auth/login', (route) => {
    attempts++;
    return route.fulfill({ status: 401, json: { error: 'Check your email and password.' } });
  });

  await page.goto('/signin');
  const tab = page.getByTestId('tab-password');
  await expect(tab.or(page.getByTestId('signin-form')).first()).toBeVisible();
  if (await tab.isVisible()) await tab.click();

  const form = page.getByTestId('signin-form').or(page.getByTestId('password-panel'));
  const email = form.locator('input[name="email"]');
  const password = form.locator('input[name="password"]');
  const message = form.getByTestId('signin-error-message');
  const address = randomUUID() + '@example.invalid';
  await email.fill(address);
  await page.keyboard.press('Tab');
  await expect(password).toBeFocused();
  await page.keyboard.insertText(randomUUID());
  await page.keyboard.press('Enter');

  await expect(message).toBeVisible();
  await expect(email).toBeFocused();
  await expect(email).toHaveValue(address);
  await expect(email).toHaveAttribute('aria-describedby', 'signin-error');
  await expect(email).toBeInViewport({ ratio: 1 });
  await expect(message).toBeInViewport({ ratio: 1 });
  expect(attempts).toBe(1);

  await page.keyboard.press('Tab');
  await expect(password).toBeFocused();
  await page.keyboard.insertText('x');
  // Retry from the submit button, which can be a screen away from the error.
  const submit = form.locator('button[type="submit"]');
  await submit.focus();
  await submit.scrollIntoViewIfNeeded();
  await page.keyboard.press('Enter');
  await expect.poll(() => attempts).toBe(2);
  await expect(email).toBeFocused();
  await expect(email).toBeInViewport({ ratio: 1 });
  await expect(message).toBeInViewport({ ratio: 1 });
  expect(attempts).toBe(2);
});

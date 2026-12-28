// e2e/all/signin-region.spec.ts

import { expect, test } from '@playwright/test';
import { configureAuthRegions } from '../support/auth-regions';

test('switch sites from the sign-in heading using the keyboard', async ({ page }) => {
  await configureAuthRegions(page);
  await page.goto('/signin');
  const picker = page.getByTestId('signin-region-picker');
  await expect(picker.locator('summary')).toContainText('United States');
  await expect(picker.locator('summary')).toContainText('Change region');
  await expect(picker).toContainText('Sign in where you created your account.');
  const links = picker.getByRole('link');
  await expect(links).toHaveCount(0);
  await picker.locator('summary').press('Enter');
  await expect(links).toHaveCount(2);
  await expect(links.first()).toHaveAccessibleName(/European Union eu.example.com/);
  await expect(links.last()).toHaveAccessibleName(/Canada ca.example.com/);
  await page.keyboard.press('Tab');
  await expect(links.first()).toBeFocused();
  // The outer focus outline must remain visible on the first and last rows.
  await expect(picker.getByRole('list')).toHaveCSS('overflow', 'visible');
  await page.keyboard.press('Tab');
  await expect(links.last()).toBeFocused();
  await expect(links.first()).toHaveAttribute('href', 'https://eu.example.com/signin');
});

for (const tabbed of [true, false]) {
  test(`offer regional sign-in after a rejected ${tabbed ? 'tabbed' : 'standalone'} password`, async ({ page }) => {
    await configureAuthRegions(page, tabbed);
    await page.route('**/auth/login', (route) =>
      route.fulfill({
        status: 401,
        json: {
          error: 'Check your email and password.',
          code: 'invalid_credentials',
          code_scope: 'credential',
        },
      })
    );
    await page.goto('/signin');
    if (tabbed) await page.getByTestId('tab-password').click();
    const form = page.getByTestId(tabbed ? 'password-panel' : 'signin-form');
    const email = form.locator('input[name="email"]');
    const hint = form.getByTestId('signin-region-hint');
    await email.fill('returning@example.invalid');
    await expect(hint).toHaveCount(0);
    await form.locator('input[name="password"]').fill('example-password');
    await form.locator('button[type="submit"]').click();
    await expect(hint).toBeVisible();
    await expect(email).toBeFocused();
    await hint.locator('summary').click();
    await expect(hint.getByText('You’re on the United States site.')).toBeVisible();
    await expect(hint.getByRole('link').first()).toContainText('eu.example.com');
    await expect(hint.getByRole('link', { name: 'Canada' })).toHaveAttribute(
      'href', 'https://ca.example.com/signin'
    );
  });
}

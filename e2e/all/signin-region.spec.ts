// e2e/all/signin-region.spec.ts

import { expect, test } from '@playwright/test';
import { configureAuthRegions } from '../support/auth-regions';

test('switch sites from the sign-in heading using the keyboard', async ({ page }) => {
  await configureAuthRegions(page);
  await page.goto('/signin');
  const picker = page.getByTestId('signin-region-picker');
  await expect(picker).toContainText('Current region: United States');
  await expect(picker).toContainText('Each region has separate accounts.');
  const links = picker.getByRole('link');
  await expect(links).toHaveCount(0);
  await picker.locator('summary').press('Enter');
  await expect(links).toHaveText(['European Union', 'Canada']);
  await page.keyboard.press('Tab');
  await expect(links.first()).toBeFocused();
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
    await expect(hint.getByRole('link', { name: 'Canada' })).toHaveAttribute(
      'href', 'https://ca.example.com/signin'
    );
  });
}

// e2e/all/region-recovery.spec.ts

import { expect, test } from '@playwright/test';
import { configureAuthRegions } from '../support/auth-regions';

test.beforeEach(async ({ page }) => {
  await configureAuthRegions(page);
});

test('Need help offers other sign-in sites before mail delivery advice', async ({ page }) => {
  await page.goto('/signin');
  await page.getByRole('link', { name: 'Need help?' }).click();
  await expect(page).toHaveURL(/\/help$/);
  const help = page.getByTestId('recovery-region-help');
  await expect(help).toContainText('United States');
  await expect(help).toContainText('separate accounts, even if you use the same email address');
  await expect(help).toContainText('subject');
  await expect(help.getByRole('link')).toHaveText(['European Union', 'Canada']);
  await expect(help.getByRole('link').first()).toHaveAttribute('href', 'https://eu.example.com/signin');
  await expect(page.getByText('Check your spam or junk folder')).toBeVisible();
  await page.getByRole('link', { name: 'Reset password', exact: true }).click();
  await expect(page.getByTestId('password-reset-email-input')).toBeVisible();
});

test('a reset request offers another reset site without carrying the address', async ({ page }) => {
  await page.route('**/auth/reset-password-request', (route) =>
    route.fulfill({ json: { success: 'OK' } })
  );
  await page.goto('/forgot');
  await expect(page.getByTestId('recovery-region-help')).toHaveCount(0);
  await page.getByTestId('password-reset-email-input').fill('returning@example.invalid');
  await page.getByTestId('password-reset-request-submit').click();
  await expect(page.getByTestId('password-reset-success')).toContainText(
    'If you have an account in this region (United States), check your inbox for a password reset link.'
  );
  const links = page.getByTestId('auth-region-links').getByRole('link');
  await expect(links.first()).toHaveAttribute('href', 'https://eu.example.com/forgot');
  await expect(links.last()).toHaveAttribute('href', 'https://ca.example.com/forgot');
});

test('magic link confirmation offers regional sign-in and an email correction', async ({ page }) => {
  await page.route('**/auth/email-login-request', (route) =>
    route.fulfill({ json: { success: 'OK' } })
  );
  await page.goto('/signin');
  await page.getByTestId('tab-passwordless').click();
  await page.getByTestId('magic-link-email-input').fill('returning@example.invalid');
  await page.getByTestId('magic-link-panel').getByRole('button').click();
  const confirmation = page.getByTestId('magic-link-sent');
  await expect(confirmation).toContainText(
    'If you have an account in this region (United States), check returning@example.invalid for a sign-in link.'
  );
  await expect(confirmation).toContainText('up to 15 minutes');
  await expect(confirmation.getByRole('link', { name: 'European Union' })).toHaveAttribute(
    'href', 'https://eu.example.com/signin'
  );
  await page.getByTestId('try-different-email').click();
  await expect(page.getByTestId('magic-link-email-input')).toBeVisible();
  await expect(confirmation).toHaveCount(0);
});

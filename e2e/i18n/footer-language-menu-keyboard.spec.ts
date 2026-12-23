// e2e/i18n/footer-language-menu-keyboard.spec.ts

import { expect, test } from '@playwright/test';
import { FRESH_CONTEXT, waitForAppReady } from '../support/auth-journey';

test.use({ ...FRESH_CONTEXT, locale: 'en-US' });

test('arrow keys move between footer languages after opening and reopening', async ({ page }) => {
  await page.goto('/');
  await waitForAppReady(page);

  const footer = page.locator('footer');
  const trigger = footer.getByTestId('language-toggle');
  const menu = footer.getByRole('menu');
  const items = menu.getByRole('menuitemradio');
  const first = items.first();
  const last = items.last();
  await trigger.focus();
  await page.keyboard.press('Enter');
  await expect(items.nth(1)).toBeVisible();
  await page.keyboard.press('Tab');
  await expect(first).toBeFocused();

  await page.keyboard.press('ArrowDown');
  await expect(items.nth(1)).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(first).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(last).toBeFocused();
  await page.keyboard.press('ArrowDown');
  await expect(first).toBeFocused();

  await page.keyboard.press('Escape');
  await expect(menu).toHaveCount(0);
  await trigger.focus();
  await page.keyboard.press('Space');
  await page.keyboard.press('Tab');
  await expect(first).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(last).toBeFocused();
});

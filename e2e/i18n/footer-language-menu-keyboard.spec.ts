// e2e/i18n/footer-language-menu-keyboard.spec.ts

import { expect, test } from '@playwright/test';
import { FRESH_CONTEXT, waitForAppReady } from '../support/auth-journey';

test.use({ ...FRESH_CONTEXT, locale: 'en-US' });

test('the footer language menu can be used with the keyboard alone', async ({ page }) => {
  await page.goto('/');
  await waitForAppReady(page);

  const footer = page.locator('footer');
  const trigger = footer.getByTestId('language-toggle');
  const menu = footer.getByRole('menu');
  const items = menu.getByRole('menuitemradio');
  const active = menu.getByRole('menuitemradio', { checked: true });
  const first = items.first();
  const last = items.last();

  await trigger.focus();
  await page.keyboard.press('Enter');
  await expect(active).toBeFocused();
  await expect(active).toHaveAttribute('lang', 'en');

  await page.keyboard.press('Home');
  await expect(first).toBeFocused();
  await page.keyboard.press('ArrowDown');
  await expect(items.nth(1)).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(first).toBeFocused();
  await page.keyboard.press('ArrowUp');
  await expect(last).toBeFocused();
  await page.keyboard.press('ArrowDown');
  await expect(first).toBeFocused();
  await page.keyboard.press('End');
  await expect(last).toBeFocused();

  // Focus is back on the toggle, so the next key reopens the menu. Space is
  // released on the item that has focus by then, which must not pick it.
  await page.keyboard.press('Escape');
  await expect(menu).toHaveCount(0);
  await expect(trigger).toBeFocused();
  await page.keyboard.press('Space');
  await expect(active).toBeFocused();

  // Tab continues from the toggle. It is the last control on the page, so
  // go back to the one before it.
  await page.keyboard.press('Shift+Tab');
  await expect(menu).toHaveCount(0);
  await expect(footer.getByTestId('theme-toggle')).toBeFocused();
});

test('choosing a footer language with the keyboard returns focus to the toggle', async ({
  page,
}) => {
  await page.goto('/');
  await waitForAppReady(page);

  const footer = page.locator('footer');
  const trigger = footer.getByTestId('language-toggle');
  const menu = footer.getByRole('menu');

  await trigger.focus();
  await page.keyboard.press('Enter');
  await expect(menu.getByRole('menuitemradio', { checked: true })).toBeFocused();
  await page.keyboard.press('ArrowDown');
  const chosen = await page.evaluate(() => (document.activeElement as HTMLElement).lang);
  await page.keyboard.press('Enter');

  await expect(menu).toHaveCount(0);
  await expect(trigger).toBeFocused();
  await page.keyboard.press('Enter');
  await expect(menu.getByRole('menuitemradio', { checked: true })).toHaveAttribute('lang', chosen);
});

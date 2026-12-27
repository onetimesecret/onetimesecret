// e2e/full/user-menu-keyboard.spec.ts

import { expect, test } from '@playwright/test';

test.use({ viewport: { width: 375, height: 667 } });

test('keyboard users can dismiss the User menu and continue a Dashboard draft', async ({ page }) => {
  await page.goto('/dashboard');
  const editor = page.getByRole('textbox', { name: 'Secret content' });
  const trigger = page.getByTestId('user-menu-trigger');
  const menu = page.getByTestId('user-menu-dropdown');
  await editor.fill('Keyboard navigation test');

  await trigger.press('Enter');
  await expect(menu).toBeVisible();
  await page.keyboard.press('Tab');
  await expect(menu.locator(':focus')).toHaveCount(1);
  await page.keyboard.press('Escape');
  await expect(trigger).toBeFocused();

  // Don't wait for the fade. The next Tab must skip the closing menu.
  await page.keyboard.press('Tab');
  await expect(menu).toBeHidden();
  await expect(page.locator('body :focus')).toHaveCount(1);
  await page.keyboard.press('Shift+Tab');
  await expect(trigger).toBeFocused();

  await page.keyboard.press('Enter');
  await expect(menu).toBeVisible();
  // Menu entries vary with workspace permissions.
  for (let i = 0; i < 24 && !(await editor.evaluate((el) => el.matches(':focus'))); i++) {
    await page.keyboard.press('Tab');
  }
  await expect(editor).toBeFocused();
  await expect(menu).toBeHidden();
  await expect(trigger).toHaveAttribute('aria-expanded', 'false');
  await expect(editor).toHaveValue('Keyboard navigation test');
});

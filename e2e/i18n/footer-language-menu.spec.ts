import { expect, test } from '@playwright/test';

import { FRESH_CONTEXT, waitForAppReady } from '../support/auth-journey';

test.use({ ...FRESH_CONTEXT, locale: 'en-US' });

test('keeps the footer language menu in view while resizing from 320 px', async ({ page }) => {
  await page.setViewportSize({ width: 320, height: 800 });
  await page.goto('/');
  await waitForAppReady(page);

  const footer = page.locator('footer');
  const toggle = footer.getByTestId('language-toggle');
  const menu = footer.getByRole('menu');
  await expect(footer.locator('#jurisdiction-button')).toHaveCount(0);
  await toggle.click();
  await expect(menu.getByRole('menuitemradio').first()).toBeVisible();

  // The i18n lane leaves the regions toggle off. The centered layout clips
  // the menu's left edge at 320 px without the viewport clamp.
  for (const width of [320, 1100, 320]) {
    await page.setViewportSize({ width, height: 800 });
    await expect(toggle).toHaveAttribute('aria-expanded', 'true');
    await expect(async () => {
      const { left, right, viewport } = await menu.evaluate((panel) => {
        const { left, right } = panel.getBoundingClientRect();
        return { left, right, viewport: document.documentElement.clientWidth };
      });
      expect(left, 'language menu left edge').toBeGreaterThanOrEqual(0);
      expect(right, 'language menu right edge').toBeLessThanOrEqual(viewport);
      if (width === 1100) {
        const toggleRight = await toggle.evaluate((button) => button.getBoundingClientRect().right);
        expect(right, 'desktop menu alignment').toBeCloseTo(toggleRight, 0);
      }
    }).toPass({ timeout: 5000 });
  }
});

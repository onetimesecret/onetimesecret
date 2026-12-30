// e2e/all/accessibility-keyboard.spec.ts

import { expect, test, type Locator } from '@playwright/test';
import { waitForAppReady } from '../support/auth-journey';
import { THEME_STORAGE_KEY } from '../support/axe';

function boxShadow(control: Locator) {
  return control.evaluate((el) => getComputedStyle(el).boxShadow);
}

async function expectKeyboardFocus(control: Locator, restingShadow: string) {
  await expect(control).toBeFocused();
  await expect(control).toBeVisible();
  // A keyboard indicator can be an outline or a ring added on focus.
  await expect
    .poll(
      () =>
        control.evaluate((el, resting) => {
          const style = getComputedStyle(el);
          const outline =
            parseFloat(style.outlineWidth) > 0 &&
            style.outlineStyle !== 'none' &&
            style.outlineColor !== 'rgba(0, 0, 0, 0)';
          const ring = style.boxShadow !== 'none' && style.boxShadow !== resting;
          return el.matches(':focus-visible') && (outline || ring);
        }, restingShadow),
      { message: 'Expected a visible keyboard focus indicator' }
    )
    .toBe(true);
}

test('Escape returns focus from the Create Link menu without submitting the draft', async ({
  page,
}) => {
  await page.goto('/');
  await waitForAppReady(page);

  const input = page.getByTestId('secret-content-input');
  const submit = page.getByTestId('split-button-submit');
  const toggle = page.getByTestId('split-button-dropdown-toggle');
  const menu = page.getByTestId('split-button-dropdown');

  // Count even submissions that validation or a failed request would leave on the page.
  const submissions = await page.evaluateHandle(() => {
    const attempts = { count: 0 };
    document.addEventListener('submit', () => attempts.count++, true);
    return attempts;
  });

  const draft = 'Keyboard navigation test';
  await input.fill(draft);
  await expect(input).toBeFocused();
  await expect(submit).toBeEnabled();

  const toggleShadow = await boxShadow(toggle);
  const stops = [
    page.getByTestId('secret-passphrase-input'),
    page.getByTestId('secret-toggle-passphrase'),
    page.getByTestId('secret-ttl-select'),
  ];
  const advanced = page.getByTestId('secret-advanced-options-toggle');
  if (await advanced.isVisible()) stops.push(advanced);
  stops.push(submit);

  for (const stop of stops) {
    await page.keyboard.press('Tab');
    await expect(stop).toBeFocused();
  }
  await page.keyboard.press('Tab');
  await expectKeyboardFocus(toggle, toggleShadow);
  await expect(toggle).toHaveAttribute('aria-expanded', 'false');

  await page.keyboard.press('Enter');
  await expect(menu).toBeVisible();
  await expect(toggle).toHaveAttribute('aria-expanded', 'true');
  const option = page.getByTestId('split-button-option-create-link');
  const optionShadow = await boxShadow(option);
  await page.keyboard.press('Tab');
  await expectKeyboardFocus(option, optionShadow);

  await page.keyboard.press('Escape');
  await expect(menu).toBeHidden();
  await expect(toggle).toHaveAttribute('aria-expanded', 'false');
  await expectKeyboardFocus(toggle, toggleShadow);

  for (const stop of stops.reverse()) {
    await page.keyboard.press('Shift+Tab');
    await expect(stop).toBeFocused();
  }
  await page.keyboard.press('Shift+Tab');
  await expect(input).toBeFocused();
  await expect(input).toHaveValue(draft);
  await expect(page).toHaveURL('/');
  expect(await submissions.jsonValue()).toEqual({ count: 0 });
});

test('Enter and Space each switch the footer theme once and keep focus', async ({ page }) => {
  await page.goto('/');
  await waitForAppReady(page);

  const toggle = page.locator('footer').getByTestId('theme-toggle');
  const isDark = () => page.locator('html').evaluate((el) => el.classList.contains('dark'));
  await toggle.focus();
  let dark = await isDark();

  for (const key of ['Enter', 'Space']) {
    await page.keyboard.press(key);
    dark = !dark;
    await expect(toggle).toBeFocused();
    await expect(toggle).toHaveAttribute('aria-pressed', String(dark));
    expect(await isDark()).toBe(dark);
  }
});

test('the footer theme works from first paint when the preference is blocked', async ({ page }) => {
  const errors: string[] = [];
  page.on('pageerror', (error) => errors.push(error.name));
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.addInitScript((preference) => {
    const { getItem, setItem } = Storage.prototype;
    Storage.prototype.getItem = function (key) {
      if (key === preference) throw new DOMException('Blocked', 'SecurityError');
      return getItem.call(this, key);
    };
    Storage.prototype.setItem = function (key, value) {
      if (key === preference) throw new DOMException('Full', 'QuotaExceededError');
      setItem.call(this, key, value);
    };
  }, THEME_STORAGE_KEY);

  await page.goto('/');
  await waitForAppReady(page);
  const toggle = page.locator('footer').getByTestId('theme-toggle');
  const input = page.getByTestId('secret-content-input');
  await expect(page.locator('html')).toHaveClass(/\bdark\b/);
  await expect(toggle).toHaveAttribute('aria-pressed', 'true');

  await input.fill('Keyboard navigation test');
  await toggle.focus();
  await page.keyboard.press('Enter');
  await expect(toggle).toBeFocused();
  await expect(toggle).toHaveAttribute('aria-pressed', 'false');
  await expect(page.locator('html')).not.toHaveClass(/\bdark\b/);
  await expect(input).toHaveValue('Keyboard navigation test');
  expect(errors).toEqual([]);
});

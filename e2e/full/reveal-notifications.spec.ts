import { expect, test, type BrowserContext } from '@playwright/test';

import {
  closeContexts,
  openFreshContext,
  signInWithPassword,
  signUpAndSignIn,
} from '../support/members';

test.use({ trace: 'off', screenshot: 'off', video: 'off' });

const settings = '/account/settings/profile/notifications';

test('A confirmed reveal notification change agrees with a fresh sign-in even if a refresh would fail', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  try {
    const { page, email, password } = await signUpAndSignIn(browser, opened, 'reveal-notify');
    const toggle = page.getByRole('switch', { name: 'Secret Reveal Notifications' });
    const loaded = page.waitForResponse('**/api/account');
    await page.goto(settings);
    await loaded;
    await expect(toggle).toBeEnabled();
    await expect(toggle).toHaveAttribute('aria-checked', 'false');

    // Let the real write through, but make a redundant account read fail.
    await page.route('**/api/account', (route) => route.fulfill({ status: 503, json: {} }));
    const saved = page.waitForResponse('**/api/account/update-notification-preference');
    await toggle.press('Space');
    expect((await saved).status()).toBe(200);
    await expect(toggle).toHaveAttribute('aria-checked', 'true');
    await expect(toggle).toBeFocused();
    await expect(page.getByRole('main').getByRole('alert')).toHaveCount(0);

    const freshPage = await (await openFreshContext(browser, opened)).newPage();
    await signInWithPassword(freshPage, email, password);
    await freshPage.goto(settings);
    await expect(
      freshPage.getByRole('switch', { name: 'Secret Reveal Notifications' })
    ).toHaveAttribute('aria-checked', 'true');
  } finally {
    await closeContexts(opened);
  }
});

test('A rejected change keeps keyboard focus for one retry', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'reveal-retry');
    const toggle = page.getByRole('switch', { name: 'Secret Reveal Notifications' });
    const loaded = page.waitForResponse('**/api/account');
    await page.goto(settings);
    await loaded;
    await expect(toggle).toBeEnabled();

    let release!: () => void;
    const pending = new Promise<void>((resolve) => {
      release = resolve;
    });
    let writes = 0;
    await page.route('**/api/account/update-notification-preference', async (route) => {
      if (++writes > 1) return route.continue();
      await pending;
      return route.fulfill({ status: 503, json: {} });
    });
    await toggle.press('Space');
    try {
      await expect(toggle).toHaveAttribute('aria-busy', 'true');
      await page.keyboard.press('Enter');
      await expect(toggle).toHaveAttribute('aria-checked', 'false');
    } finally {
      release();
    }
    const alert = page.getByRole('main').getByRole('alert');
    await expect(alert).toContainText('Failed to update notification preference');
    await expect(toggle).toBeFocused();
    await expect(toggle).toHaveAttribute('aria-checked', 'false');
    expect(writes).toBe(1);

    await page.keyboard.press('Enter');
    await expect(toggle).toHaveAttribute('aria-checked', 'true');
    await expect(alert).toHaveCount(0);
    await expect(toggle).toBeFocused();
    expect(writes).toBe(2);
  } finally {
    await closeContexts(opened);
  }
});

test('An unavailable preference can be reloaded without writing', async ({ browser }) => {
  const opened: BrowserContext[] = [];
  try {
    const { page } = await signUpAndSignIn(browser, opened, 'reveal-read');
    let reads = 0;
    let writes = 0;
    await page.route('**/api/account', (route) => {
      if (++reads === 1) return route.fulfill({ status: 503, json: {} });
      return route.continue();
    });
    await page.route('**/api/account/update-notification-preference', (route) => {
      writes++;
      return route.abort();
    });
    await page.goto(settings);
    const toggle = page.getByRole('switch', { name: 'Secret Reveal Notifications' });
    const panel = page.getByRole('main');
    await expect(panel.getByRole('alert')).toBeVisible();
    await expect(toggle).toHaveCount(0);
    const reload = panel.getByRole('button', { name: 'Reload', exact: true });
    await expect(reload).toBeVisible();
    await reload.press('Enter');
    await expect(toggle).toBeFocused();
    await expect(panel.getByRole('alert')).toHaveCount(0);
    expect(reads).toBe(2);
    expect(writes).toBe(0);
  } finally {
    await closeContexts(opened);
  }
});

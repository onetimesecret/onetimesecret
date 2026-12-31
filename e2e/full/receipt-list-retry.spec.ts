// e2e/full/receipt-list-retry.spec.ts

import { randomUUID } from 'node:crypto';
import { expect, test, type BrowserContext } from '@playwright/test';
import { closeContexts, signUpAndSignIn } from '../support/members';

test('a sender can retry the receipt list by keyboard without losing a draft', async ({
  browser,
}) => {
  const opened: BrowserContext[] = [];
  try {
    const { page: setup } = await signUpAndSignIn(browser, opened, 'list-retry');
    await setup.goto('/dashboard');
    await setup.getByRole('textbox', { name: 'Secret content' }).fill(randomUUID());
    await setup.getByTestId('split-button-submit').click();
    await expect(setup.getByTestId('receipt-secret-link')).toBeVisible();

    // Isolate the dashboard GET from reads made on the receipt page.
    const page = await setup.context().newPage();
    await setup.close();
    await page.setViewportSize({ width: 320, height: 480 });
    let reads = 0;
    await page.route('**/api/v3/receipt/recent*', (route) => {
      reads++;
      if (reads === 1) return route.fulfill({ status: 503, json: { error: 'Unavailable' } });
      if (reads === 2)
        return route.fulfill({ status: 200, json: { records: [{ invalid: true }] } });
      return route.continue();
    });

    await page.goto('/dashboard');
    const receipts = page.locator('section[aria-labelledby="recent-secrets-heading"]');
    const retry = receipts.getByRole('button', { name: 'Try again' });
    const empty = receipts.getByText('No recent secrets');
    await expect(retry).toBeVisible();
    await expect(
      receipts.getByRole('status').filter({ hasText: /problem loading/i })
    ).toBeVisible();
    await expect(empty).toHaveCount(0);

    const draft = page.getByRole('textbox', { name: 'Secret content' });
    const text = randomUUID();
    await draft.fill(text);
    await retry.press('Enter');
    await expect.poll(() => reads).toBe(2);
    await expect(retry).toBeEnabled();
    await expect(retry).toBeFocused();
    await expect(retry).toBeInViewport({ ratio: 1 });
    await expect(empty).toHaveCount(0);

    await page.keyboard.press('Enter');
    await expect(receipts.getByTitle('Edit memo', { exact: true })).toBeVisible();
    await expect(receipts.getByRole('heading')).toBeFocused();
    await expect(receipts.getByRole('heading')).toBeInViewport({ ratio: 1 });
    await expect(retry).toHaveCount(0);
    expect((await draft.inputValue()) === text).toBe(true);
    expect(reads).toBe(3);
  } finally {
    await closeContexts(opened);
  }
});

test('Recent Secrets checks again on entry and keeps keyboard focus through retry', async ({
  page,
}) => {
  await page.setViewportSize({ width: 390, height: 600 });
  const empty = {
    count: 0,
    records: [],
    details: { type: 'list', since: 0, now: 1, has_items: false },
  };
  let reads = 0;
  await page.route('**/api/v3/receipt/recent*', (route) => {
    reads++;
    // A known empty dashboard, then two unreadable replies before recovery.
    if (reads === 2 || reads === 3) {
      return route.fulfill({ json: { records: [{ invalid: true }] } });
    }
    return route.fulfill({ json: empty });
  });

  await page.goto('/dashboard');
  await expect(page.getByText('No recent secrets', { exact: true })).toBeVisible();
  const footer = page.locator('nav[data-viewport-bottom-bar]');
  await footer.getByRole('link', { name: 'Recent Secrets' }).press('Enter');

  const recent = page.getByRole('region', { name: 'Recent Secrets', exact: true });
  const retry = recent.getByRole('button', { name: 'Try again' });
  await expect(retry).toBeVisible();
  await expect(recent.getByText('No recent secrets')).toHaveCount(0);
  await retry.press('Enter');
  await expect.poll(() => reads).toBe(3);
  await expect(retry).toBeEnabled();
  await expect(retry).toBeFocused();
  await expect(retry).toBeInViewport({ ratio: 1 });

  await page.keyboard.press('Space');
  await expect(recent.getByText('No recent secrets')).toBeVisible();
  await expect(recent).toBeFocused();
  await expect(retry).toHaveCount(0);
  expect(reads).toBe(4);
});

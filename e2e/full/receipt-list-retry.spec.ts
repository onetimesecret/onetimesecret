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
